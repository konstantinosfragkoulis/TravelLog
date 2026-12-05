//
//  SyncOutbox.swift
//  TravelLog
//
//  The change_log read as an outbox: entries coalesced per record, the
//  columns changed since the last acknowledged upload, and the cursor below
//  which every local change has been acknowledged by the server. Pure value
//  type. Crash safety comes from the log itself: the persisted cursor only
//  passes a seq once the server holds a version that includes it, so a
//  relaunch re-reads everything not yet acknowledged.
//

import Foundation

nonisolated struct SyncOutbox: Sendable, Equatable {

    struct Pending: Sendable, Equatable {
        var key: SyncRowKey
        var op: SyncOperation
        /// change_log seq -> the columns that change touched. An upload
        /// acknowledges the revisions it carried; later ones stay dirty.
        var revisions: [Int64: Set<String>]
        /// Columns a re-send not backed by the log treats as ours (a zone
        /// reset, the first upload, a pruned log).
        var resendDirty: Set<String> = []
        /// A re-send queued without a log entry: does not hold the cursor.
        var isResend = false

        /// Columns changed locally since the last acknowledged upload.
        var dirty: Set<String> {
            revisions.values.reduce(into: resendDirty) { $0.formUnion($1) }
        }
        var minSeq: Int64 { revisions.keys.min() ?? .max }
        var maxSeq: Int64 { revisions.keys.max() ?? 0 }
    }

    private(set) var pending: [String: Pending] = [:]
    /// Every change with seq <= this has been read into `pending`.
    private(set) var enqueuedThrough: Int64

    init(cursor: Int64) {
        enqueuedThrough = cursor
    }

    /// Every change with seq <= this has been acknowledged (or superseded by
    /// an acknowledged later one): the cursor to persist.
    var ackedThrough: Int64 {
        let floor = pending.values.map(\.minSeq).min() ?? .max
        return floor == .max ? enqueuedThrough : min(enqueuedThrough, floor - 1)
    }

    /// Coalesces changes (ascending seq) into per-record pending operations.
    /// A delete then an insert of the same row within one flush (a
    /// regenerated recap, a cell a sweep removed and a later ping re-added)
    /// becomes one upsert, so the server never sees the tombstone. Returns
    /// every touched record name in first-touch order.
    @discardableResult
    mutating func ingest(_ changes: [SyncLocalChange]) -> [String] {
        var touched: [String] = []
        for change in changes where change.seq > enqueuedThrough {
            enqueuedThrough = change.seq
            guard SyncRecordNaming.descriptor(for: change.entity) != nil else { continue }
            let name = SyncRecordNaming.recordName(entity: change.entity, id: change.id)
            let key = SyncRowKey(entity: change.entity, id: change.id)
            // Every touched record, not only new ones: a delete that turned
            // into an upsert must replace the engine's queued delete.
            if !touched.contains(name) { touched.append(name) }
            var entry = pending[name] ?? Pending(key: key, op: change.op, revisions: [:])
            entry.key = key
            entry.isResend = false
            switch change.op {
            case .delete:
                // Earlier revisions are superseded: the cursor may pass them,
                // and a relaunch re-reads this delete.
                entry.op = .delete
                entry.revisions = [change.seq: []]
                entry.resendDirty = []
            case .upsert:
                if entry.op == .delete { entry.revisions = [:] }
                entry.op = .upsert
                entry.revisions[change.seq] = change.changedColumns
            }
            pending[name] = entry
        }
        return touched
    }

    /// The log was pruned past the cursor: skip to `seq`, holding the cursor
    /// at its old value until the full re-send it triggers is acknowledged.
    mutating func skip(to seq: Int64) {
        enqueuedThrough = max(enqueuedThrough, seq)
    }

    /// A re-send not backed by a new log entry. `holdingCursorAt` keeps the
    /// persisted cursor at or below that seq until this upload is
    /// acknowledged (a pruned log); nil queues a sweep upload that the
    /// engine's own pending list carries across relaunches.
    @discardableResult
    mutating func enqueueResend(_ key: SyncRowKey, dirty: Set<String>, holdingCursorAt hold: Int64? = nil) -> String {
        let name = SyncRecordNaming.recordName(entity: key.entity, id: key.id)
        var entry = pending[name] ?? Pending(key: key, op: .upsert, revisions: [:], isResend: true)
        guard entry.op == .upsert else { return name }
        entry.resendDirty.formUnion(dirty)
        if let hold { entry.revisions[hold, default: []].formUnion(dirty) }
        pending[name] = entry
        return name
    }

    /// Queue a tombstone again (a stale edit tried to resurrect a deleted
    /// row, or a pruned log may have held unsent deletes).
    @discardableResult
    mutating func enqueueDelete(_ key: SyncRowKey, holdingCursorAt hold: Int64? = nil) -> String {
        let name = SyncRecordNaming.recordName(entity: key.entity, id: key.id)
        if pending[name]?.op != .delete {
            pending[name] = Pending(key: key, op: .delete, revisions: [:], isResend: hold == nil)
        }
        if let hold { pending[name]?.revisions[hold, default: []] = [] }
        return name
    }

    /// The server accepted the version built when the record's newest
    /// revision was `sentSeq`. Revisions up to it are acknowledged; later
    /// ones stay dirty and keep the record pending.
    mutating func acknowledge(_ recordName: String, sentSeq: Int64) {
        guard var entry = pending[recordName] else { return }
        entry.revisions = entry.revisions.filter { $0.key > sentSeq }
        entry.resendDirty = []
        entry.isResend = false
        pending[recordName] = entry.revisions.isEmpty ? nil : entry
    }

    /// Forget a record's pending operation (a server tombstone won, the row
    /// is gone, the server already matches, or the failure is permanent).
    mutating func drop(_ recordName: String) {
        pending[recordName] = nil
    }

    func entry(_ recordName: String) -> Pending? { pending[recordName] }
}

