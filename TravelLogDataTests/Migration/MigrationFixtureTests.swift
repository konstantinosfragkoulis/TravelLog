//
//  MigrationFixtureTests.swift
//  TravelLogDataTests
//
//  The WP0 fixture stores (fictional data, kept out of the repository) end
//  to end: version detection, manifests, the real stage, the stage
//  verifier, the v15 build, the strict import and the verifier, with zero
//  mismatches; the build against each fixture build's own v15 export; and
//  the 50k-ping store's time. Runs only when the test run names the
//  fixtures' `out/` directory:
//  `TEST_RUNNER_TRAVELLOG_LEGACY_FIXTURES=<…>/fixtures/out`.
//

import Testing
import Foundation
@testable import TravelLog

@Suite("Migration fixtures", .serialized, .enabled(if: MigrationTestSupport.fixturesDirectory != nil))
struct MigrationFixtureTests {
    static let supported = [
        "r1.3-core-appgroup", "r1.4-core-appgroup", "r1.5-core-appgroup", "r1.6-core-appgroup",
        "r1.7-core-appgroup", "r1.8-core-appgroup", "r1.9-core-appgroup",
        "v21-core-appcontainer", "v21-core-appgroup", "v21-core-synccfg-noaccount", "v21-edge-appgroup",
        "v21-pings50k-appgroup", "chain-1.0-to-1.10",
    ]
    static let refused = ["r1.0-core-appgroup", "r1.1-core-appgroup", "r1.2-core-appgroup"]

    private func fixture(_ name: String) throws -> MigrationTestSupport.Fixture {
        try #require(try MigrationTestSupport.fixtures().first { $0.fixture == name })
    }

    @Test("V9, V10 and V13 stores are an unknown schema", arguments: refused)
    func refusedVersions(_ name: String) throws {
        let directory = try MigrationTestSupport.workDirectory()
        let store = try MigrationTestSupport.unpackedStore(fixture(name), in: directory)
        #expect(throws: LegacyStoreGateway.Failure.unknownSchema) { try LegacyStoreGateway.detectVersion(storeAt: store) }
    }

    @Test("every supported fixture verifies with zero mismatches", arguments: supported)
    func endToEnd(_ name: String) async throws {
        let fixture = try fixture(name)
        let directory = try MigrationTestSupport.workDirectory()
        let store = try MigrationTestSupport.unpackedStore(fixture, in: directory)
        let clock = ContinuousClock()
        let start = clock.now
        let manifests = try MigrationTestSupport.manifests(ofStoreAt: store, in: directory)
        #expect(manifests.stage.mismatches == [], "stage")
        let own = fixture.hasOwnV15Export ? try MigrationTestSupport.ownExport(fixture) : nil
        let extras = try own.map(Self.extras(from:)) ?? BackupExtras()
        let built = clock.now
        let run = try await MigrationTestSupport.runPipeline(post: manifests.post, in: directory, extras: extras)
        let end = clock.now
        #expect(run.report.mismatches == [], "verify")
        let staged = run.report.stagedCounts.values.reduce(0, +)
        print("[migration-fixture] \(name) \(manifests.version) staged \(staged) archived \(run.report.archivedByReason)"
              + " manifests+stage \(built - start) build+import+verify \(end - built)")
        // WP4's share (build, strict import, verify) of the 30 s budget; the
        // manifests are WP1's and print above.
        if name.contains("pings50k") { #expect(end - built < .seconds(30), "50k pings in \(end - built)") }
        if let own { try Self.compare(built: run.v15, own: own) }
    }

    /// The side state WP5 gathers (defaults, not the store), as the fixture
    /// build exported it.
    static func extras(from own: Data) throws -> BackupExtras {
        let members = Dictionary(uniqueKeysWithValues: try JSONMembers.split(own).map { ($0.key, $0.bytes) })
        let decoder = JSONDecoder()
        var extras = BackupExtras()
        if let bytes = members["appVersion"] { extras.appVersion = try decoder.decode(String.self, from: bytes) }
        if let bytes = members["preferences"] { extras.preferences = try decoder.decode(BackupPreferences.self, from: bytes) }
        if let bytes = members["favouriteTripIDs"] { extras.favouriteTripIDs = Set(try decoder.decode([UUID].self, from: bytes)) }
        if let bytes = members["rememberedCountryCodes"] {
            extras.rememberedCountryCodes = Set(try decoder.decode([String].self, from: bytes))
        }
        return extras
    }

    /// Byte for byte, member by member, except `exportDate` (the time of
    /// writing) and the two stage-2 sections, which must equal the fixture's
    /// own after stage 2 is applied to them.
    static func compare(built: Data, own: Data) throws {
        let mine = try JSONMembers.split(built)
        let theirs = try JSONMembers.split(own)
        #expect(mine.map(\.key) == theirs.map(\.key))
        let byKey = Dictionary(uniqueKeysWithValues: mine.map { ($0.key, $0.bytes) })
        for (key, bytes) in theirs {
            guard let built = byKey[key] else { continue }
            switch key {
            case "exportDate":
                continue
            case "hexVisits", "yearWrapped":
                let expected = try stage2(key, JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] ?? [])
                let actual = try JSONSerialization.jsonObject(with: built) as? [[String: Any]] ?? []
                #expect(NSArray(array: actual).isEqual(to: expected), "\(key) after stage 2")
            default:
                if built != bytes {
                    let offset = zip(built, bytes).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(built.count, bytes.count)
                    let context = { (data: Data) in
                        String(decoding: data.dropFirst(max(0, offset - 80)).prefix(240), as: UTF8.self)
                    }
                    Issue.record("\(key) differs at byte \(offset):\n built: \(context(built))\n own:   \(context(bytes))")
                }
            }
        }
    }

