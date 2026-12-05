//
//  StoreSync.swift
//  TravelLog
//
//  The store's side of the iCloud sync seam (`SyncStore`). The sync layer
//  sees tables, columns and row ids, never models or contexts. Remote batches
//  are written straight to the tables in one transaction logged
//  origin=remote; contexts then refresh from the broadcast like after any
//  other save. Bookkeeping (tombstones, per-row generations, record metadata,
//  engine state) lives in the same database, from schema migration 2.
//

import Foundation

// MARK: - Hooks

/// The sync layer's callback for local commits, held by the container so
/// every context's save reaches it.
nonisolated final class StoreSyncHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (Int64) -> Void)?

    func setLocalChangeHandler(_ handler: (@Sendable (Int64) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    /// After a commit that logged origin=local changes, outside the write.
    func localCommit(_ newestSeq: Int64) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(newestSeq)
    }
}

// MARK: - Tombstones and generations

nonisolated enum StoreSyncSQL {
    /// change_log op of a UUID a row gave up (not a `StoreChangeOp`: change
    /// readers never see it; the sync outbox reads it as a delete).
    static let retiredOp: Int64 = 4

    /// Records that `id` was deleted at `generation`; an existing tombstone
    /// keeps the larger generation.
    static func writeTombstone(table: String, id: UUID, generation: Int64, at: Double, _ db: SQLiteConnection) throws {
        for id in recordIDs(table: table, id: id) { try writeOneTombstone(table: table, id: id, generation: generation, at: at, db) }
    }

    /// The ids a row's tombstone and generation live under: its own, and for
    /// a singleton table also the fixed id its record is named by (a local
    /// copy keeps its own UUID).
    static func recordIDs(table: String, id: UUID) -> [UUID] {
        guard SyncRecordNaming.descriptor(for: table)?.identity == .singleton else { return [id] }
        let singleton = SyncRecordNaming.singletonID(entity: table)
        return id == singleton ? [id] : [id, singleton]
    }

    private static func writeOneTombstone(table: String, id: UUID, generation: Int64, at: Double, _ db: SQLiteConnection) throws {
        _ = try db.run(
            """
            INSERT INTO "sync_tombstone" ("entity", "id", "deleted_at", "generation") VALUES (?, ?, ?, ?)
            ON CONFLICT ("entity", "id") DO UPDATE SET
                "deleted_at" = CASE WHEN excluded."generation" >= "generation" THEN excluded."deleted_at" ELSE "deleted_at" END,
                "generation" = MAX("generation", excluded."generation")
            """,
            [.text(table), id.sqlValue, .real(at), .integer(generation)])
    }

    /// A local row took `id` (an insert, or a UUID change): it is the next
    /// generation after the id's tombstone, which it clears. A UUID change
    /// with no tombstone starts a new record at generation 0.
    static func claim(table: String, id: UUID, pk: Int64, isNewIdentity: Bool, _ db: SQLiteConnection) throws {
        var tombstone: Int64?
        for recordID in recordIDs(table: table, id: id) {
            let rows = try db.query(
                "DELETE FROM \"sync_tombstone\" WHERE \"entity\" = ? AND \"id\" = ? RETURNING \"generation\"",
                [.text(table), recordID.sqlValue])
            if case .integer(let value)? = rows.first?.first { tombstone = max(tombstone ?? value, value) }
        }
        let generation: Int64
        if let tombstone {
            generation = tombstone + 1
        } else if isNewIdentity {
            generation = 0
        } else {
            return
        }
        _ = try db.run("UPDATE \"\(table)\" SET \"sync_generation\" = ? WHERE \"pk\" = ?", [.integer(generation), .integer(pk)])
    }
}

// MARK: - Catalog