/// Delete-versus-edit arbitration by generation. A delete wins unless the
/// edit belongs to a newer generation (an explicit recreate of the id).
nonisolated enum SyncDeletionRule {

    /// A fetched record for an id this device holds a tombstone for applies
    /// only as a recreate: a generation above the tombstone's. Otherwise it is
    /// stale work from a device that had not seen the delete.
    static func incomingUpsertApplies(incomingGeneration: Int64, tombstoneGeneration: Int64?) -> Bool {
        guard let tombstoneGeneration else { return true }
        return incomingGeneration > tombstoneGeneration
    }

    /// A server tombstone (or a vanished record) deletes the local row unless
    /// the row is a newer generation than the last server version this
    /// device saw: a recreate the server has not had yet.
    static func remoteDeleteApplies(localGeneration: Int64?, lastServerGeneration: Int64?) -> Bool {
        guard let localGeneration else { return true }
        return localGeneration <= (lastServerGeneration ?? 0)
    }
}

/// What happens when a server version meets this device's copy, decided
/// by generation before any column merge. Pure.
nonisolated enum SyncVersionOutcome: Equatable, Sendable {
    /// Take the server version: write it, or delete the row for a tombstone
    /// (recording the tombstone even when no row is here). Local edits of an
    /// older generation are superseded.
    case applyServer
    /// Same generation, local edits unsent: merge per entity rules.
    case merge
    /// This device holds a newer generation (a recreate the server has not
    /// seen): keep it and upload it.
    case keepLocal
    /// The server version is stale work on a generation this device
    /// deleted: send the tombstone again.
    case resendTombstone
}

nonisolated extension SyncDeletionRule {
    static func arbitrate(
        serverGeneration: Int64, serverIsTombstone: Bool,
        localGeneration: Int64?, localHasPendingEdits: Bool, localTombstoneGeneration: Int64?
    ) -> SyncVersionOutcome {
        if let localGeneration {
            if localGeneration > serverGeneration { return .keepLocal }
            if serverIsTombstone || localGeneration < serverGeneration { return .applyServer }
            return localHasPendingEdits ? .merge : .applyServer
        }
        if serverIsTombstone { return .applyServer }
        if let t = localTombstoneGeneration, serverGeneration <= t { return .resendTombstone }
        return .applyServer
    }
}

/// Which account a start may sync with. Pure.
nonisolated enum CloudSyncAccountPolicy {
    enum Decision: Equatable, Sendable {
        case start
        /// The store last synced with another account: its rows (hydrated
        /// from that account) must not be uploaded here without the user's
        /// confirmation.
        case needsConfirmation
    }

    static func decide(currentUser: String, lastSyncedUser: String?) -> Decision {
        lastSyncedUser == nil || lastSyncedUser == currentUser ? .start : .needsConfirmation
    }
}
