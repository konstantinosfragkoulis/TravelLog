//
//  StoreChangeLog.swift
//  TravelLog
//
//  Reading the change_log every save writes. A reader keeps the token of the
//  last record it handled and asks for what came after; `StoreChangeLog.collapse`
//  folds a stretch of records to one net change per row (the shape a sync
//  outbox or a "what changed since" window needs).
//

import Foundation

/// A position in one database's change log. Tokens from another database
/// (a restored or replaced file) are refused, never misread.
nonisolated struct StoreChangeToken: Codable, Hashable, Comparable, Sendable {
    /// The database's identity (`store_meta.store_id`).
    let store: UUID
    /// The last change_log seq covered; 0 before any change.
    let seq: Int64

    static func < (lhs: StoreChangeToken, rhs: StoreChangeToken) -> Bool {
        lhs.seq != rhs.seq ? lhs.seq < rhs.seq : lhs.store.uuidString < rhs.store.uuidString
    }
}

/// One change_log row.
nonisolated struct StoreChangeRecord: Sendable, Hashable {
    /// `origin` of a change made on this device.
    static let local = 0
    /// `origin` of a change applied from sync.
    static let remote = 1
    /// `origin` of a row written by the legacy-store migration into its
    /// staging store. Never uploaded as a local change (the upload sweep
    /// sends those rows once the store is active) and never read as remote.
    static let migrated = 2

    let token: StoreChangeToken
    /// The row, in the same form as `persistentModelID`.
    let identifier: PersistentIdentifier
    /// The row's UUID after the change (before it, for a delete).
    let id: UUID
    /// Set when this update changed the row's UUID.
    let previousID: UUID?
    let op: StoreChangeOp
    /// Changed columns of an update (bit i = table column i); all bits for an insert.
    let columns: UInt64
    let origin: Int
    let at: Date
}

nonisolated enum StoreChangeTokenError: Error, CustomStringConvertible {
    case foreignStore
    case aheadOfNewest
    case pruned

    var description: String {
        switch self {
        case .foreignStore: "the change token belongs to another database"
        case .aheadOfNewest: "the change token is ahead of the newest change"
        case .pruned: "the changes after this token were pruned"
        }
    }
}

/// One logical record's net change over a stretch of the log, keyed by
/// entity and UUID (what sync names records by).
nonisolated struct StoreLoggedChange: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// Write the whole row: it was created (or deleted and created again)
        /// inside the stretch.
        case upsert
        /// Only these columns changed (bit i = table column i).
        case update(columns: UInt64)
        /// The row is gone.
        case delete
    }

    let entity: String
    let id: UUID
    /// The row last seen with this UUID.
    let identifier: PersistentIdentifier
    let kind: Kind
    /// The last record this change covers.
    let token: StoreChangeToken
}

nonisolated enum StoreChangeLog {
    /// Collapses records (in log order) to one change per (entity, UUID):
    /// - updates only: one update with the union of their columns;
    /// - an insert, or a delete followed by an insert (another row taking
    ///   the UUID, or the same row), then anything but a final delete: one upsert;
    /// - ending in a delete: a delete, or nothing when the UUID first appeared
    ///   inside the stretch.
    /// A UUID change counts as a delete of the old UUID and an insert of the new.
    static func collapse(_ records: [StoreChangeRecord]) -> [StoreLoggedChange] {
        struct State {
            var firstOp: StoreChangeOp
            var lastOp: StoreChangeOp
            var recreated = false
            var columns: UInt64
            var token: StoreChangeToken
            let order: Int
        }
        struct Key: Hashable {
            let entity: String
            let id: UUID
        }
        var states: [Key: State] = [:]
        var identifiers: [Key: PersistentIdentifier] = [:]
        var order = 0
        func apply(_ key: Key, _ op: StoreChangeOp, _ columns: UInt64, _ record: StoreChangeRecord) {
            identifiers[key] = record.identifier
            if var state = states[key] {
                if op == .insert && state.lastOp == .delete { state.recreated = true }
                if op == .update { state.columns |= columns }
                state.lastOp = op
                state.token = record.token
                states[key] = state
            } else {
                states[key] = State(
                    firstOp: op, lastOp: op, columns: op == .update ? columns : 0, token: record.token, order: order)
                order += 1
            }
        }
        // One save's records share a timestamp. Its UUID changes happen at
        // once (a swap gives up both UUIDs before taking either), so every
        // UUID it gives up is deleted at its first UUID change, and each
        // change then only inserts its new UUID.
        var index = 0
        while index < records.count {
            var end = index + 1
            while end < records.count, records[end].at == records[index].at { end += 1 }
            var retired = false
            for record in records[index..<end] {
                let entity = record.identifier.entityName
                if record.op == .update, record.previousID != nil {
                    if !retired {
                        retired = true
                        for other in records[index..<end] where other.op == .update {
                            if let previous = other.previousID {
                                apply(Key(entity: other.identifier.entityName, id: previous), .delete, 0, other)
                            }
                        }
                    }
                    apply(Key(entity: entity, id: record.id), .insert, .max, record)
                } else {
                    apply(Key(entity: entity, id: record.id), record.op, record.columns, record)
                }
            }
            index = end
        }
        var result: [(order: Int, change: StoreLoggedChange)] = []
        for (key, state) in states {
            let kind: StoreLoggedChange.Kind?
            switch state.lastOp {
            case .delete:
                kind = state.firstOp == .insert ? nil : .delete
            case .insert, .update:
                kind = state.firstOp == .insert || state.recreated ? .upsert : .update(columns: state.columns)
            }
            if let kind, let identifier = identifiers[key] {
                result.append((state.order, StoreLoggedChange(
                    entity: key.entity, id: key.id, identifier: identifier, kind: kind, token: state.token)))
            }
        }
        return result.sorted { $0.order < $1.order }.map(\.change)
    }
}

