//
//  SyncStore.swift
//  TravelLog
//
//  The seam between the iCloud sync layer and the SQLite store. The store
//  implements `SyncStore`; the sync layer never sees models, contexts or SQL.
//  Everything crossing it is a Sendable value keyed by table name and row id.
//

import Foundation

/// One column value, as the store keeps it. Dates travel as `.real`
/// (timeIntervalSinceReferenceDate), UUIDs as 16-byte `.blob`, Bools as
/// `.integer`, so a payload round-trips bit-exactly.
nonisolated enum SyncValue: Sendable, Hashable, Codable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    // Single-key containers keep the encoding self-describing and compact.
    private enum Key: String, CodingKey { case n, i, r, t, b }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        if let v = try c.decodeIfPresent(Int64.self, forKey: .i) { self = .integer(v) }
        else if let v = try c.decodeIfPresent(Int64.self, forKey: .r) {
            self = .real(Double(bitPattern: UInt64(bitPattern: v)))
        }
        else if let v = try c.decodeIfPresent(String.self, forKey: .t) { self = .text(v) }
        else if let v = try c.decodeIfPresent(Data.self, forKey: .b) { self = .blob(v) }
        else { self = .null }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .null: try c.encode(true, forKey: .n)
        case .integer(let v): try c.encode(v, forKey: .i)
        // The bit pattern, so every Double (NaN payloads, -0) round-trips exactly.
        case .real(let v): try c.encode(Int64(bitPattern: v.bitPattern), forKey: .r)
        case .text(let v): try c.encode(v, forKey: .t)
        case .blob(let v): try c.encode(v, forKey: .b)
        }
    }

    /// Bit-exact equality: two NaNs with one pattern are equal, 0.0 and -0.0
    /// are not. Merges compare stored values, not numbers.
    static func == (a: SyncValue, b: SyncValue) -> Bool {
        switch (a, b) {
        case (.null, .null): true
        case let (.integer(x), .integer(y)): x == y
        case let (.real(x), .real(y)): x.bitPattern == y.bitPattern
        case let (.text(x), .text(y)): x == y
        case let (.blob(x), .blob(y)): x == y
        default: false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .integer(let v): hasher.combine(1); hasher.combine(v)
        case .real(let v): hasher.combine(2); hasher.combine(v.bitPattern)
        case .text(let v): hasher.combine(3); hasher.combine(v)
        case .blob(let v): hasher.combine(4); hasher.combine(v)
        }
    }
}

/// A row's full column values by column name (the store's snake_case names).
typealias SyncColumns = [String: SyncValue]

nonisolated struct SyncRowKey: Sendable, Hashable, Codable {
    var entity: String
    var id: UUID
}

nonisolated struct SyncRow: Sendable, Equatable {
    var entity: String
    var id: UUID
    /// Every column, `id` included.
    var columns: SyncColumns
    /// The row's delete/recreate generation: 0 for a first insert; inserting
    /// an id that has a tombstone gives the tombstone's generation + 1. It
    /// travels with the record and decides delete-versus-edit races.
    var generation: Int64 = 0
}

nonisolated enum SyncOperation: Int, Sendable, Codable {
    case upsert = 0
    case delete = 1
}

/// One origin=local `change_log` entry. Several entries for one row are
/// coalesced by `SyncOutbox`; values are read at send time, not logged.
nonisolated struct SyncLocalChange: Sendable, Equatable {
    var seq: Int64
    var entity: String
    var id: UUID
    var op: SyncOperation
    /// Column names this save changed (the log's changed-column mask, named).
    /// Empty for deletes; every column for inserts.
    var changedColumns: Set<String>
}

nonisolated struct SyncLocalChangePage: Sendable {
    var changes: [SyncLocalChange]
    /// The log no longer holds every entry after the requested sequence
    /// (pruned past it). The sync layer then re-sends every row.
    var cursorExpired: Bool
}

/// Sync bookkeeping is namespaced by iCloud account and zone, so switching
/// accounts never reuses (or uploads through) another account's state.
nonisolated struct SyncScope: Sendable, Hashable, Codable {
    var userRecordName: String
    var zoneName: String
    var key: String { "\(userRecordName)/\(zoneName)" }
}