    /// Stage 2 on main's export entries: one entry per natural key under its
    /// natural-key id. HexVisit: the importer's merge (earliest first visit,
    /// latest last visit, largest count, first locality, a country pair
    /// filled only consistently) in donor order. YearWrapped: the newest
    /// generation's content, the earliest view.
    static func stage2(_ key: String, _ entries: [[String: Any]]) -> [[String: Any]] {
        func number(_ entry: [String: Any], _ field: String) -> Double? { (entry[field] as? NSNumber)?.doubleValue }
        func text(_ entry: [String: Any], _ field: String) -> String? { entry[field] as? String }
        if key == "hexVisits" {
            var groups: [String: [[String: Any]]] = [:]
            for entry in entries { groups[text(entry, "h3Index") ?? "", default: []].append(entry) }
            let merged = groups.map { h3, group -> [String: Any] in
                let donors = group.sorted {
                    (text($0, "id") ?? "", number($0, "firstVisited") ?? 0, number($0, "lastVisited") ?? 0, number($0, "visitCount") ?? 0)
                        < (text($1, "id") ?? "", number($1, "firstVisited") ?? 0, number($1, "lastVisited") ?? 0, number($1, "visitCount") ?? 0)
                }
                var result = donors[0]
                for donor in donors.dropFirst() {
                    if (number(donor, "firstVisited") ?? 0) < (number(result, "firstVisited") ?? 0) { result["firstVisited"] = donor["firstVisited"] }
                    if (number(donor, "lastVisited") ?? 0) >= (number(result, "lastVisited") ?? 0) { result["lastVisited"] = donor["lastVisited"] }
                    if (number(donor, "visitCount") ?? 0) >= (number(result, "visitCount") ?? 0) { result["visitCount"] = donor["visitCount"] }
                    if result["locality"] == nil { result["locality"] = donor["locality"] }
                    let (country, iso) = (text(result, "country"), text(result, "isoCountryCode"))
                    if country == nil, iso == nil {
                        result["country"] = donor["country"]
                        result["isoCountryCode"] = donor["isoCountryCode"]
                    } else if iso == nil, text(donor, "country") == nil || text(donor, "country") == country {
                        result["isoCountryCode"] = donor["isoCountryCode"]
                    } else if country == nil, text(donor, "isoCountryCode") == nil || text(donor, "isoCountryCode") == iso {
                        result["country"] = donor["country"]
                    }
                }
                result["id"] = BackupNaturalKey.id(entity: .hexVisit, key: h3).uuidString
                return result
            }
            return merged.sorted { (text($0, "h3Index") ?? "", text($0, "id") ?? "") < (text($1, "h3Index") ?? "", text($1, "id") ?? "") }
        }
        var groups: [Int: [[String: Any]]] = [:]
        for entry in entries { groups[(entry["year"] as? NSNumber)?.intValue ?? 0, default: []].append(entry) }
        let merged = groups.map { year, group -> [String: Any] in
            var result = group.max {
                (number($0, "generatedAt") ?? 0, text($0, "id") ?? "") < (number($1, "generatedAt") ?? 0, text($1, "id") ?? "")
            }!
            result["viewedAt"] = group.compactMap { $0["viewedAt"] as? NSNumber }.min { $0.doubleValue < $1.doubleValue }
            result["id"] = BackupNaturalKey.id(entity: .yearWrapped, key: String(year)).uuidString
            return result
        }
        return merged.sorted {
            ((($0["year"] as? NSNumber)?.intValue ?? 0), number($0, "generatedAt") ?? 0, text($0, "id") ?? "")
                < ((($1["year"] as? NSNumber)?.intValue ?? 0), number($1, "generatedAt") ?? 0, text($1, "id") ?? "")
        }
    }
}

/// The top-level members of a JSON object, as their raw bytes.
enum JSONMembers {
    struct Malformed: Error {}

    static func split(_ data: Data) throws -> [(key: String, bytes: Data)] {
        let bytes = [UInt8](data)
        var index = 0
        func skipSpace() { while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 } }
        /// Index just past the string starting at `index`.
        func endOfString(_ start: Int) throws -> Int {
            var i = start + 1
            while i < bytes.count {
                if bytes[i] == UInt8(ascii: "\\") { i += 2; continue }
                if bytes[i] == UInt8(ascii: "\"") { return i + 1 }
                i += 1
            }
            throw Malformed()
        }
        skipSpace()
        guard index < bytes.count, bytes[index] == UInt8(ascii: "{") else { throw Malformed() }
        index += 1
        var members: [(String, Data)] = []
        while true {
            skipSpace()
            guard index < bytes.count else { throw Malformed() }
            if bytes[index] == UInt8(ascii: "}") { return members }
            if bytes[index] == UInt8(ascii: ",") { index += 1; skipSpace() }
            let keyEnd = try endOfString(index)
            let key = try JSONDecoder().decode(String.self, from: Data(bytes[index..<keyEnd]))
            index = keyEnd
            skipSpace()
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw Malformed() }
            index += 1
            skipSpace()
            let start = index
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") { index = try endOfString(index); continue }
                if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") { depth += 1 }
                if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                    if depth == 0 { break }
                    depth -= 1
                }
                if byte == UInt8(ascii: ","), depth == 0 { break }
                index += 1
            }
            members.append((key, Data(bytes[start..<index])))
        }
    }
}
