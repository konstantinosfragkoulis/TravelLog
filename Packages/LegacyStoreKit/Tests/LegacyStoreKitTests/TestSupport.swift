//
//  TestSupport.swift
//  LegacyStoreKitTests
//

import CryptoKit
import Foundation
@testable import LegacyStoreKit

enum TestSupport {
    /// A fresh directory under the system temporary directory, removed by
    /// the caller's `defer`.
    static func temporaryDirectory(_ label: String = #function) throws -> URL {
        let safe = label.filter { $0.isLetter || $0.isNumber }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyStoreKitTests-\(safe)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static let familySuffixes = ["", "-wal", "-shm"]

    /// Copies a store family (main, -wal, -shm, and the external-data
    /// directory) to `directory` and returns the copied main file.
    static func copyFamily(_ store: URL, to directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(store.lastPathComponent)
        for suffix in ["-wal", "-shm", ""] {
            let source = URL(fileURLWithPath: store.path + suffix)
            if fileManager.fileExists(atPath: source.path) {
                try fileManager.copyItem(at: source, to: URL(fileURLWithPath: destination.path + suffix))
            }
        }
        let support = MirroringEvidenceReader.externalDataDirectory(forStoreAt: store).deletingLastPathComponent()
        if fileManager.fileExists(atPath: support.path) {
            try fileManager.copyItem(
                at: support,
                to: MirroringEvidenceReader.externalDataDirectory(forStoreAt: destination).deletingLastPathComponent())
        }
        return destination
    }

    /// SHA-256 of the main file and the -wal (the data); -shm is an index
    /// SQLite rebuilds and readers may touch.
    static func dataDigests(of store: URL) throws -> [String: String] {
        var digests: [String: String] = [:]
        for suffix in ["", "-wal"] {
            let url = URL(fileURLWithPath: store.path + suffix)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let digest = SHA256.hash(data: try Data(contentsOf: url))
            digests[suffix.isEmpty ? "main" : suffix] = digest.map { String(format: "%02x", $0) }.joined()
        }
        return digests
    }

    /// Every file under `directory`, relative path to contents.
    static func tree(_ directory: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue {
                files[url.path.replacingOccurrences(of: directory.path, with: "")] = try Data(contentsOf: url)
            }
        }
        return files
    }

    static func rows(in directory: URL, entity: LegacyEntityManifest) throws -> [LegacyManifestRow] {
        let reader = try LegacyStoreReader.manifestRows(in: directory, entity: entity)
        var rows: [LegacyManifestRow] = []
        while let row = try reader.next() { rows.append(row) }
        return rows
    }

    // MARK: Environment

    static var environment: [String: String] { ProcessInfo.processInfo.environment }

    /// Real-build fixture directories from WP0: each holds `<name>.zip` (the
    /// store family as the app left it), `metadata.json` (at least `schema`
    /// and `auxiliaryTables`) and `counts.json` (`rawZTableCounts`). The
    /// small, privacy-checked ones are bundled under `Resources/Fixtures`;
    /// `TRAVELLOG_LEGACY_FIXTURES` names WP0's `fixtures/out` for the rest
    /// (a fixture there replaces a bundled one of the same name).
    /// The fixtures bundled under `Resources/Fixtures`; a test pins the set.
    static let bundledFixtureNames: Set<String> = [
        "r1.0-core-appgroup", "v21-core-appcontainer", "v21-core-appgroup",
        "v21-core-synccfg-noaccount", "v21-edge-appgroup",
    ]

    static var bundledFixtureRoot: URL? {
        Bundle.module.url(forResource: "Fixtures", withExtension: nil, subdirectory: "Resources")
    }

    static var externalFixtureRoot: URL? {
        guard let root = environment["TRAVELLOG_LEGACY_FIXTURES"], !root.isEmpty else { return nil }
        return URL(fileURLWithPath: root)
    }

    /// Whether `directory` holds a whole fixture (zip, metadata, counts).
    static func isCompleteFixture(_ directory: URL) -> Bool {
        let name = directory.lastPathComponent
        return ["metadata.json", "counts.json", "\(name).zip"].allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    static var fixtureDirectories: [URL] {
        var byName: [String: URL] = [:]
        // Tolerant here (arguments must not throw); `fixtureSourcesAreComplete`
        // fails on a missing bundled fixture or a bad external root.
        for root in [bundledFixtureRoot, externalFixtureRoot].compactMap({ $0 }) {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for directory in children where isCompleteFixture(directory) {
                byName[directory.lastPathComponent] = directory
            }
        }
        return byName.keys.sorted().compactMap { byName[$0] }
    }

    static var hasFixtures: Bool { !fixtureDirectories.isEmpty }

    /// Unzips a fixture's store family into `destination` and returns the
    /// `TravelLog.store` inside it.
    static func extractFixture(_ directory: URL, into destination: URL) throws -> URL {
        let zip = directory.appendingPathComponent("\(directory.lastPathComponent).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, destination.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FixtureError.unzip(zip.lastPathComponent) }
        let enumerator = FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == "TravelLog.store" { return url }
        }
        throw FixtureError.noStore(zip.lastPathComponent)
    }

    enum FixtureError: Error { case unzip(String), noStore(String) }

    /// Version-hash goldens, all of which must agree:
    /// - `versionHashes-main.json`: V3...V21 from main 7b10e9e's own
    ///   `TravelLogSchema.swift` compiled with its models' stored properties
    ///   (extracted by script, not by hand);
    /// - `versionHashes-release.json`: V21 from the metadata of a store the
    ///   released 1.10 build wrote;
    /// - WP0's file when `TRAVELLOG_LEGACY_GOLDENS` names it.
    static func goldens() throws -> [String: [String: String]] {
        var goldens: [String: [String: String]] = [:]
        var sources: [URL] = []
        for name in ["versionHashes-main", "versionHashes-release"] {
            if let bundled = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Resources") {
                sources.append(bundled)
            }
        }
        if let path = environment["TRAVELLOG_LEGACY_GOLDENS"], !path.isEmpty {
            sources.append(URL(fileURLWithPath: path))
        }
        for source in sources {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? [String: Any] ?? [:]
            for (version, entry) in object {
                guard let hashes = (entry as? [String: Any])?["entityVersionHashesByName"] as? [String: String] else { continue }
                if let existing = goldens[version], existing != hashes {
                    // Two goldens disagree: keep both visible to the test.
                    goldens[version + "-conflict"] = hashes
                }
                goldens[version] = hashes
            }
        }
        return goldens
    }
}