/// The sync layer's side-table row for one CloudKit record in one scope.
nonisolated struct SyncRecordMetadata: Sendable, Equatable {
    var recordName: String
    var entity: String
    var rowID: UUID
    /// The record's system fields (`encodeSystemFields`): its change tag.
    /// Empty when the server no longer has the record (the generation stays
    /// known; the next save creates it afresh).
    var systemFields: Data
    /// Payload keys this build does not know (`SyncPayloadCodec.encodeExtras`),
    /// re-encoded on every save so an older build never erases a newer
    /// build's columns. Nil when there are none.
    var unknownPayload: Data?
    /// The generation of the server version this device last saw.
    var serverGeneration: Int64 = 0
    /// The raw payload when it needs a newer app: the record is read-only
    /// here (never applied, never overwritten) until an update can read it.
    var blockedPayload: Data?
    /// Columns changed locally while the record was read-only; merged as
    /// ours once an update can read the payload.
    var blockedLocalDirty: Set<String> = []
}

/// A delete with the generation it ends. The store deletes the row (if any)
/// and keeps (entity, id, deletedAt, generation) in its tombstones table,
/// which survives change_log pruning; an existing tombstone keeps the
/// larger generation. A local delete writes the same tombstone, with the
/// deleted row's generation.
nonisolated struct SyncTombstone: Sendable, Equatable {
    var key: SyncRowKey
    var generation: Int64
}

/// Remote changes applied in ONE store transaction with change_log
/// origin=remote, so they are never sent back. Metadata and the sync state
/// commit in the same transaction as the rows they describe.
nonisolated struct SyncRemoteBatch: Sendable {
    nonisolated struct Upsert: Sendable {
        /// Natural-key tables (`SyncRecordNaming.naturalKeyColumn`) upsert by
        /// key: a local row holding the key under another id is replaced.
        /// Writing a row with a generation above its tombstone's clears the
        /// tombstone.
        var row: SyncRow
        /// Other local rows of this table to delete in the same transaction:
        /// the local copies a singleton record replaces.
        var replacingRowIDs: [UUID] = []
    }
    var upserts: [Upsert] = []
    /// Explicit server tombstones only. A row missing from a fetch is never here.
    var deletes: [SyncTombstone] = []
    var metadataUpserts: [SyncRecordMetadata] = []
    var metadataDeletes: [String] = []
    /// The sync state as of this batch, saved in the same transaction.
    var state: SyncPersistedState?
    /// The batch was computed from rows as of this change_log seq. If an
    /// origin=local entry after it touches a row in the batch, the store
    /// commits nothing and throws `SyncStoreError.staleBatch`; the sync layer
    /// reads the new local changes and computes the batch again.
    var basedOnSeq: Int64 = 0
    /// When set, the batch was computed with this committed wipe receipt id
    /// (nil: none): if another wipe has committed since, the store commits
    /// nothing and throws `SyncStoreError.staleBatch`, as a wipe deletes rows
    /// the batch may write back without logging a change to them.
    var basedOnWipeID: UUID?? = nil

    var isEmpty: Bool {
        upserts.isEmpty && deletes.isEmpty && metadataUpserts.isEmpty && metadataDeletes.isEmpty
    }
}

/// What the sync layer persists between launches, per scope, in the store's
/// own database so it survives exactly as long as the rows do.
nonisolated struct SyncPersistedState: Sendable, Equatable {
    /// `CKSyncEngine.State.Serialization`, JSON-encoded.
    var engineState: Data?
    /// Every origin=local change with seq <= this has been uploaded and
    /// acknowledged (or superseded by a later one that was).
    var outboxCursor: Int64
    /// Opaque sync-layer bookkeeping (`CloudSyncBookkeeping`, JSON).
    var bookkeeping: Data?
    /// The wipe receipt id the bookkeeping has handled, as of a save (not
    /// stored apart from it; nil when loaded). Once a wipe has committed,
    /// the store refuses a save that has not handled it.
    var handledWipeID: UUID? = nil
}