/// One synced table as the sync layer names it.
nonisolated struct StoreSyncTable: Sendable {
    let entityName: String
    let tableName: String
    /// Column names in table order (column 0 is "id"), without "pk" and
    /// "sync_generation".
    let columns: [String]
    let columnIndex: [String: Int]
    let defaults: SyncColumns
    let naturalKey: String?
    let touching: StoreChange

    /// "id", ..., "sync_generation".
    var selectList: String { (columns + ["sync_generation"]).map { "\"\($0)\"" }.joined(separator: ", ") }

    func columnNames(mask: UInt64) -> Set<String> {
        var names = Set<String>()
        for (index, name) in columns.enumerated() where mask & (UInt64(1) << UInt64(index)) != 0 { names.insert(name) }
        return names
    }

    func row(_ values: [SQLValue]) -> SyncRow? {
        guard values.count == columns.count + 1, let id = UUID(sqlValue: values[0]),
              case .integer(let generation) = values[columns.count] else { return nil }
        var columnValues = SyncColumns()
        for (index, name) in columns.enumerated() { columnValues[name] = SyncValue(values[index]) }
        return SyncRow(entity: tableName, id: id, columns: columnValues, generation: generation)
    }
}

nonisolated enum StoreSyncCatalog {
    /// By table name.
    static let tables: [String: StoreSyncTable] = {
        var result: [String: StoreSyncTable] = [:]
        for type in StoreModelTypes.all {
            let table = describe(type)
            result[table.tableName] = table
        }
        return result
    }()

    /// By model entity name (the change_log's).
    static let byEntity: [String: StoreSyncTable] = {
        var result: [String: StoreSyncTable] = [:]
        for table in tables.values { result[table.entityName] = table }
        return result
    }()

    private static func describe<M: PersistentModel>(_ type: M.Type) -> StoreSyncTable {
        let table = M.table
        // A fresh object carries the models' default values.
        let blank = M(backing: ModelBacking())
        var defaults = SyncColumns()
        for column in table.columns { defaults[column.name] = SyncValue(column.encode(blank)) }
        let names = table.columns.map(\.name)
        var index: [String: Int] = [:]
        for (i, name) in names.enumerated() { index[name] = i }
        return StoreSyncTable(
            entityName: table.entityName, tableName: table.tableName, columns: names, columnIndex: index,
            defaults: defaults, naturalKey: SyncRecordNaming.naturalKeyColumn(for: table.tableName),
            touching: touching[table.tableName] ?? .all)
    }

    /// What a write to each table changes for `StoreChangeTracker` (a stay
    /// or a title variant is part of its trip).
    private static let touching: [String: StoreChange] = [
        "stay": [.stay, .trip], "trip": .trip, "trip_title_variant": .trip, "location_ping": .locationPing,
        "hex_visit": .hexVisit, "planned_trip": .plannedTrip, "home": .home, "routine_place": .routinePlace,
        "photo_import_state": .photoImportState, "hidden_photo": .hiddenPhoto, "pinned_photo": .pinnedPhoto,
        "year_wrapped": .yearWrapped, "home_area_override": .homeAreaOverride, "visit": .visit,
        "temporary_home": .temporaryHome,
    ]
}

nonisolated extension SyncValue {
    init(_ value: SQLValue) {
        switch value {
        case .null: self = .null
        case .integer(let v): self = .integer(v)
        case .real(let v): self = .real(v)
        case .text(let v): self = .text(v)
        case .blob(let v): self = .blob(v)
        }
    }

    var storeValue: SQLValue {
        switch self {
        case .null: .null
        case .integer(let v): .integer(v)
        case .real(let v): .real(v)
        case .text(let v): .text(v)
        case .blob(let v): .blob(v)
        }
    }
}

// MARK: - The SyncStore

