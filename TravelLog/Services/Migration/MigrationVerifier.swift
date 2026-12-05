//
//  MigrationVerifier.swift
//  TravelLog
//
//  Checks the closed staging store and the run's archive against what the
//  post-manifest says they must hold (`MigrationExpectation`), before
//  activation (plan 1.5):
//  - per table, streamed: the row count, every row by its identity, every
//    column bit-exact by its snake_case name, `sync_generation` 0, and every
//    stay's and title's `trip_id` naming a staged trip;
//  - every post-manifest attribute has its column, and staging has no
//    column but those and the store's own (`pk`, `sync_generation`);
//  - the archive holds exactly the expected lines, and every post-manifest
//    row is staged or archived;
//  - `change_log` pruned, `sync_*` empty, `store_meta.store_id` present.
//  A mismatch records names and counts only, never values.
//  Ships in the migration release only.
//

import Foundation

nonisolated enum MigrationVerifier {
    struct Options: Sendable {
        /// Staging must hold no `change_log` rows (pruned before closing).
        var requirePrunedChangeLog = true

        init(requirePrunedChangeLog: Bool = true) { self.requirePrunedChangeLog = requirePrunedChangeLog }
    }

    struct Report: Sendable, Equatable {
        var mismatches: [MigrationMismatch] = []
        /// Entity name -> staged rows.
        var stagedCounts: [String: Int] = [:]
        /// Archive reason -> lines in the archive file.
        var archivedByReason: [String: Int] = [:]

        var isVerified: Bool { mismatches.isEmpty }
    }

    /// Opens the closed staging store at `url` read-only (it must exist).
    static func verify(
        stagingAt url: URL, post: LegacyManifest, archiveAt archiveURL: URL, options: Options = .init()
    ) throws(MigrationCheckError) -> Report {
        let expectation = try MigrationExpectation.compute(post: post)
        return try verify(stagingAt: url, expectation: expectation, archiveAt: archiveURL, options: options)
    }

    static func verify(
        stagingAt url: URL, expectation: MigrationExpectation, archiveAt archiveURL: URL, options: Options = .init()
    ) throws(MigrationCheckError) -> Report {
        let archive = try MigrationArchiveFile.read(at: archiveURL)
        do {
            let db = try SQLiteConnection(path: url.path(percentEncoded: false), readOnly: true, mustExist: true)
            defer { try? db.close() }
            var check = Check(db: db, expectation: expectation, archive: archive, options: options)
            return try check.run()
        } catch {
            throw MigrationCheckError(error)
        }
    }

    /// Bit-exact: REAL by bit pattern, TEXT by UTF-8 bytes (Swift's `==`
    /// would equate canonically equivalent spellings).
    static func same(_ a: SQLValue, _ b: SQLValue) -> Bool {
        switch (a, b) {
        case (.real(let x), .real(let y)): x.bitPattern == y.bitPattern
        case (.text(let x), .text(let y)): x.utf8.elementsEqual(y.utf8)
        default: a == b
        }
    }

    private static let pageSize = 2_000

    private struct Check {
        let db: SQLiteConnection
        let expectation: MigrationExpectation
        let archive: [MigrationArchiveLine]
        let options: Options
        var report = Report()
        var mismatches: [MigrationMismatch] = []
        /// Identities found in staging, per entity.
        var staged: [BackupEntity: Set<SQLValue>] = [:]

        init(db: SQLiteConnection, expectation: MigrationExpectation, archive: [MigrationArchiveLine], options: Options) {
            self.db = db
            self.expectation = expectation
            self.archive = archive
            self.options = options
        }

        mutating func mismatch(_ entity: String, _ column: String, _ count: Int = 1) {
            guard count > 0 else { return }
            mismatches.append(MigrationMismatch(entity: entity, column: column, count: count))
        }

        mutating func run() throws -> Report {
            try checkStore()
            for entity in BackupEntity.allCases {
                if let table = expectation.tables[entity] {
                    try checkTable(table)
                } else {
                    // The post-manifest has no such entity: staging holds none.
                    let count = try db.scalarInt("SELECT COUNT(*) FROM \"\(entity.stagingTable)\"")
                    report.stagedCounts[entity.rawValue] = count
                    mismatch(entity.rawValue, "_row.extra", count)
                }
            }
            for entity in [BackupEntity.stay, .tripTitleVariant] {
                let table = entity.stagingTable
                mismatch(entity.rawValue, "_fk.trip_id", try db.scalarInt("""
                    SELECT COUNT(*) FROM "\(table)" WHERE "trip_id" IS NOT NULL
                    AND "trip_id" NOT IN (SELECT "id" FROM "trip")
                    """))
            }
            checkArchive()
            report.mismatches = MigrationMismatch.folded(mismatches)
            return report
        }

        mutating func checkStore() throws {
            let storeID = try db.query("SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = 'store_id'").first?.first
            if UUID(sqlValue: storeID ?? .null) == nil { mismatch("store", "store_meta") }
            if options.requirePrunedChangeLog {
                mismatch("store", "change_log", try db.scalarInt("SELECT COUNT(*) FROM \"change_log\""))
            }
            for table in ["sync_tombstone", "sync_record_metadata", "sync_state"] {
                mismatch("store", table, try db.scalarInt("SELECT COUNT(*) FROM \"\(table)\""))
            }
        }

        mutating func checkTable(_ table: MigrationExpectation.Table) throws {
            let name = table.entity.rawValue
            let sqlTable = table.entity.stagingTable
            let present = Set(try db.query("SELECT \"name\" FROM pragma_table_info(?)", [.text(sqlTable)]).compactMap {
                if case .text(let column)? = $0.first { column } else { nil }
            })
            // Every expected column exists; nothing else but the store's own.
            var compared: [(index: Int, column: String)] = []
            for (index, column) in table.columns.enumerated() {
                if present.contains(column) { compared.append((index, column)) } else { mismatch(name, column, max(table.rows.count, 1)) }
            }
            let known = Set(table.columns).union(["pk", "sync_generation"])
            mismatch(name, "_column", present.subtracting(known).count)
            guard present.contains(table.identityColumn) else { return }

            let count = try db.scalarInt("SELECT COUNT(*) FROM \"\(sqlTable)\"")
            report.stagedCounts[name] = count
            if count != table.rows.count { mismatch(name, "_count", abs(count - table.rows.count)) }

            let hasGeneration = present.contains("sync_generation")
            if !hasGeneration { mismatch(name, "sync_generation", max(count, 1)) }
            let selected = ["pk", table.identityColumn] + compared.map(\.column) + (hasGeneration ? ["sync_generation"] : [])
            let sql = "SELECT \(selected.map { "\"\($0)\"" }.joined(separator: ", ")) FROM \"\(sqlTable)\" "
                + "WHERE \"pk\" > ? ORDER BY \"pk\" LIMIT \(MigrationVerifier.pageSize)"
            var seen = Set<SQLValue>()
            var counts: [String: Int] = [:]
            var after: Int64 = .min
            while true {
                let page = try db.query(sql, [.integer(after)])
                for row in page {
                    if case .integer(let pk) = row[0] { after = pk }
                    let identity = row[1]
                    guard let expected = table.rows[identity], seen.insert(identity).inserted else {
                        counts["_row.extra", default: 0] += 1
                        continue
                    }
                    for (offset, column) in compared.enumerated()
                    where !MigrationVerifier.same(row[2 + offset], expected[column.index]) {
                        counts[column.column, default: 0] += 1
                    }
                    if hasGeneration, row[row.count - 1] != .integer(0) { counts["sync_generation", default: 0] += 1 }
                }
                if page.count < MigrationVerifier.pageSize { break }
            }
            counts["_row.missing"] = table.rows.keys.filter { !seen.contains($0) }.count
            for (column, count) in counts { mismatch(name, column, count) }
            staged[table.entity] = seen
        }

        mutating func checkArchive() {
            var actual: [MigrationExpectation.ArchiveKey: Int] = [:]
            for line in archive {
                let key = MigrationExpectation.ArchiveKey(
                    entity: line.entity, pk: line.pk, id: line.pk == nil ? line.id : nil, reason: line.reason)
                actual[key, default: 0] += 1
                report.archivedByReason[line.reason, default: 0] += 1
                // A builder line holds the left-out row in full, unchanged.
                if let expected = expectation.archivedRows[key], !Self.sameRow(line.row, expected) {
                    mismatch(line.entity, "_archive.row")
                }
            }
            var missing: [String: Int] = [:]
            var extra: [String: Int] = [:]
            for (key, count) in expectation.archive where (actual[key] ?? 0) < count {
                missing[key.entity, default: 0] += count - (actual[key] ?? 0)
            }
            for (key, count) in actual where (expectation.archive[key] ?? 0) < count {
                extra[key.entity, default: 0] += count - (expectation.archive[key] ?? 0)
            }
            for (entity, count) in missing { mismatch(entity, "_archive.missing", count) }
            for (entity, count) in extra { mismatch(entity, "_archive.extra", count) }

            // Accounting: every post-manifest row is staged (by its identity)
            // or archived (the builder by `_pk`, the importer by id).
            var archivedPKs: [String: Set<Int64>] = [:]
            var archivedIDs: [String: Set<UUID>] = [:]
            for line in archive {
                if let pk = line.pk { archivedPKs[line.entity, default: []].insert(pk) }
                if line.pk == nil, let id = line.id { archivedIDs[line.entity, default: []].insert(id) }
            }
            for (entity, table) in expectation.tables {
                let stagedIdentities = staged[entity] ?? []
                let pks = archivedPKs[entity.rawValue] ?? []
                let ids = Set((archivedIDs[entity.rawValue] ?? []).map(\.sqlValue))
                let unaccounted = table.postRows.filter { row in
                    if stagedIdentities.contains(row.identity) || pks.contains(row.pk) { return false }
                    return !ids.contains(Self.importerIdentity(of: row.identity, entity: entity))
                }.count
                mismatch(entity.rawValue, "_unaccounted", unaccounted)
            }
        }

        static func sameRow(_ row: [String: LegacyStoreGateway.Value]?, _ expected: [String: LegacyStoreGateway.Value]) -> Bool {
            guard let row, row.count == expected.count else { return false }
            return expected.allSatisfy { key, value in row[key].map { MigrationStageVerifier.same($0, value) } ?? false }
        }

        /// The id the importer archives a row under: its own, or for a
        /// natural-key entity the natural-key id.
        static func importerIdentity(of identity: SQLValue, entity: BackupEntity) -> SQLValue {
            switch (entity, identity) {
            case (.hexVisit, .text(let h3)): BackupNaturalKey.id(entity: .hexVisit, key: h3).sqlValue
            case (.yearWrapped, .integer(let year)): BackupNaturalKey.id(entity: .yearWrapped, key: String(year)).sqlValue
            default: identity
            }
        }
    }
}
