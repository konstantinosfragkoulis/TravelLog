//
//  MigrationVerifierTests.swift
//  TravelLogDataTests
//
//  The two checks of plan 1.5 catch what they must: the stage verifier every
//  injected change between the pre- and post-manifest, the verifier a
//  mutation of every staged column, a missing or extra row, a wrong trip
//  reference, a missing or extra archive line and a missing store id.
//
//  All values are made up.
//

import Testing
import Foundation
@testable import TravelLog

@Suite("Migration stage verifier", .serialized)
struct MigrationStageVerifierTests {
    /// A synthetic V17 store's pre- and post-manifest (the stage really runs).
    private func manifests() throws -> MigrationTestSupport.Manifests {
        let directory = try MigrationTestSupport.workDirectory()
        let store = directory.appendingPathComponent("legacy/TravelLog.store")
        try LegacyStoreGateway.makeSyntheticStore(at: store, version: .v17, rowsPerEntity: 4)
        return try MigrationTestSupport.manifests(ofStoreAt: store, in: directory)
    }

    /// Verifies after injecting `edit` into a copy of the post-manifest.
    private func injected(
        _ manifests: MigrationTestSupport.Manifests, _ entity: String,
        _ edit: (inout [(Int64, [String: LegacyValue])]) -> Void
    ) throws -> [MigrationMismatch] {
        let copy = manifests.postDirectory.deletingLastPathComponent().appendingPathComponent("post-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: manifests.postDirectory, to: copy)
        var changed = false
        try MigrationTestSupport.rewrite(entity, in: copy) { rows in
            let before = (rows.map(\.0), rows.map(\.1))
            edit(&rows)
            changed = before.0 != rows.map(\.0) || before.1 != rows.map(\.1)
        }
        // An injection that happens to rewrite a value as it was proves nothing.
        #expect(changed, "the injection into \(entity) changed the manifest")
        return try MigrationStageVerifier.verify(
            pre: manifests.pre, post: LegacyManifest(directory: copy),
            changes: LegacyStoreGateway.stageChanges(from: manifests.version)).mismatches
    }

    @Test("the real stage verifies; every injected change is caught")
    func injectedChanges() throws {
        let manifests = try manifests()
        #expect(manifests.version == .v17)
        #expect(manifests.stage.mismatches == [])

        // A changed stored value.
        var mismatches = try injected(manifests, "Stay") { rows in rows[0].1["locality"] = .string("Changed") }
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "locality" })
        // A dropped relationship. Core Data numbers the synthetic rows in no
        // fixed order and one stay in four has no trip, so pick one that has.
        mismatches = try injected(manifests, "Stay") { rows in
            guard let index = rows.firstIndex(where: { ($0.1["trip"] ?? .null) != .null }) else { return }
            rows[index].1["trip"] = .null
        }
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "trip" })
        // A lost row, and one that appeared.
        mismatches = try injected(manifests, "Home") { rows in rows.removeLast() }
        #expect(mismatches.contains { $0.entity == "Home" && $0.column == "_row.missing" })
        mismatches = try injected(manifests, "Home") { rows in
            var extra = rows[0]
            extra.0 = (rows.map(\.0).max() ?? 0) + 1
            rows.append(extra)
        }
        #expect(mismatches.contains { $0.entity == "Home" && $0.column == "_row.extra" })
        // A row whose key changed.
        mismatches = try injected(manifests, "Trip") { rows in rows[1].0 += 1_000 }
        #expect(mismatches.contains { $0.entity == "Trip" && $0.column == "_row.missing" })
        #expect(mismatches.contains { $0.entity == "Trip" && $0.column == "_row.extra" })

        // An attribute the stage added must hold its default in every row.
        let added = try LegacyStoreGateway.stageChanges(from: .v17).compactMap { change -> (String, String, LegacyStoreGateway.AttributeType)? in
            if case .attributeAdded(let entity, let attribute, let type, _) = change { (entity, attribute, type) } else { nil }
        }
        for (entity, attribute, type) in added where (manifests.post.summary.entity(named: entity)?.rowCount ?? 0) > 1 {
            let odd: LegacyValue = switch type {
            case .bool: .bool(true)
            case .int16, .int32, .int64: .int(987)
            case .double: .double(98.7)
            case .date: .date(Date(timeIntervalSinceReferenceDate: 9_870))
            case .string: .string("odd")
            case .uuid: .uuid(UUID())
            case .binary: .data(Data([9, 8, 7]))
            }
            mismatches = try injected(manifests, entity) { rows in
                rows[1].1[attribute] = rows[1].1[attribute] == odd ? (type == .bool ? .bool(false) : .null) : odd
            }
            #expect(mismatches.contains { $0.entity == entity && $0.column == attribute }, "\(entity).\(attribute)")
        }
    }

    @Test("a truncated stream and a canonically equivalent respelling are caught")
    func streamsAndBytes() throws {
        let manifests = try manifests()
        let root = manifests.postDirectory.deletingLastPathComponent()
        // Both files lose their last Home row; the summaries still count it.
        let pre = root.appendingPathComponent("pre-\(UUID().uuidString)")
        let post = root.appendingPathComponent("post-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: manifests.preDirectory, to: pre)
        try FileManager.default.copyItem(at: manifests.postDirectory, to: post)
        for directory in [pre, post] {
            let file = directory.appendingPathComponent(try #require(manifests.post.summary.entity(named: "Home")).file)
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            try lines.dropLast().map { $0 + "\n" }.joined().write(to: file, atomically: true, encoding: .utf8)
        }
        let changes = try LegacyStoreGateway.stageChanges(from: .v17)
        var report = try MigrationStageVerifier.verify(pre: LegacyManifest(directory: pre), post: LegacyManifest(directory: post), changes: changes)
        #expect(report.mismatches.contains { $0.entity == "Home" && $0.column == "_count" })

        // "é" precomposed before the stage, decomposed after: equal to Swift, not in bytes.
        let before = root.appendingPathComponent("pre-\(UUID().uuidString)")
        let after = root.appendingPathComponent("post-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: manifests.preDirectory, to: before)
        try FileManager.default.copyItem(at: manifests.postDirectory, to: after)
        try MigrationTestSupport.rewrite("Stay", in: before) { rows in rows[0].1["locality"] = .string("Caf\u{E9}") }
        try MigrationTestSupport.rewrite("Stay", in: after) { rows in rows[0].1["locality"] = .string("Cafe\u{301}") }
        report = try MigrationStageVerifier.verify(
            pre: LegacyManifest(directory: before), post: LegacyManifest(directory: after), changes: changes)
        #expect(report.mismatches == [MigrationMismatch(entity: "Stay", column: "locality", count: 1)])
    }

    @Test("a stage change that is not additive fails closed")
    func nonAdditiveChange() throws {
        let manifests = try manifests()
        let changes = try LegacyStoreGateway.stageChanges(from: .v17)
            + [.attributeRemoved(entity: "Stay", attribute: "locality")]
        let report = try MigrationStageVerifier.verify(pre: manifests.pre, post: manifests.post, changes: changes)
        #expect(!report.isVerified)
        #expect(report.mismatches.contains { $0.entity == "Stay" && $0.column == "locality" })
    }
}

@Suite("Migration verifier", .serialized)
struct MigrationVerifierTests {
    typealias R = MigrationRows

    /// A verified run with an archive: duplicates in several entities.
    private func verifiedRun() async throws -> (MigrationTestSupport.PipelineRun, MigrationExpectation, URL) {
        var rows = R.basic()
        rows[.home]!.append(R.home(2, R.id(31), label: "Flat copy"))
        rows[.hexVisit]!.append(R.hexVisit(3, R.id(123), at: R.harbour, first: -2, last: 0, count: 1))
        rows[.trip]![0]["summaryGeneratedAt"] = .date(Double.nan.bitPattern)
        rows[.trip]!.append(R.trip(2, R.id(2), from: 10, to: 12))
        rows[.stay]!.append(R.stay(4, R.id(14), trip: (2, R.id(2)), from: 10, at: R.ridge, locality: "Crestal", order: 0))
        let directory = try MigrationTestSupport.workDirectory()
        let post = try MigrationTestSupport.writeManifest(rows, to: directory.appendingPathComponent("manifest-post"))
        let run = try await MigrationTestSupport.runPipeline(post: post, in: directory)
        #expect(run.report.mismatches == [])
        #expect(!run.built.archive.isEmpty && !run.outcome.archived.isEmpty)
        return (run, try MigrationExpectation.compute(post: post), directory)
    }

    /// Verifies a copy of the staging store after `mutate`.
    private func verify(
        _ run: MigrationTestSupport.PipelineRun, _ expectation: MigrationExpectation, in directory: URL,
        archive: URL? = nil, _ mutate: (SQLiteConnection) throws -> Void = { _ in }
    ) throws -> [MigrationMismatch] {
        let copy = directory.appendingPathComponent("copies/\(UUID().uuidString).sqlite")
        try TestSupport.copyStoreFamily(from: run.stagingURL, to: copy)
        let db = try SQLiteConnection(path: copy.path(percentEncoded: false), readOnly: false, mustExist: true)
        try db.execute("PRAGMA foreign_keys = OFF")
        try mutate(db)
        try db.close()
        return try MigrationVerifier.verify(
            stagingAt: copy, expectation: expectation, archiveAt: archive ?? run.archiveURL,
            options: .init(requirePrunedChangeLog: false)).mismatches
    }

    private static func changed(_ value: SQLValue, declared: String) -> SQLValue {
        switch value {
        case .integer(let v): .integer(v == 0 ? 1 : v == 1 ? 0 : v + 1)
        case .real(let v): .real(v + 1)
        case .text(let v): .text(v + "~")
        case .blob(let v): .blob(v + [0x5A])
        case .null:
            switch declared.uppercased() {
            case "INTEGER": .integer(7)
            case "REAL": .real(7.5)
            case "TEXT": .text("made-up")
            default: .blob(Data([1, 2, 3]))
            }
        }
    }

    @Test("a mutation of any staged column of any table is caught by name")
    func everyColumn() async throws {
        let (run, expectation, directory) = try await verifiedRun()
        #expect(try verify(run, expectation, in: directory) == [])
        var checked = 0
        for (entity, table) in expectation.tables.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !table.rows.isEmpty {
            let sqlTable = entity.stagingTable
            for column in table.columns {
                let mismatches = try verify(run, expectation, in: directory) { db in
                    let declared = try db.query("SELECT \"type\" FROM pragma_table_info(?) WHERE \"name\" = ?",
                                                [.text(sqlTable), .text(column)]).first?.first
                    let current = try db.query("SELECT \"pk\", \"\(column)\" FROM \"\(sqlTable)\" ORDER BY \"pk\" LIMIT 1")[0]
                    let type = if case .text(let type)? = declared { type } else { "BLOB" }
                    var next = Self.changed(current[1], declared: type)
                    if column == "id" || column.hasSuffix("_id"), case .blob = next { next = UUID().sqlValue }
                    _ = try db.run("UPDATE \"\(sqlTable)\" SET \"\(column)\" = ? WHERE \"pk\" = ?", [next, current[0]])
                }
                let marker = column == table.identityColumn ? "_row.missing" : column
                #expect(mismatches.contains { $0.entity == entity.rawValue && $0.column == marker }, "\(entity).\(column)")
                checked += 1
            }
        }
        #expect(checked > 150)
    }

    @Test("missing and extra rows, a wrong trip reference, sync state and the store id are caught")
    func rowsAndReferences() async throws {
        let (run, expectation, directory) = try await verifiedRun()
        var mismatches = try verify(run, expectation, in: directory) { db in
            _ = try db.run("DELETE FROM \"stay\" WHERE \"pk\" = (SELECT MIN(\"pk\") FROM \"stay\")")
        }
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "_row.missing" })
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "_count" })
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "_unaccounted" })

        mismatches = try verify(run, expectation, in: directory) { db in
            let columns = try db.query("SELECT \"name\" FROM pragma_table_info('home') WHERE \"name\" NOT IN ('pk', 'id')")
                .compactMap { if case .text(let name)? = $0.first { "\"\(name)\"" } else { nil } }.joined(separator: ", ")
            _ = try db.run("INSERT INTO \"home\" (\"id\", \(columns)) SELECT ?, \(columns) FROM \"home\" LIMIT 1", [UUID().sqlValue])
        }
        #expect(mismatches.contains { $0.entity == "Home" && $0.column == "_row.extra" })

        mismatches = try verify(run, expectation, in: directory) { db in
            _ = try db.run("UPDATE \"stay\" SET \"trip_id\" = ? WHERE \"trip_id\" IS NOT NULL", [UUID().sqlValue])
        }
        #expect(mismatches.contains { $0.entity == "Stay" && $0.column == "_fk.trip_id" })

        mismatches = try verify(run, expectation, in: directory) { db in
            _ = try db.run("UPDATE \"home\" SET \"sync_generation\" = 3")
        }
        #expect(mismatches.contains { $0.entity == "Home" && $0.column == "sync_generation" })

        mismatches = try verify(run, expectation, in: directory) { db in
            try db.execute("ALTER TABLE \"home\" DROP COLUMN \"sync_generation\"")
        }
        #expect(mismatches.contains { $0.entity == "Home" && $0.column == "sync_generation" })

        mismatches = try verify(run, expectation, in: directory) { db in
            _ = try db.run("DELETE FROM \"store_meta\" WHERE \"key\" = 'store_id'")
        }
        #expect(mismatches.contains { $0.entity == "store" && $0.column == "store_meta" })
    }

    @Test("a missing or extra archive line is caught")
    func archiveLines() async throws {
        let (run, expectation, directory) = try await verifiedRun()
        let lines = try String(contentsOf: run.archiveURL, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == run.built.archive.count + run.outcome.archived.count)
        for (index, line) in lines.enumerated() {
            let missing = directory.appendingPathComponent("archive-missing-\(index).ndjson")
            try lines.enumerated().filter { $0.offset != index }.map { $0.element + "\n" }.joined()
                .write(to: missing, atomically: true, encoding: .utf8)
            var mismatches = try verify(run, expectation, in: directory, archive: missing)
            #expect(mismatches.contains { $0.column == "_archive.missing" }, "line \(index)")

            let extra = directory.appendingPathComponent("archive-extra-\(index).ndjson")
            try (lines.map { $0 + "\n" } + [line + "\n"]).joined().write(to: extra, atomically: true, encoding: .utf8)
            mismatches = try verify(run, expectation, in: directory, archive: extra)
            #expect(mismatches.contains { $0.column == "_archive.extra" }, "line \(index)")

            // A builder line keeps its key but loses or changes its payload.
            var object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            guard object["_pk"] != nil, var row = object["row"] as? [String: Any], let field = row.keys.sorted().first(where: { !(row[$0] is NSNull) }) else { continue }
            for payload in [[String: Any](), row.merging([field: NSNull()]) { $1 }] {
                row = payload
                object["row"] = row
                let changed = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
                let file = directory.appendingPathComponent("archive-payload-\(index)-\(payload.count).ndjson")
                try lines.enumerated().map { ($0.offset == index ? changed : String($0.element)) + "\n" }.joined()
                    .write(to: file, atomically: true, encoding: .utf8)
                mismatches = try verify(run, expectation, in: directory, archive: file)
                #expect(mismatches.contains { $0.column == "_archive.row" }, "line \(index) payload")
            }
        }
    }
}