/// `SyncStore` over a container's database.
nonisolated final class StoreSyncAdapter: SyncStore {
    let container: ModelContainer
    private let gate: PipelineGate

    init(container: ModelContainer, gate: PipelineGate = .shared) {
        self.container = container
        self.gate = gate
    }

    private var database: StoreDatabase { container.database }
    private static let chunkSize = 500

    func syncSchema() -> [String: SyncTableSchema] {
        StoreSyncCatalog.tables.mapValues { SyncTableSchema(defaults: $0.defaults) }
    }

    func setLocalChangeHandler(_ handler: (@Sendable (Int64) -> Void)?) {
        container.syncHooks.setLocalChangeHandler(handler)
    }

    // MARK: Local changes

    func localChanges(after seq: Int64, limit: Int) throws -> SyncLocalChangePage {
        try database.read { db in
            // A cursor the log no longer covers (pruned past it), or one from
            // another history of this file: the sync layer re-sends everything.
            guard seq >= (try database.prunedThrough(db)), seq <= (try database.newestSeq(db)) else {
                return SyncLocalChangePage(changes: [], cursorExpired: true)
            }
            let rows = try db.query(
                """
                SELECT "seq", "entity", "id", "previous_id", "op", "columns" FROM "change_log"
                WHERE "seq" > ? AND "origin" = ? ORDER BY "seq" LIMIT ?
                """,
                [.integer(seq), .integer(Int64(StoreChangeRecord.local)), .integer(Int64(max(limit, 0)))])
            var changes: [SyncLocalChange] = []
            for row in rows {
                guard case .integer(let seq) = row[0], case .text(let entity) = row[1],
                      let table = StoreSyncCatalog.byEntity[entity], let id = UUID(sqlValue: row[2]),
                      case .integer(let op) = row[4], case .integer(let mask) = row[5] else { continue }
                let all = Set(table.columns)
                switch op {
                case Int64(StoreChangeOp.insert.rawValue):
                    changes.append(SyncLocalChange(seq: seq, entity: table.tableName, id: id, op: .upsert, changedColumns: all))
                case Int64(StoreChangeOp.update.rawValue):
                    // A row that took a new UUID is a new record: all of it.
                    let columns = UUID(sqlValue: row[3]) != nil ? all : table.columnNames(mask: UInt64(bitPattern: mask))
                    changes.append(SyncLocalChange(seq: seq, entity: table.tableName, id: id, op: .upsert, changedColumns: columns))
                case Int64(StoreChangeOp.delete.rawValue), StoreSyncSQL.retiredOp:
                    changes.append(SyncLocalChange(seq: seq, entity: table.tableName, id: id, op: .delete, changedColumns: []))
                default:
                    continue
                }
            }
            return SyncLocalChangePage(changes: changes, cursorExpired: false)
        }
    }

    func latestChangeSeq() throws -> Int64 {
        try database.read { try database.newestSeq($0) }
    }

    // MARK: Rows

    func rows(_ keys: [SyncRowKey]) throws -> [SyncRowKey: SyncRow] {
        var result: [SyncRowKey: SyncRow] = [:]
        try database.read { db in
            for (entity, ids) in Dictionary(grouping: keys, by: \.entity) {
                guard let table = StoreSyncCatalog.tables[entity] else { continue }
                let unique = Array(Set(ids.map(\.id)))
                for start in stride(from: 0, to: unique.count, by: Self.chunkSize) {
                    let chunk = unique[start..<min(start + Self.chunkSize, unique.count)]
                    let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"id\" IN (\(Self.placeholders(chunk.count)))"
                    for values in try db.query(sql, chunk.map(\.sqlValue)) {
                        guard let row = table.row(values) else { continue }
                        result[SyncRowKey(entity: entity, id: row.id)] = row
                    }
                }
            }
        }
        return result
    }

    func rows(of entity: String, after id: UUID?, limit: Int) throws -> [SyncRow] {
        guard let table = StoreSyncCatalog.tables[entity] else { return [] }
        return try database.read { db in
            var sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\""
            var binds: [SQLValue] = []
            if let id {
                sql += " WHERE \"id\" > ?"
                binds.append(id.sqlValue)
            }
            sql += " ORDER BY \"id\" LIMIT ?"
            binds.append(.integer(Int64(max(limit, 0))))
            return try db.query(sql, binds).compactMap { table.row($0) }
        }
    }

    func rows(of entity: String, naturalKeys: [SyncValue]) throws -> [SyncRow] {
        guard let table = StoreSyncCatalog.tables[entity], let key = table.naturalKey, !naturalKeys.isEmpty
        else { return [] }
        let unique = Array(Set(naturalKeys))
        return try database.read { db in
            var result: [SyncRow] = []
            for start in stride(from: 0, to: unique.count, by: Self.chunkSize) {
                let chunk = unique[start..<min(start + Self.chunkSize, unique.count)]
                let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"\(key)\" IN (\(Self.placeholders(chunk.count)))"
                result += try db.query(sql, chunk.map(\.storeValue)).compactMap { table.row($0) }
            }
            return result
        }
    }

    // MARK: Tombstones

    func tombstones(_ keys: [SyncRowKey]) throws -> [SyncRowKey: Int64] {
        var result: [SyncRowKey: Int64] = [:]
        try database.read { db in
            for (entity, ids) in Dictionary(grouping: keys, by: \.entity) {
                let unique = Array(Set(ids.map(\.id)))
                for start in stride(from: 0, to: unique.count, by: Self.chunkSize) {
                    let chunk = unique[start..<min(start + Self.chunkSize, unique.count)]
                    let rows = try db.query(
                        """
                        SELECT "id", "generation" FROM "sync_tombstone"
                        WHERE "entity" = ? AND "id" IN (\(Self.placeholders(chunk.count)))
                        """,
                        [.text(entity)] + chunk.map(\.sqlValue))
                    for row in rows {
                        guard let id = UUID(sqlValue: row[0]), case .integer(let generation) = row[1] else { continue }
                        result[SyncRowKey(entity: entity, id: id)] = generation
                    }
                }
            }
        }
        return result
    }

    func tombstones(of entity: String, after id: UUID?, limit: Int) throws -> [SyncTombstone] {
        try database.read { db in
            var sql = "SELECT \"id\", \"generation\" FROM \"sync_tombstone\" WHERE \"entity\" = ?"
            var binds: [SQLValue] = [.text(entity)]
            if let id {
                sql += " AND \"id\" > ?"
                binds.append(id.sqlValue)
            }
            sql += " ORDER BY \"id\" LIMIT ?"
            binds.append(.integer(Int64(max(limit, 0))))
            return try db.query(sql, binds).compactMap { row in
                guard let id = UUID(sqlValue: row[0]), case .integer(let generation) = row[1] else { return nil }
                return SyncTombstone(key: SyncRowKey(entity: entity, id: id), generation: generation)
            }
        }
    }

    // MARK: Remote batches

    func applyRemote(_ batch: SyncRemoteBatch, scope: SyncScope) async throws {
        var touching: StoreChange = []
        for entity in Set(batch.upserts.map(\.row.entity) + batch.deletes.map(\.key.entity)) {
            touching.formUnion(StoreSyncCatalog.tables[entity]?.touching ?? .all)
        }
        let result: Result<Void, any Error> = await gate.runReturning(touching: touching) { [self] in
            Result { try self.applyRemoteNow(batch, scope: scope) }
        }
        try result.get()
    }

    /// `applyRemote` without the gate (the caller holds it, or tests).
    func applyRemoteNow(_ batch: SyncRemoteBatch, scope: SyncScope) throws {
        var changes = StoreChangeSet()
        try database.write { db in
            try db.transaction {
                guard try !isStale(batch, db) else { throw SyncStoreError.staleBatch }
                if let expected = batch.basedOnWipeID, try Self.committedWipeID(db) != expected {
                    throw SyncStoreError.staleBatch
                }
                let writer = RemoteWriter(db: db, rowIDs: database.rowIDs, at: Date().timeIntervalSinceReferenceDate)
                for upsert in batch.upserts { try writer.upsert(upsert) }
                for tombstone in batch.deletes { try writer.delete(tombstone) }
                try Self.saveMetadata(scope, upserting: batch.metadataUpserts, deleting: batch.metadataDeletes, db)
                if let state = batch.state { try Self.saveState(scope, state, db) }
                changes = writer.changes
            }
        }
        // Every context refreshes the rows, the main one bumps its queries.
        container.broadcast(changes, from: nil)
    }

    /// An origin=local change after `basedOnSeq` touched a row the batch writes.
    private func isStale(_ batch: SyncRemoteBatch, _ db: SQLiteConnection) throws -> Bool {
        // The log no longer shows what changed after the batch was computed.
        guard batch.basedOnSeq >= (try database.prunedThrough(db)) else { return true }
        let logged = try db.query(
            "SELECT \"entity\", \"id\", \"previous_id\" FROM \"change_log\" WHERE \"seq\" > ? AND \"origin\" = ?",
            [.integer(batch.basedOnSeq), .integer(Int64(StoreChangeRecord.local))])
        guard !logged.isEmpty else { return false }
        var touched = Set<SyncRowKey>()
        for row in logged {
            guard case .text(let entity) = row[0], let table = StoreSyncCatalog.byEntity[entity] else { continue }
            for value in [row[1], row[2]] {
                if let id = UUID(sqlValue: value) { touched.insert(SyncRowKey(entity: table.tableName, id: id)) }
            }
        }
        for upsert in batch.upserts {
            if touched.contains(SyncRowKey(entity: upsert.row.entity, id: upsert.row.id)) { return true }
            for id in upsert.replacingRowIDs where touched.contains(SyncRowKey(entity: upsert.row.entity, id: id)) {
                return true
            }
            // The local row holding the natural key under another id.
            if let table = StoreSyncCatalog.tables[upsert.row.entity], let key = table.naturalKey,
               let value = upsert.row.columns[key] {
                let holders = try db.query(
                    "SELECT \"id\" FROM \"\(table.tableName)\" WHERE \"\(key)\" = ?", [value.storeValue])
                for holder in holders {
                    if let id = UUID(sqlValue: holder[0]), touched.contains(SyncRowKey(entity: table.tableName, id: id)) {
                        return true
                    }
                }
            }
        }
        return batch.deletes.contains { touched.contains($0.key) }
    }

    // MARK: Record metadata

    func recordMetadata(_ scope: SyncScope, recordNames: [String]) throws -> [String: SyncRecordMetadata] {
        var result: [String: SyncRecordMetadata] = [:]
        let names = Array(Set(recordNames))
        try database.read { db in
            for start in stride(from: 0, to: names.count, by: Self.chunkSize) {
                let chunk = names[start..<min(start + Self.chunkSize, names.count)]
                let rows = try db.query(
                    """
                    SELECT \(Self.metadataColumns) FROM "sync_record_metadata"
                    WHERE "user_record_name" = ? AND "zone_name" = ? AND "record_name" IN (\(Self.placeholders(chunk.count)))
                    """,
                    [.text(scope.userRecordName), .text(scope.zoneName)] + chunk.map { .text($0) })
                for row in rows {
                    if let metadata = Self.metadata(row) { result[metadata.recordName] = metadata }
                }
            }
        }
        return result
    }

    func blockedRecordMetadata(_ scope: SyncScope) throws -> [SyncRecordMetadata] {
        try database.read { db in
            try db.query(
                """
                SELECT \(Self.metadataColumns) FROM "sync_record_metadata"
                WHERE "user_record_name" = ? AND "zone_name" = ? AND "blocked_payload" IS NOT NULL
                ORDER BY "record_name"
                """,
                [.text(scope.userRecordName), .text(scope.zoneName)]
            ).compactMap { Self.metadata($0) }
        }
    }

    func saveRecordMetadata(_ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String]) throws {
        guard !upserting.isEmpty || !recordNames.isEmpty else { return }
        try database.write { db in
            try db.transaction { try Self.saveMetadata(scope, upserting: upserting, deleting: recordNames, db) }
        }
    }

    func saveRecordMetadata(
        _ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String], basedOnWipeID: UUID?
    ) throws {
        guard !upserting.isEmpty || !recordNames.isEmpty else { return }
        try database.write { db in
            try db.transaction {
                guard try Self.committedWipeID(db) == basedOnWipeID else { throw SyncStoreError.wipeUnhandled }
                try Self.saveMetadata(scope, upserting: upserting, deleting: recordNames, db)
            }
        }
    }

    private static let metadataColumns = """
        "record_name", "entity", "row_id", "system_fields", "unknown_payload", "server_generation", \
        "blocked_payload", "blocked_local_dirty"
        """

    private static func metadata(_ row: [SQLValue]) -> SyncRecordMetadata? {
        guard case .text(let name) = row[0], case .text(let entity) = row[1], let rowID = UUID(sqlValue: row[2]),
              case .blob(let systemFields) = row[3], case .integer(let serverGeneration) = row[5],
              case .text(let dirtyJSON) = row[7] else { return nil }
        func data(_ value: SQLValue) -> Data? { if case .blob(let data) = value { data } else { nil } }
        let dirty = (try? JSONDecoder().decode([String].self, from: Data(dirtyJSON.utf8))) ?? []
        return SyncRecordMetadata(
            recordName: name, entity: entity, rowID: rowID, systemFields: systemFields,
            unknownPayload: data(row[4]), serverGeneration: serverGeneration,
            blockedPayload: data(row[6]), blockedLocalDirty: Set(dirty))
    }

    private static func saveMetadata(
        _ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String], _ db: SQLiteConnection
    ) throws {
        for name in recordNames {
            _ = try db.run(
                """
                DELETE FROM "sync_record_metadata" WHERE "user_record_name" = ? AND "zone_name" = ? AND "record_name" = ?
                """,
                [.text(scope.userRecordName), .text(scope.zoneName), .text(name)])
        }
        for metadata in upserting {
            let dirty = String(decoding: try JSONEncoder().encode(metadata.blockedLocalDirty.sorted()), as: UTF8.self)
            _ = try db.run(
                """
                INSERT OR REPLACE INTO "sync_record_metadata" ("user_record_name", "zone_name", \(metadataColumns))
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(scope.userRecordName), .text(scope.zoneName), .text(metadata.recordName), .text(metadata.entity),
                 metadata.rowID.sqlValue, .blob(metadata.systemFields), metadata.unknownPayload.map { .blob($0) } ?? .null,
                 .integer(metadata.serverGeneration), metadata.blockedPayload.map { .blob($0) } ?? .null, .text(dirty)])
        }
    }

    // MARK: Sync state

    func loadSyncState(_ scope: SyncScope) throws -> SyncPersistedState? {
        try database.read { db in
            let rows = try db.query(
                """
                SELECT "engine_state", "outbox_cursor", "bookkeeping" FROM "sync_state"
                WHERE "user_record_name" = ? AND "zone_name" = ?
                """,
                [.text(scope.userRecordName), .text(scope.zoneName)])
            guard let row = rows.first, case .integer(let cursor) = row[1] else { return nil }
            func data(_ value: SQLValue) -> Data? { if case .blob(let data) = value { data } else { nil } }
            return SyncPersistedState(engineState: data(row[0]), outboxCursor: cursor, bookkeeping: data(row[2]))
        }
    }

    func saveSyncState(_ scope: SyncScope, _ state: SyncPersistedState) throws {
        try database.write { db in
            try db.transaction { try Self.saveState(scope, state, db) }
        }
    }

    /// Saves the scope's state and makes it the active scope (the one whose
    /// outbox cursor bounds change_log pruning).
    private static func saveState(_ scope: SyncScope, _ state: SyncPersistedState, _ db: SQLiteConnection) throws {
        // Bookkeeping from before a wipe must not replace what it forgot.
        if let wipeID = try committedWipeID(db), state.handledWipeID != wipeID { throw SyncStoreError.wipeUnhandled }
        _ = try db.run(
            "UPDATE \"sync_state\" SET \"active\" = 0 WHERE NOT (\"user_record_name\" = ? AND \"zone_name\" = ?)",
            [.text(scope.userRecordName), .text(scope.zoneName)])
        _ = try db.run(
            """
            INSERT OR REPLACE INTO "sync_state"
                ("user_record_name", "zone_name", "engine_state", "outbox_cursor", "bookkeeping", "active")
            VALUES (?, ?, ?, ?, ?, 1)
            """,
            [.text(scope.userRecordName), .text(scope.zoneName), state.engineState.map { .blob($0) } ?? .null,
             .integer(state.outboxCursor), state.bookkeeping.map { .blob($0) } ?? .null])
    }

    func resetSyncBookkeeping(_ scope: SyncScope, keeping state: SyncPersistedState) throws {
        try database.write { db in
            try db.transaction {
                for table in ["sync_record_metadata", "sync_state"] {
                    _ = try db.run(
                        "DELETE FROM \"\(table)\" WHERE \"user_record_name\" = ? AND \"zone_name\" = ?",
                        [.text(scope.userRecordName), .text(scope.zoneName)])
                }
                try Self.saveState(scope, state, db)
            }
        }
    }

    func committedWipeID() throws -> UUID? {
        try database.read { db in try Self.committedWipeID(db) }
    }

    func forgetWipedData(
        entities: Set<String>, rewritingBookkeeping transform: (_ wipeID: UUID, _ bookkeeping: Data?) throws -> Data?
    ) throws -> Int {
        try database.write { db in
            try db.transaction {
                guard let wipeID = try Self.committedWipeID(db) else { return 0 }
                let scopes = try db.query("SELECT \"user_record_name\", \"zone_name\", \"bookkeeping\" FROM \"sync_state\"")
                var rewritten = 0
                for scope in scopes {
                    let bookkeeping: Data? = if case .blob(let data) = scope[2] { data } else { nil }
                    guard let replacement = try transform(wipeID, bookkeeping) else { continue }
                    _ = try db.run(
                        "UPDATE \"sync_state\" SET \"bookkeeping\" = ? WHERE \"user_record_name\" = ? AND \"zone_name\" = ?",
                        [.blob(replacement), scope[0], scope[1]])
                    try Self.forgetWipedMetadata(entities: entities, user: scope[0], zone: scope[1], db)
                    rewritten += 1
                }
                return rewritten
            }
        }
    }

    /// The values one scope's metadata keeps for rows of `entities` that no
    /// longer exist. The metadata itself (change tag, generation) stays, so
    /// the wipe's deletes still upload on the server's version.
    private static func forgetWipedMetadata(
        entities: Set<String>, user: SQLValue, zone: SQLValue, _ db: SQLiteConnection
    ) throws {
        for entity in entities.sorted() {
            guard let table = StoreSyncCatalog.tables[entity] else { continue }
            let rows = try db.query(
                """
                SELECT "record_name", "row_id", "blocked_payload" FROM "sync_record_metadata"
                WHERE "user_record_name" = ? AND "zone_name" = ? AND "entity" = ?
                    AND ("unknown_payload" IS NOT NULL OR "blocked_payload" IS NOT NULL)
                """,
                [user, zone, .text(entity)])
            guard !rows.isEmpty else { continue }
            // A singleton's record names a fixed id its local copy does not hold.
            let singleton = SyncRecordNaming.descriptor(for: entity)?.identity == .singleton
            for row in rows {
                let live = singleton
                    ? try db.query("SELECT 1 FROM \"\(table.tableName)\" LIMIT 1")
                    : try db.query("SELECT 1 FROM \"\(table.tableName)\" WHERE \"id\" = ?", [row[1]])
                guard live.isEmpty else { continue }
                let blocked: Data? = if case .blob(let data) = row[2] { data } else { nil }
                if let blocked, SyncPayloadCodec.isTombstone(blocked) {
                    _ = try db.run(
                        """
                        UPDATE "sync_record_metadata" SET "unknown_payload" = NULL
                        WHERE "user_record_name" = ? AND "zone_name" = ? AND "record_name" = ?
                        """,
                        [user, zone, row[0]])
                } else {
                    _ = try db.run(
                        """
                        UPDATE "sync_record_metadata"
                        SET "unknown_payload" = NULL, "blocked_payload" = NULL, "blocked_local_dirty" = '[]'
                        WHERE "user_record_name" = ? AND "zone_name" = ? AND "record_name" = ?
                        """,
                        [user, zone, row[0]])
                }
            }
        }
    }

    /// The wipe receipt Delete All Data commits with its deletions
    /// (`store_meta.wipe_receipt`).
    private static func committedWipeID(_ db: SQLiteConnection) throws -> UUID? {
        let value = try db.query(
            "SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = ?", [.text(WipeReceipt.metaKey)]).first?.first
        return value.flatMap { WipeReceipt(sqlValue: $0) }?.id
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }
}

// MARK: - Remote writes

/// Writes one remote batch's rows inside the caller's transaction, logging
/// origin=remote. No delete rules: the other device sent its own cascades
/// and nullifications, and a row may arrive before the row it references.
private nonisolated final class RemoteWriter {
    let db: SQLiteConnection
    let rowIDs: RowIDAllocator
    let at: Double
    private(set) var changes = StoreChangeSet()

    init(db: SQLiteConnection, rowIDs: RowIDAllocator, at: Double) {
        self.db = db
        self.rowIDs = rowIDs
        self.at = at
    }

    func upsert(_ upsert: SyncRemoteBatch.Upsert) throws {
        let row = upsert.row
        guard let table = StoreSyncCatalog.tables[row.entity] else { return }
        for id in upsert.replacingRowIDs where id != row.id {
            try deleteRow(table, id: id, tombstone: nil)
        }
        // A local row holding the natural key under another id gives way.
        if let key = table.naturalKey, let value = row.columns[key] {
            let holders = try db.query(
                "SELECT \"id\" FROM \"\(table.tableName)\" WHERE \"\(key)\" = ? AND \"id\" IS NOT ?",
                [value.storeValue, row.id.sqlValue])
            for holder in holders {
                if let id = UUID(sqlValue: holder[0]) { try deleteRow(table, id: id, tombstone: nil) }
            }
        }
        let existing = try db.query(
            "SELECT \"pk\", \(table.selectList) FROM \"\(table.tableName)\" WHERE \"id\" = ?", [row.id.sqlValue])
        if let current = existing.first, case .integer(let pk) = current[0] {
            var assignments: [String] = []
            var binds: [SQLValue] = []
            var mask: UInt64 = 0
            for (index, name) in table.columns.enumerated() where index > 0 {
                // A payload key the batch doesn't carry keeps the local value.
                guard let value = row.columns[name], value != SyncValue(current[index + 1]) else { continue }
                assignments.append("\"\(name)\" = ?")
                binds.append(value.storeValue)
                mask |= UInt64(1) << UInt64(index)
            }
            if current[table.columns.count + 1] != .integer(row.generation) {
                assignments.append("\"sync_generation\" = ?")
                binds.append(.integer(row.generation))
            }
            if !assignments.isEmpty {
                _ = try db.run(
                    "UPDATE \"\(table.tableName)\" SET \(assignments.joined(separator: ", ")) WHERE \"pk\" = ?",
                    binds + [.integer(pk)])
            }
            if mask != 0 { try log(table, pk: pk, id: row.id, op: .update, mask: mask) }
        } else {
            let pk = rowIDs.allocate(table.tableName)
            var values: [SQLValue] = [.integer(pk)]
            for name in table.columns {
                values.append(name == "id" ? row.id.sqlValue : (row.columns[name] ?? table.defaults[name] ?? .null).storeValue)
            }
            values.append(.integer(row.generation))
            let names = (["pk"] + table.columns + ["sync_generation"]).map { "\"\($0)\"" }.joined(separator: ", ")
            _ = try db.run(
                "INSERT INTO \"\(table.tableName)\" (\(names)) VALUES (\(Array(repeating: "?", count: values.count).joined(separator: ", ")))",
                values)
            try log(table, pk: pk, id: row.id, op: .insert, mask: .max)
        }
        // This generation supersedes the delete that ended an older one.
        _ = try db.run(
            "DELETE FROM \"sync_tombstone\" WHERE \"entity\" = ? AND \"id\" = ? AND \"generation\" < ?",
            [.text(table.tableName), row.id.sqlValue, .integer(row.generation)])
    }

    func delete(_ tombstone: SyncTombstone) throws {
        guard let table = StoreSyncCatalog.tables[tombstone.key.entity] else { return }
        try deleteRow(table, id: tombstone.key.id, tombstone: tombstone.generation)
    }

    /// Deletes the row with `id`, if any, and records its tombstone: the
    /// given generation, or the deleted row's own.
    private func deleteRow(_ table: StoreSyncTable, id: UUID, tombstone: Int64?) throws {
        let rows = try db.query(
            "DELETE FROM \"\(table.tableName)\" WHERE \"id\" = ? RETURNING \"pk\", \"sync_generation\"", [id.sqlValue])
        var generation = tombstone
        if let row = rows.first, case .integer(let pk) = row[0] {
            if case .integer(let rowGeneration) = row[1], tombstone == nil { generation = rowGeneration }
            try log(table, pk: pk, id: id, op: .delete, mask: 0)
        }
        if let generation {
            try StoreSyncSQL.writeTombstone(table: table.tableName, id: id, generation: generation, at: at, db)
        }
    }

    private func log(_ table: StoreSyncTable, pk: Int64, id: UUID, op: StoreChangeOp, mask: UInt64) throws {
        _ = try db.run(
            """
            INSERT INTO "change_log" ("entity", "pk", "id", "previous_id", "op", "columns", "origin", "at")
            VALUES (?, ?, ?, NULL, ?, ?, ?, ?)
            """,
            [.text(table.entityName), .integer(pk), id.sqlValue, .integer(Int64(op.rawValue)),
             .integer(Int64(bitPattern: mask)), .integer(Int64(StoreChangeRecord.remote)), .real(at)])
        changes.record(table.entityName, pk, op)
    }
}