// MARK: - Reading the log

nonisolated extension StoreDatabase {
    func storeID(_ db: SQLiteConnection) throws -> UUID {
        let rows = try db.query("SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = 'store_id'")
        guard let value = rows.first?.first, let id = UUID(sqlValue: value) else {
            throw StoreError(message: "store_meta has no store_id")
        }
        return id
    }

    /// The newest seq ever written (pruned or not); 0 before any change.
    func newestSeq(_ db: SQLiteConnection) throws -> Int64 {
        Int64(try db.scalarInt("SELECT COALESCE((SELECT \"seq\" FROM \"sqlite_sequence\" WHERE \"name\" = 'change_log'), 0)"))
    }

    func prunedThrough(_ db: SQLiteConnection) throws -> Int64 {
        Int64(try db.scalarInt("SELECT COALESCE((SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = 'pruned_through'), 0)"))
    }
}

extension ModelContext {
    /// The token of the newest change (seq 0 on an empty log).
    nonisolated func newestChangeToken() throws -> StoreChangeToken {
        let database = container.database
        return try database.read { db in
            StoreChangeToken(store: try database.storeID(db), seq: try database.newestSeq(db))
        }
    }

    /// Records after `token`, oldest first, at most `limit`. Throws
    /// `StoreChangeTokenError` for a token of another database, one ahead of
    /// the newest change, or one older than the oldest retained record.
    nonisolated func changes(after token: StoreChangeToken, limit: Int? = nil) throws -> [StoreChangeRecord] {
        let database = container.database
        return try database.read { db in
            let store = try database.storeID(db)
            guard token.store == store else { throw StoreChangeTokenError.foreignStore }
            guard token.seq <= (try database.newestSeq(db)) else { throw StoreChangeTokenError.aheadOfNewest }
            guard token.seq >= (try database.prunedThrough(db)) else { throw StoreChangeTokenError.pruned }
            var sql = """
                SELECT "seq", "entity", "pk", "id", "previous_id", "op", "columns", "origin", "at" FROM "change_log"
                WHERE "seq" > ? AND "op" IN (1, 2, 3) ORDER BY "seq"
                """
            var binds: [SQLValue] = [.integer(token.seq)]
            if let limit {
                sql += " LIMIT ?"
                binds.append(.integer(Int64(max(limit, 0))))
            }
            return try db.query(sql, binds).compactMap { row in
                guard case .integer(let seq) = row[0], case .text(let entity) = row[1],
                      case .integer(let pk) = row[2], let id = UUID(sqlValue: row[3]), case .integer(let rawOp) = row[5],
                      let op = StoreChangeOp(rawValue: Int(rawOp)), case .integer(let columns) = row[6],
                      case .integer(let origin) = row[7], case .real(let at) = row[8] else { return nil }
                return StoreChangeRecord(
                    token: StoreChangeToken(store: store, seq: seq),
                    identifier: PersistentIdentifier(entityName: entity, rowID: pk), id: id,
                    previousID: UUID(sqlValue: row[4]), op: op,
                    columns: UInt64(bitPattern: columns), origin: Int(origin),
                    at: Date(timeIntervalSinceReferenceDate: at))
            }
        }
    }
}

nonisolated extension ModelContainer {
    /// The database's identity, `store_meta.store_id` (random per file; a
    /// change token carries it).
    func storeID() throws -> UUID {
        try database.read { try database.storeID($0) }
    }

    /// Drops log records up to and including `token` once every reader has
    /// handled them; older tokens then throw `.pruned`. Never past the
    /// active sync scope's outbox cursor (changes not yet uploaded).
    func pruneChanges(through token: StoreChangeToken) throws {
        try database.write { db in
            try db.transaction {
                guard token.store == (try database.storeID(db)) else { throw StoreChangeTokenError.foreignStore }
                guard token.seq <= (try database.newestSeq(db)) else { throw StoreChangeTokenError.aheadOfNewest }
                var through = token.seq
                if case .integer(let cursor)? = try db.query(
                    "SELECT MIN(\"outbox_cursor\") FROM \"sync_state\" WHERE \"active\" = 1").first?.first {
                    through = min(through, cursor)
                }
                _ = try db.run("DELETE FROM \"change_log\" WHERE \"seq\" <= ?", [.integer(through)])
                _ = try db.run(
                    "UPDATE \"store_meta\" SET \"value\" = MAX(\"value\", ?) WHERE \"key\" = 'pruned_through'",
                    [.integer(through)])
            }
        }
    }
}
