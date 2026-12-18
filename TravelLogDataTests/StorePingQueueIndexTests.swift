//
//  StorePingQueueIndexTests.swift
//  TravelLogDataTests
//
//  Store migration 3 adds partial indexes for the ping work queues (not yet
//  geocoded, not yet clustered) and the live reentry cursor. Pins that an
//  existing version-2 store (the previous release) and a version-1 store
//  upgrade with every row of every table intact, that the app's
//  own fetches (a Bool bound with `IS ?`, a source with `IS ? COLLATE SWIFT`)
//  search those indexes instead of scanning the table, and that binding the
//  other value still returns the right rows.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Store ping queue indexes")
struct StorePingQueueIndexTests {

    private static let base = Date(timeIntervalSince1970: 1_700_000_000)

    private static let indexNames: Set<String> = [
        "location_ping_ungeocoded_timestamp", "location_ping_ungeocoded_h3_index_res6",
        "location_ping_unprocessed_timestamp", "location_ping_live_newest",
    ]

    /// Every table's rows, each as its column values, sorted: the whole
    /// store's content independent of row order.
    private func snapshot(_ db: SQLiteConnection) throws -> [String: [[String]]] {
        var tables: [String: [[String]]] = [:]
        for row in try db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") {
            guard let table = String(sqlValue: row[0]) else { continue }
            tables[table] = try db.query("SELECT * FROM \"\(table)\"")
                .map { row in
                    row.map { value -> String in
                        if case .blob(let data) = value { return "blob:" + data.map { String(format: "%02x", $0) }.joined() }
                        return String(describing: value)
                    }
                }
                .sorted { $0.lexicographicallyPrecedes($1) }
        }
        return tables
    }

    /// The partial indexes `pragma_index_list` reports on `location_ping`.
    private func partialIndexes(_ db: SQLiteConnection) throws -> Set<String> {
        Set(try db.query("SELECT name FROM pragma_index_list('location_ping') WHERE partial = 1")
            .compactMap { String(sqlValue: $0[0]) })
    }

    /// A store at `version`, built by the frozen migrations before it, with
    /// pings of both flag values and sources; from version 2 also nonzero
    /// sync generations, a tombstone, record metadata and engine state.
    private func makeStore(version: Int) throws -> (URL, [String: [[String]]]) {
        let url = TestSupport.temporaryStoreURL()
        let db = try SQLiteConnection(path: url.path, readOnly: false)
        for migration in StoreSchemaSQL.migrations.prefix(version) { try db.execute(migration) }
        try db.execute("PRAGMA user_version = \(version)")
        let pings: [(Int, Int, String)] = [(0, 0, "liveSLC"), (1, 0, "foregroundStream"),
                                            (0, 1, "photoImport"), (1, 1, "liveSLC")]
        for (offset, (geocoded, processed, source)) in pings.enumerated() {
            _ = try db.run("""
                INSERT INTO "location_ping" ("id", "timestamp", "latitude", "longitude", "horizontal_accuracy",
                    "h3_index_res6", "is_geocoded", "is_processed", "source_raw")
                VALUES (?, ?, 44.3, 12.9, 10, '86abc', ?, ?, ?)
                """, [UUID().sqlValue, Self.base.addingTimeInterval(Double(offset) * 60).sqlValue,
                      .integer(Int64(geocoded)), .integer(Int64(processed)), .text(source)])
        }
        if version >= 2 {
            _ = try db.run(#"UPDATE "location_ping" SET "sync_generation" = "pk" + 2"#)
            _ = try db.run(#"INSERT INTO "sync_tombstone" VALUES ('LocationPing', ?, ?, 3)"#,
                           [UUID().sqlValue, Self.base.sqlValue])
            _ = try db.run("""
                INSERT INTO "sync_record_metadata" VALUES ('_user', 'zone', 'record', 'LocationPing', ?,
                    X'0102', NULL, 4, NULL, '[]')
                """, [UUID().sqlValue])
            _ = try db.run(#"INSERT INTO "sync_state" VALUES ('_user', 'zone', X'0304', 7, NULL, 1)"#)
        }
        let before = try snapshot(db)
        #expect(try partialIndexes(db).isDisjoint(with: Self.indexNames))
        try db.close()
        return (url, before)
    }

    @Test("a previous-release store upgrades with every row intact and the four partial indexes",
          arguments: [1, 2])
    func upgradeKeepsRows(from version: Int) throws {
        #expect(StoreSchemaSQL.currentVersion == 3, "a later migration needs its own upgrade test")
        let (url, before) = try makeStore(version: version)

        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        try container.database.read { db in
            #expect(try db.scalarInt("PRAGMA user_version") == 3)
            #expect(try partialIndexes(db) == Self.indexNames)
            let after = try snapshot(db)
            // Every column the old file had is unchanged; a column a later
            // migration added (version 2's sync generation) holds its default.
            for (table, rows) in before {
                let upgraded = after[table] ?? []
                #expect(upgraded.map { Array($0.prefix(rows.first?.count ?? 0)) } == rows, "\(table)")
                for row in upgraded {
                    #expect(row.dropFirst(rows.first?.count ?? row.count).allSatisfy { $0 == "integer(0)" }, "\(table)")
                }
            }
        }
        let pings = try ModelContext(container).fetch(FetchDescriptor<LocationPing>())
        #expect(pings.map(\.isGeocoded) == [false, true, false, true])
        #expect(pings.map(\.isProcessed) == [false, false, true, true])
    }

    private func seed(_ context: ModelContext) throws {
        let sources = [DataSource.liveSLC, .photoImport, .foregroundStream, .photoImport]
        for i in 0..<40 {
            let ping = LocationPing(
                timestamp: Self.base.addingTimeInterval(Double(i % 20) * 60), latitude: 44.3, longitude: 12.9,
                horizontalAccuracy: 10, h3IndexRes6: "86\(i % 4)")
            ping.isGeocoded = i % 3 != 0
            ping.isProcessed = i % 5 != 0
            ping.sourceRaw = sources[i % sources.count].rawValue
            context.insert(ping)
        }
        try context.save()
    }

    /// The plan of the SQL a fetch of `descriptor` sends (clean context).
    private func plan(_ descriptor: FetchDescriptor<LocationPing>, in container: ModelContainer) throws -> String {
        let table = LocationPing.table
        let predicate = PredicatePlan(descriptor.predicate, table: table)
        #expect(predicate.isExact)
        let order = SortPlan(descriptor.sortBy, table: table).orderSQL.map { "\($0), \"pk\"" } ?? "\"pk\""
        var sql = "EXPLAIN QUERY PLAN SELECT \(table.selectList) FROM \"\(table.tableName)\""
        if let condition = predicate.whereSQL { sql += " WHERE \(condition)" }
        sql += " ORDER BY \(order)"
        if let limit = descriptor.fetchLimit { sql += " LIMIT \(limit) OFFSET 0" }
        let rows = try container.database.read { try $0.query(sql, predicate.binds) }
        return rows.compactMap { String(sqlValue: $0.last ?? .null) }.joined(separator: " | ")
    }

    @Test("the queue and cursor fetches search their partial indexes, and return the right rows")
    func fetchesSearchPartialIndexes() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        try seed(context)
        let all = try context.fetch(FetchDescriptor<LocationPing>())

        var oldestUngeocoded = FetchDescriptor<LocationPing>(
            predicate: #Predicate { $0.isGeocoded == false }, sortBy: [SortDescriptor(\.timestamp)])
        oldestUngeocoded.fetchLimit = 1
        #expect(try plan(oldestUngeocoded, in: container).contains("location_ping_ungeocoded_timestamp"))

        let h3 = "862"
        let cell = FetchDescriptor<LocationPing>(predicate: #Predicate { $0.isGeocoded == false && $0.h3IndexRes6 == h3 })
        #expect(try plan(cell, in: container).contains("location_ping_ungeocoded_h3_index_res6"))
        #expect(Set(try context.fetch(cell).map(\.id))
            == Set(all.filter { !$0.isGeocoded && $0.h3IndexRes6 == h3 }.map(\.id)))

        let unprocessed = FetchDescriptor<LocationPing>(
            predicate: #Predicate { $0.isProcessed == false }, sortBy: [SortDescriptor(\.timestamp)])
        #expect(try plan(unprocessed, in: container).contains("location_ping_unprocessed_timestamp"))
        #expect(try context.fetchCount(unprocessed) == all.count { !$0.isProcessed })

        // The other bound value is no partial index's: it must still read every row.
        let processed = FetchDescriptor<LocationPing>(predicate: #Predicate { $0.isProcessed == true })
        #expect(try context.fetchCount(processed) == all.count { $0.isProcessed })
        let geocoded = FetchDescriptor<LocationPing>(predicate: #Predicate { $0.isGeocoded == true })
        #expect(try context.fetchCount(geocoded) == all.count { $0.isGeocoded })

        // The live reentry cursor (`PingRecorder.restoreLastH3Index`).
        let live = DataSource.liveSLC.rawValue, stream = DataSource.foregroundStream.rawValue
        var newestLive = FetchDescriptor<LocationPing>(
            predicate: #Predicate { $0.sourceRaw == live || $0.sourceRaw == stream },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        newestLive.fetchLimit = 1
        let cursorPlan = try plan(newestLive, in: container)
        #expect(cursorPlan.contains("location_ping_live_newest") && !cursorPlan.contains("TEMP B-TREE"), "\(cursorPlan)")
        // Newest live timestamp, then the first of its ties in row order.
        let expected = all.filter { $0.sourceRaw == live || $0.sourceRaw == stream }
            .min { ($1.timestamp, $0.persistentBackingData.rowID) < ($0.timestamp, $1.persistentBackingData.rowID) }
        #expect(try context.fetch(newestLive).map(\.id) == [try #require(expected).id])
    }
}