/// Implemented by the SQLite store. All calls are synchronous except
/// `applyRemote` and may come from any thread; the sync layer calls it from
/// one actor at a time.
nonisolated protocol SyncStore: AnyObject, Sendable {
    /// The store's synced tables and their columns with default values. A
    /// payload key missing for a known column keeps the local value, or
    /// takes this default for a new row.
    func syncSchema() -> [String: SyncTableSchema]

    /// origin=local entries with seq > `seq`, ascending, at most `limit`.
    /// The store must not prune entries after the running scope's
    /// `outboxCursor` (unacknowledged work); deletes also survive in the
    /// tombstones table for a pruned log.
    func localChanges(after seq: Int64, limit: Int) throws -> SyncLocalChangePage

    /// The newest change_log seq (0 when empty).
    func latestChangeSeq() throws -> Int64

    /// Current values of the given rows; absent rows are omitted.
    func rows(_ keys: [SyncRowKey]) throws -> [SyncRowKey: SyncRow]

    /// Every row of `entity`, ordered by id, after `id` (exclusive), at most `limit`.
    func rows(of entity: String, after id: UUID?, limit: Int) throws -> [SyncRow]

    /// The rows of a natural-key table holding any of these key values
    /// (`SyncRecordNaming.naturalKeyColumn`); none for other tables.
    func rows(of entity: String, naturalKeys: [SyncValue]) throws -> [SyncRow]

    /// The generation of each key's tombstone; keys without one are omitted.
    func tombstones(_ keys: [SyncRowKey]) throws -> [SyncRowKey: Int64]

    /// Every tombstone of `entity`, ordered by id, after `id`, at most
    /// `limit`: re-sent when the change_log was pruned past unsent deletes.
    func tombstones(of entity: String, after id: UUID?, limit: Int) throws -> [SyncTombstone]

    /// Applies a remote batch in one transaction marked origin=remote. Runs
    /// in one PipelineGate unit (the sync layer never holds a gate). Rows may
    /// arrive before the rows they reference (a stay before its trip): the
    /// store keeps such references (no SQL foreign keys), it never drops or
    /// nulls them.
    func applyRemote(_ batch: SyncRemoteBatch, scope: SyncScope) async throws

    func recordMetadata(_ scope: SyncScope, recordNames: [String]) throws -> [String: SyncRecordMetadata]
    /// Records held read-only because they need a newer app.
    func blockedRecordMetadata(_ scope: SyncScope) throws -> [SyncRecordMetadata]
    func saveRecordMetadata(_ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String]) throws
    /// `saveRecordMetadata` for metadata read before a wipe may have
    /// committed: throws `SyncStoreError.wipeUnhandled` (saving nothing) when
    /// the committed receipt id is not `basedOnWipeID` (nil: none).
    func saveRecordMetadata(
        _ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String], basedOnWipeID: UUID?
    ) throws

    func loadSyncState(_ scope: SyncScope) throws -> SyncPersistedState?
    /// Throws `SyncStoreError.wipeUnhandled` (saving nothing) when a wipe
    /// receipt is committed and `state.handledWipeID` is not its id; so do
    /// `applyRemote` with a state and `resetSyncBookkeeping`.
    func saveSyncState(_ scope: SyncScope, _ state: SyncPersistedState) throws

    /// Zone reset: delete the scope's metadata and persisted state, and save
    /// `state` in its place in the same transaction. Never touches user
    /// rows, tombstones or the change_log.
    func resetSyncBookkeeping(_ scope: SyncScope, keeping state: SyncPersistedState) throws

    /// The id of the last Delete All Data committed in this store (its wipe
    /// receipt); nil when none committed or the receipt does not decode.
    func committedWipeID() throws -> UUID?

    /// After a committed wipe, in one transaction that reads the receipt:
    /// `transform` rewrites each scope's bookkeeping (nil leaves the scope as
    /// it is: already handled). For each scope it rewrites, record metadata of
    /// `entities` whose row no longer exists forgets the values it kept:
    /// newer builds' extra columns, and payloads held for a newer app unless
    /// they are tombstones. Engine state, outbox cursor and the active scope
    /// never change. Nothing happens without a receipt. Returns the scopes
    /// rewritten.
    @discardableResult
    func forgetWipedData(
        entities: Set<String>, rewritingBookkeeping transform: (_ wipeID: UUID, _ bookkeeping: Data?) throws -> Data?
    ) throws -> Int

    /// Called by the store after every commit that wrote origin=local
    /// change_log entries, with the newest seq. Nil unregisters.
    func setLocalChangeHandler(_ handler: (@Sendable (Int64) -> Void)?)
}

nonisolated enum SyncStoreError: Error, Equatable {
    /// A local commit touched a batch's rows after the batch was computed.
    case staleBatch
    /// A committed wipe the saved state has not handled: saving it could
    /// bring back what the wipe made sync forget.
    case wipeUnhandled
}

nonisolated struct SyncTableSchema: Sendable, Equatable {
    /// Column name -> the value a new row without that payload key gets.
    var defaults: SyncColumns
}
