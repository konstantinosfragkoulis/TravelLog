//
//  MigrationTestSupport.swift
//  TravelLogDataTests
//
//  Helpers for the migration tests: synthetic V21 manifests (made-up rows
//  over the real V21 attribute lists), the WP0 fixture stores (read from
//  `TRAVELLOG_LEGACY_FIXTURES`, the fixtures' `out/` directory; pass it as
//  `TEST_RUNNER_TRAVELLOG_LEGACY_FIXTURES`), and the whole manifest -> v15 ->
//  strict import -> verify pipeline as the coordinator runs it.
//
//  All values are made up.
//

import Foundation
import Testing
import zlib
@testable import TravelLog

typealias LegacyValue = LegacyStoreGateway.Value

enum MigrationTestSupport {
    /// A fresh directory under the test host's temporary directory.
    static func workDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("MigrationTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Synthetic manifests

    /// The V21 manifest summary of an empty store: every entity with its
    /// attributes and relationships, as LegacyStoreKit describes them.
    static func v21Template() throws -> LegacyStoreGateway.ManifestSummary {
        if let cached = templateCache.withLock({ $0 }) { return cached }
        let directory = try workDirectory()
        let store = directory.appendingPathComponent("Empty.store")
        try LegacyStoreGateway.makeSyntheticStore(at: store, version: .v21, rowsPerEntity: 0)
        let summary = try LegacyStoreGateway.writeManifest(
            storeAt: store, version: .v21, to: directory.appendingPathComponent("manifest"))
        templateCache.withLock { $0 = summary }
        return summary
    }

    private static let templateCache = LockedValue<LegacyStoreGateway.ManifestSummary?>(nil)

    /// A made-up but well-typed value for an attribute the test left out:
    /// nil when optional.
    static func filler(for attribute: LegacyStoreGateway.AttributeManifest) -> LegacyValue {
        if attribute.isOptional { return .null }
        switch attribute.type {
        case .bool: return .bool(false)
        case .int16, .int32, .int64: return .int(0)
        case .double: return .double(0.5)
        case .date: return .date(Date(timeIntervalSinceReferenceDate: 757_382_400))
        case .string: return .string("")
        case .uuid: return .uuid(UUID())
        case .binary: return .data(Data())
        }
    }

    /// Writes a V21 manifest directory holding `rows` (each row's `_pk` is
    /// its position, from 1, unless it carries `"_pk": .int(n)`); attributes
    /// a row leaves out get `filler`, relationships nil.
    static func writeManifest(
        _ rows: [BackupEntity: [[String: LegacyValue]]], to directory: URL
    ) throws -> LegacyManifest {
        var summary = try v21Template()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in summary.entities.indices {
            let entity = summary.entities[index]
            var lines: [(Int64, [String: LegacyValue])] = []
            for (position, row) in (rows[BackupEntity(rawValue: entity.name)!] ?? []).enumerated() {
                var values: [String: LegacyValue] = [:]
                for attribute in entity.attributes { values[attribute.name] = row[attribute.name] ?? filler(for: attribute) }
                for relationship in entity.relationships where !relationship.isToMany {
                    values[relationship.name] = row[relationship.name] ?? .null
                }
                var pk = Int64(position + 1)
                if case .int(let explicit)? = row["_pk"] { pk = explicit }
                lines.append((pk, values))
            }
            lines.sort { $0.0 < $1.0 }
            try writeRows(lines, to: directory.appendingPathComponent(entity.file))
            summary.entities[index].rowCount = lines.count
            summary.entities[index].rawCount = lines.count
        }
        try writeSummary(summary, to: directory)
        return try LegacyManifest(directory: directory)
    }

    static func writeRows(_ rows: [(Int64, [String: LegacyValue])], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for (pk, values) in rows {
            var line = try encoder.encode(values)
            line.removeFirst()   // "{"
            data.append(contentsOf: Array("{\"_pk\":\(pk)".utf8))
            if line.first != UInt8(ascii: "}") { data.append(UInt8(ascii: ",")) }
            data.append(line)
            data.append(UInt8(ascii: "\n"))
        }
        try data.write(to: url)
    }

    static func writeSummary(_ summary: LegacyStoreGateway.ManifestSummary, to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(summary).write(to: directory.appendingPathComponent(LegacyStoreGateway.ManifestSummary.fileName))
    }

    /// Reads every row of `entity` back from a manifest directory, edits them
    /// and writes them (and the counts) back: for injecting faults.
    static func rewrite(
        _ entity: String, in directory: URL,
        _ edit: (inout [(Int64, [String: LegacyValue])]) -> Void
    ) throws {
        var summary = try LegacyStoreGateway.manifestSummary(in: directory)
        guard let index = summary.entities.firstIndex(where: { $0.name == entity }) else { return }
        let reader = try LegacyStoreGateway.manifestRows(in: directory, entity: summary.entities[index])
        var rows: [(Int64, [String: LegacyValue])] = []
        while let row = try reader.next() { rows.append((row.pk, row.values)) }
        edit(&rows)
        try writeRows(rows, to: directory.appendingPathComponent(summary.entities[index].file))
        summary.entities[index].rowCount = rows.count
        summary.entities[index].rawCount = rows.count
        try writeSummary(summary, to: directory)
    }

    // MARK: The pipeline

    struct PipelineRun {
        var built: LegacyV15Builder.Result
        var v15: Data
        var outcome: MigrationImportOutcome
        var stagingURL: URL
        var archiveURL: URL
        var report: MigrationVerifier.Report
    }

    /// Build -> strict import into a fresh staging store -> archive ->
    /// prune change_log -> close -> verify, as the coordinator does it.
    static func runPipeline(post: LegacyManifest, in directory: URL, extras: BackupExtras = BackupExtras()) async throws -> PipelineRun {
        let sink = BackupDataSink()
        let built = try LegacyV15Builder.build(post: post, extras: extras, into: sink)
        let stagingURL = directory.appendingPathComponent("staging/TravelLog.sqlite")
        try FileManager.default.createDirectory(at: stagingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = ModelContainer(detachedFor: TestSupport.schema, configuration: ModelConfiguration(url: stagingURL))
        staging.defaultChangeOrigin = StoreChangeRecord.migrated
        try staging.attach(mustExist: false)
        let payload = try TripDataImporter.parse(sink.data, policy: .migration)
        let importer = TripDataImporter(modelContainer: staging, policy: .migration)
        // The strict import withholds every side effect; the seams keep a
        // regression away from the host's real defaults anyway.
        let suite = "MigrationTests-\(UUID().uuidString)"
        await importer.setReconciliationDefaultsSuiteForTesting(suite + "-queue")
        await importer.setHomeAliasDefaultsSuiteForTesting(suite + "-alias")
        await importer.setRemovedTripsDirectoryForTesting(directory.appendingPathComponent("removed-trips"))
        defer {
            for name in [suite + "-queue", suite + "-alias"] { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        }
        let outcome = try await importer.importForMigration(from: payload)
        let archiveURL = directory.appendingPathComponent(MigrationArchiveFile.fileName)
        try MigrationArchiveFile.write(built.archive, importer: outcome.archived, to: archiveURL)
        try staging.pruneChanges(through: ModelContext(staging).newestChangeToken())
        try staging.closeForActivation()
        let report = try MigrationVerifier.verify(stagingAt: stagingURL, post: post, archiveAt: archiveURL)
        return PipelineRun(
            built: built, v15: sink.data, outcome: outcome, stagingURL: stagingURL,
            archiveURL: archiveURL, report: report)
    }

    /// Copies a legacy store family into `directory/source`, and writes its
    /// pre- and post-manifests as the coordinator would.
    struct Manifests {
        var version: LegacyStoreGateway.SchemaVersion
        var pre: LegacyManifest
        var post: LegacyManifest
        var preDirectory: URL
        var postDirectory: URL
        var stage: MigrationStageVerifier.Report
    }

    static func manifests(ofStoreAt store: URL, in directory: URL) throws -> Manifests {
        let source = directory.appendingPathComponent("source/TravelLog.store")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: store.path + suffix)
            if FileManager.default.fileExists(atPath: from.path) {
                try FileManager.default.copyItem(at: from, to: URL(fileURLWithPath: source.path + suffix))
            }
        }
        let version = try LegacyStoreGateway.detectVersion(storeAt: source)
        let preDirectory = directory.appendingPathComponent("manifest-pre")
        let postDirectory = directory.appendingPathComponent("manifest-post")
        _ = try LegacyStoreGateway.writeManifest(storeAt: source, version: version, to: preDirectory)
        _ = try LegacyStoreGateway.migrateWorkingCopy(at: source)
        _ = try LegacyStoreGateway.writeManifest(storeAt: source, version: .v21, to: postDirectory)
        let pre = try LegacyManifest(directory: preDirectory)
        let post = try LegacyManifest(directory: postDirectory)
        let stage = try MigrationStageVerifier.verify(
            pre: pre, post: post, changes: try LegacyStoreGateway.stageChanges(from: version))
        return Manifests(
            version: version, pre: pre, post: post, preDirectory: preDirectory,
            postDirectory: postDirectory, stage: stage)
    }

    // MARK: WP0 fixtures

    /// `fixtures/out`, when the run names it.
    static var fixturesDirectory: URL? {
        ProcessInfo.processInfo.environment["TRAVELLOG_LEGACY_FIXTURES"].map { URL(fileURLWithPath: $0) }
    }

    struct Fixture: Decodable {
        var fixture: String
        var schema: String
        var hasOwnV15Export: Bool
        var rows: Int
    }

    static func fixtures() throws -> [Fixture] {
        guard let root = fixturesDirectory else { return [] }
        return try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: root.appendingPathComponent("index.json")))
    }

    /// Unzips a fixture and returns its `TravelLog.store`.
    static func unpackedStore(_ fixture: Fixture, in directory: URL) throws -> URL {
        let root = try #require(fixturesDirectory)
        let zip = root.appendingPathComponent(fixture.fixture).appendingPathComponent("\(fixture.fixture).zip")
        let target = directory.appendingPathComponent("unzipped")
        try Zip.extract(zip, to: target)
        guard let store = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)?
            .compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == "TravelLog.store" }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return store
    }

    /// The fixture build's own v15 export, uncompressed.
    static func ownExport(_ fixture: Fixture) throws -> Data {
        let root = try #require(fixturesDirectory)
        return try Zip.gunzip(Data(contentsOf: root.appendingPathComponent(fixture.fixture)
            .appendingPathComponent("export-v15.travellog")))
    }
}

/// A tiny lock box for test caches.
final class LockedValue<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

/// Just enough zip and gzip for the fixtures (no Process on iOS): stored
/// and deflated entries, no zip64.
enum Zip {
    struct Malformed: Error {}

    static func extract(_ url: URL, to directory: URL) throws {
        let data = try Data(contentsOf: url)
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func u16(_ offset: Int) throws -> Int {
                guard offset >= 0, offset + 2 <= raw.count else { throw Malformed() }
                return Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            }
            func u32(_ offset: Int) throws -> Int {
                guard offset >= 0, offset + 4 <= raw.count else { throw Malformed() }
                return Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            var end = raw.count - 22
            while end >= 0, try u32(end) != 0x0605_4B50 { end -= 1 }
            guard end >= 0 else { throw Malformed() }
            let entries = try u16(end + 10)
            var offset = try u32(end + 16)
            for _ in 0..<entries {
                guard try u32(offset) == 0x0201_4B50 else { throw Malformed() }
                let method = try u16(offset + 10)
                let compressedSize = try u32(offset + 20)
                let size = try u32(offset + 24)
                let nameLength = try u16(offset + 28)
                let extraLength = try u16(offset + 30)
                let commentLength = try u16(offset + 32)
                let localOffset = try u32(offset + 42)
                guard offset + 46 + nameLength <= raw.count else { throw Malformed() }
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: raw[(offset + 46)..<(offset + 46 + nameLength)]), as: UTF8.self)
                offset += 46 + nameLength + extraLength + commentLength
                let destination = directory.appendingPathComponent(name)
                if name.hasSuffix("/") {
                    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                    continue
                }
                guard try u32(localOffset) == 0x0403_4B50 else { throw Malformed() }
                let start = localOffset + 30 + (try u16(localOffset + 26)) + (try u16(localOffset + 28))
                guard start + compressedSize <= raw.count else { throw Malformed() }
                let payload = Data(UnsafeRawBufferPointer(rebasing: raw[start..<(start + compressedSize)]))
                let contents: Data
                switch method {
                case 0: contents = payload
                case 8: contents = try inflate(payload, windowBits: -15, expected: size)
                default: throw Malformed()
                }
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: destination)
            }
        }
    }

    static func gunzip(_ data: Data) throws -> Data { try inflate(data, windowBits: 15 + 16, expected: data.count * 4) }

    private static func inflate(_ data: Data, windowBits: Int32, expected: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Malformed() }
        defer { inflateEnd(&stream) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: max(1 << 16, min(expected, 1 << 22)))
        var input = [UInt8](data)
        let status: Int32 = input.withUnsafeMutableBufferPointer { inputBuffer in
            stream.next_in = inputBuffer.baseAddress
            stream.avail_in = uInt(inputBuffer.count)
            var result = Z_OK
            repeat {
                result = chunk.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(out.count)
                    let code = zlib.inflate(&stream, Z_NO_FLUSH)
                    output.append(out.baseAddress!, count: out.count - Int(stream.avail_out))
                    return code
                }
            } while result == Z_OK
            return result
        }
        guard status == Z_STREAM_END else { throw Malformed() }
        return output
    }
}
