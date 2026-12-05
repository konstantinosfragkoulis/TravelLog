//
//  CloudSyncEngine.swift
//  TravelLog
//
//  The CKSyncEngine delegate for one account scope: turns change_log entries
//  into record saves and deletes, applies fetched records through
//  `SyncStore`, merges conflicts, arbitrates deletes by generation and keeps
//  the bookkeeping that lets all of it resume after a relaunch. Owned by
//  `CloudSyncController`, which starts and stops it.
//

import CloudKit
import Foundation
import os.log

/// What the engine reports to its controller. Delivered in order.
nonisolated enum CloudSyncEngineReport: Sendable {
    case fetchStarted(Date)
    case fetchFinished(started: Date, ended: Date)
    case sent(Date)
    /// Rows of these tables changed by a fetch (maintenance passes run after).
    case remoteChangesApplied(Set<String>)
    /// The iCloud account signed out. Sync stopped; rows and this account's
    /// bookkeeping stay for when it signs in again.
    case signedOut
    /// A different iCloud account is signed in. Sync stopped and keeps local
    /// rows; the controller decides whether that account may be used.
    case accountChanged
    /// The user deleted the app's iCloud data. Sync turns off; rows stay.
    case zonePurged
    /// The zone was deleted elsewhere or its encrypted data was reset: the
    /// engine rebuilds it from this device's rows and fetches it afresh.
    case zoneReset
    case quotaExceeded
    /// A row too large to upload even as an asset; it stays local.
    case oversized(recordName: String, bytes: Int)
    /// Records written by a newer app version, held read-only.
    case requiresNewerApp(recordName: String)
    /// Migrated rows a fetched version replaced (`FirstContactDivergence`):
    /// all of them so far, and those the user has not resolved.
    case divergence(total: Int, unresolved: Int)
    case failed(operation: CloudSyncOperation, message: String, at: Date)
    /// A failure CKSyncEngine retries on its own (network, throttling, a
    /// busy zone): scheduling, not a sync failure, so Settings shows nothing.
    case deferred(operation: CloudSyncOperation, message: String, at: Date)
}

nonisolated enum CloudSyncOperation: String, Sendable {
    case fetch, send
}

/// A fetched or held server version, reduced to what applying it needs.
/// Codable so a version the store failed to apply survives a relaunch.
nonisolated struct CloudSyncFetchedRecord: Codable, Sendable, Equatable {
    var recordName: String
    var systemFields: Data
    var payload: Data?
    /// The payload asset could not be read: fetch the record again.
    var needsRefetch = false
    /// Held for a table a later wipe emptied: applied only if the version
    /// fetched again is a tombstone (a deletion's generation must land; a
    /// version with values would bring a wiped row back). Optional, so held
    /// versions written before it decode.
    var onlyIfTombstone: Bool?
}

/// Engine-side bookkeeping persisted inside `SyncPersistedState.bookkeeping`.
nonisolated struct CloudSyncBookkeeping: Codable, Sendable, Equatable {
    var zoneCreated = false
    /// A full fetch has completed since the scope was created or reset (the
    /// store is no longer hydrating from scratch).
    var initialFetchDone = false
    /// Every row the server had no record of has been uploaded once.
    var uploadSweepDone = false
    /// Fetched versions the store failed to apply, retried before the next
    /// fetch is applied (the engine's change token has moved past them).
    var deferred: [CloudSyncFetchedRecord] = []
    var deferredDeletions: [String] = []
    /// Rows too large to upload; retried each start and reported.
    var oversized: [String] = []
    /// Saves the server answered with unknownItem. The next complete fetch
    /// either brings their tombstone or, if none came, they are recreated.
    var awaitingTombstone: [String] = []
    /// Rows this device held before the server had a record of them (a
    /// migrated row) that a fetched version replaced with other values, each
    /// with the replaced values: the version this device migrated is not the
    /// one in the zone, so its migration handoff cannot claim the old zone's
    /// contents arrived until the user chooses the iCloud versions. Never
    /// pruned. Optional (like every field added later), so bookkeeping
    /// written before it decodes.
    var divergences: [FirstContactDivergence]?
    /// Divergences the first build of this check recorded by name only (its
    /// values were not kept): unresolved until the user resolves them.
    var firstContactDivergences: [String]?
    /// A zone reset: the sweep also uploads every retained tombstone, so the
    /// rebuilt zone keeps this device's deletes.
    var sweepResendsTombstones: Bool?
    /// The last Delete All Data (wipe receipt id) whose data this
    /// bookkeeping has forgotten (`forgetWipedData`).
    var handledWipeID: UUID?

    /// Tables Delete All Data empties (`DataWipe.wipedModelTypes`).
    static let wipedEntities: Set<String> = Set(DataWipe.wipedModelTypes.map { tableName(of: $0) })

    private static func tableName<M: PersistentModel>(of type: M.Type) -> String { M.table.tableName }

    /// Delete All Data committed `wipe`:
    /// - The divergences of wiped tables go, with the values they kept (the
    ///   rows are gone, and the update's files they guarded go with them).
    /// - Those of tables the wipe keeps (homes, temporary homes, routine
    ///   places) stay with their values: the wipe never touched those rows.
    ///   An explicit wipe overrides an unresolved divergence, so they count
    ///   as resolved (`at`); name-only ones become resolved entries.
    /// - Held fetched versions of wiped tables that carry values go
    ///   (`keptAfterWipe`); deletions and other tables' versions stay.
    /// Recorded as handled, so the caller saves all of it in one write.
    /// False when `wipe` was handled already.
    @discardableResult
    mutating func forgetWipedData(_ wipe: UUID, at date: Date = .now) -> Bool {
        guard handledWipeID != wipe else { return false }
        var kept = (divergences ?? []).filter { !Self.wipedEntities.contains($0.entity) }
        for index in kept.indices where kept[index].acknowledgedAt == nil { kept[index].acknowledgedAt = date }
        for name in firstContactDivergences ?? [] {
            guard let key = SyncRecordNaming.parse(recordName: name), !Self.wipedEntities.contains(key.entity)
            else { continue }
            kept.append(FirstContactDivergence(
                recordName: name, entity: key.entity, rowID: key.id, generation: 0, columns: [:],
                replacedAt: .distantPast, acknowledgedAt: date))
        }
        divergences = kept.isEmpty ? nil : kept
        firstContactDivergences = nil
        deferred = deferred.compactMap(Self.keptAfterWipe)
        handledWipeID = wipe
        return true
    }

    /// Whether a row of `entity` replaced on first contact is kept as a
    /// divergence once a wipe has committed: only for tables the wipe keeps
    /// (a wiped table holds no migrated row any more).
    static func tracksDivergence(of entity: String, wipeCommitted: Bool) -> Bool {
        !wipeCommitted || !wipedEntities.contains(entity)
    }

    /// Bookkeeping after a zone reset: everything starts afresh except the
    /// divergences (the rows they replaced stay replaced, and a refetch
    /// cannot find them again) and the handled wipe. `resendingTombstones`:
    /// the sweep also uploads every retained tombstone.
    func afterZoneReset(resendingTombstones: Bool) -> CloudSyncBookkeeping {
        var fresh = CloudSyncBookkeeping()
        fresh.divergences = divergences
        fresh.firstContactDivergences = firstContactDivergences
        fresh.handledWipeID = handledWipeID
        if resendingTombstones { fresh.sweepResendsTombstones = true }
        return fresh
    }

    /// A held version as a wipe leaves it: untouched for a table the wipe
    /// keeps, and for a deletion (no values; its generation must land, or a
    /// row restored later under the id loses to the server's tombstone).
    /// One whose payload must be fetched again is kept to apply only if it
    /// is a tombstone; any other version of a wiped table goes.
    static func keptAfterWipe(_ held: CloudSyncFetchedRecord) -> CloudSyncFetchedRecord? {
        guard let key = SyncRecordNaming.parse(recordName: held.recordName), wipedEntities.contains(key.entity)
        else { return held }
        if held.needsRefetch {
            var kept = held
            kept.payload = nil
            kept.onlyIfTombstone = true
            return kept
        }
        guard let payload = held.payload, SyncPayloadCodec.isTombstone(payload) else { return nil }
        return held
    }

    /// Once a wipe is handled, none of a wiped table: no row left there is a
    /// migrated row. Tables the wipe keeps go on keeping theirs.
    mutating func addDivergences(_ added: [FirstContactDivergence]) {
        let added = added.filter { Self.tracksDivergence(of: $0.entity, wipeCommitted: handledWipeID != nil) }
        guard !added.isEmpty else { return }
        var all = divergences ?? []
        for divergence in added where !all.contains(where: {
            $0.recordName == divergence.recordName && $0.columns == divergence.columns
        }) {
            all.append(divergence)
        }
        divergences = all
    }

    /// Divergences the user has not resolved.
    var unresolvedDivergences: Int {
        (divergences?.count(where: { $0.acknowledgedAt == nil }) ?? 0) + (firstContactDivergences?.count ?? 0)
    }

    var totalDivergences: Int { (divergences?.count ?? 0) + (firstContactDivergences?.count ?? 0) }

    /// Resolves every divergence so far; name-only ones become entries
    /// without values. Returns how many were resolved.
    mutating func acknowledgeDivergences(at date: Date) -> Int {
        var all = divergences ?? []
        var resolved = 0
        for index in all.indices where all[index].acknowledgedAt == nil {
            all[index].acknowledgedAt = date
            resolved += 1
        }
        for name in firstContactDivergences ?? [] {
            guard let key = SyncRecordNaming.parse(recordName: name) else { continue }
            all.append(FirstContactDivergence(
                recordName: name, entity: key.entity, rowID: key.id, generation: 0, columns: [:],
                replacedAt: .distantPast, acknowledgedAt: date))
        }
        resolved += firstContactDivergences?.count ?? 0
        firstContactDivergences = nil
        divergences = all.isEmpty ? nil : all
        return resolved
    }
}

/// A migrated row's values a fetched version replaced on first contact,
/// kept so nothing this device migrated is lost (`CloudSyncBookkeeping`).
nonisolated struct FirstContactDivergence: Codable, Sendable, Equatable {
    var recordName: String
    var entity: String
    var rowID: UUID
    var generation: Int64
    /// The replaced row as it was.
    var columns: SyncColumns
    var replacedAt: Date
    /// When the user chose the iCloud versions ("Use iCloud Versions").
    var acknowledgedAt: Date?
}

/// Where the tombstones of the legacy store's unsent deletes stand
/// (`CloudSyncEngine.tombstoneLegacyDeletes`).
nonisolated struct LegacyDeleteTombstones: Sendable, Equatable {
    /// In the zone and acknowledged.
    var acknowledged = 0
    /// Written here, not yet acknowledged.
    var pending = 0
    /// A live row holds the id (a twin the old app kept): nothing to delete.
    var keptLive = 0
}

actor CloudSyncEngine: CKSyncEngineDelegate {

    nonisolated static let zoneID = CKRecordZone.ID(
        zoneName: SyncRecordNaming.zoneName, ownerName: CKCurrentUserDefaultName)

    /// Records offered per send batch (CloudKit takes 250 per request; the
    /// pending-changes initializer trims further by size).
    nonisolated static let batchLimit = 250
    /// Above this a payload travels as a CKAsset (records cap at 1 MB).
    nonisolated static let inlinePayloadLimit = 900 * 1024
    /// Above this a row cannot sync at all and is reported as oversized.
    nonisolated static let assetPayloadLimit = 50 * 1024 * 1024
    /// The asset field for large payloads. Assets are encrypted in iCloud
    /// like `encryptedValues`, end to end only with Advanced Data Protection.
    nonisolated static let payloadAssetKey = "payloadAsset"

    let scope: SyncScope
    private let store: any SyncStore
    private let database: CKDatabase
    private let report: @Sendable (CloudSyncEngineReport) -> Void
    private let logger = Logger(subsystem: "com.travellog.app", category: "CloudSyncEngine")

    private var engine: CKSyncEngine?
    private var schema: [String: SyncTableSchema] = [:]
    private var outbox = SyncOutbox(cursor: 0)
    private var bookkeeping = CloudSyncBookkeeping()
    private var engineState: CKSyncEngine.State.Serialization?
    /// Per record name, the newest revision and the generation of the
    /// version the last built batch carried.
    private var inFlight: [String: (seq: Int64, generation: Int64)] = [:]
    private var fetchStartedAt: Date?
    /// A zone fetch in the current fetch failed, so it is not a complete pass.
    private var zoneFetchFailed = false
    /// The current send hit a failure it reported (quota, a dropped record,
    /// a zone save): not a successful send.
    private var sendHardFailure = false
    /// Records whose save or delete failed in the current send and that may
    /// still settle in it (a merged conflict, a retried batch). The send
    /// succeeded only if none of them is still pending when it ends.
    private var sendRetrying: Set<String> = []
    /// Records the current send reported as too large or as written by a
    /// newer app: Settings lists them, so they do not hold "Last synced".
    private var sendListed: Set<String> = []
    /// The upload sweep was queued in this process.
    private var sweepQueued = false
    /// A remote batch is being computed and applied: the next waits, so a
    /// batch is never computed from rows another one is about to change.
    private var remoteWriting = false
    private var remoteWriteWaiters: [CheckedContinuation<Void, Never>] = []
    /// unknownItem saves known when the current fetch began: only a fetch
    /// that started after the server lost them can prove no tombstone exists.
    private var awaitingAtFetchStart: Set<String> = []

    /// Whether migrated rows replaced on first contact are preserved and
    /// block the handoff: while the update's handoff is open.
    private let tracksDivergence: Bool
    /// Delete All Data has committed in this store: from then on no row of a
    /// wiped table is a migrated row, so none replaced is a divergence (the
    /// tables the wipe keeps still count).
    private var wipeCommitted = false
    /// The committed wipe receipt id as last read: remote batches are
    /// computed against it (`SyncRemoteBatch.basedOnWipeID`).
    private var seenWipeID: UUID?

    init(
        store: any SyncStore,
        database: CKDatabase,
        scope: SyncScope,
        tracksDivergence: Bool = false,
        report: @escaping @Sendable (CloudSyncEngineReport) -> Void
    ) {
        self.store = store
        self.database = database
        self.scope = scope
        self.tracksDivergence = tracksDivergence
        self.report = report
    }

    // MARK: - Lifecycle

    func start() async throws {
        guard engine == nil else { return }
        schema = store.syncSchema()
        if let persisted = try store.loadSyncState(scope) {
            outbox = SyncOutbox(cursor: persisted.outboxCursor)
            bookkeeping = persisted.bookkeeping
                .flatMap { try? JSONDecoder().decode(CloudSyncBookkeeping.self, from: $0) } ?? CloudSyncBookkeeping()
            engineState = persisted.engineState
                .flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        } else {
            // A scope seen for the first time: every row lacks a record, so
            // the sweep after the first fetch uploads them; the log only
            // matters from here on.
            outbox = SyncOutbox(cursor: try store.latestChangeSeq())
            bookkeeping = CloudSyncBookkeeping()
            engineState = nil
            persist()
        }
        // Before anything reads or applies what bookkeeping kept.
        forgetWipedDataNow()
        Self.removeAssetFiles()
        makeEngine(state: engineState)
        store.setLocalChangeHandler { [weak self] _ in
            guard let self else { return }
            Task { await self.localChangesCommitted() }
        }
        drainLocalChanges()
        await retryHeld()
        if bookkeeping.initialFetchDone, !bookkeeping.uploadSweepDone { queueSweep() }
        if let engine, !bookkeeping.oversized.isEmpty {
            let names = bookkeeping.oversized.compactMap { name in
                SyncRecordNaming.parse(recordName: name).map { outbox.enqueueResend($0, dirty: []) }
            }
            bookkeeping.oversized = []
            schedule(names, in: engine)
        }
    }

    private func makeEngine(state: CKSyncEngine.State.Serialization?) {
        var configuration = CKSyncEngine.Configuration(
            database: database, stateSerialization: state, delegate: self)
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if !bookkeeping.zoneCreated {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        }
    }

    /// Stops syncing. Bookkeeping stays, so a later start resumes where this
    /// one stopped; local changes keep collecting in the change_log.
    func stop() async {
        guard let engine = retire() else { return }
        await engine.cancelOperations()
    }

    /// Detaches the engine without waiting on it: safe inside a delegate
    /// callback, which the engine itself is awaiting.
    @discardableResult
    private func retire() -> CKSyncEngine? {
        store.setLocalChangeHandler(nil)
        guard let engine else { return nil }
        self.engine = nil
        inFlight = [:]
        persist()
        return engine
    }

    private func retireFromEvent() {
        guard let engine = retire() else { return }
        Task.detached { await engine.cancelOperations() }
    }

    var isRunning: Bool { engine != nil }

    /// False while the store may still be hydrating: no complete fetch since
    /// the scope was created or reset.
    var hasCompletedInitialFetch: Bool { bookkeeping.initialFetchDone }

    /// Whether every row of the store is in this scope's zone, for the
    /// migration handoff (`MigrationHandoff.Gate`): the upload sweep is
    /// acknowledged, nothing waits to go out or to be applied, and every row
    /// has a record the server acknowledged (metadata with a change tag).
    /// Pages through every synced table only when the cheap conditions hold.
    func handoffReadiness() async throws -> MigrationHandoff.Readiness {
        await forgetWipedData()
        var readiness = MigrationHandoff.Readiness(
            running: engine != nil,
            uploadSweepDone: bookkeeping.uploadSweepDone,
            pendingChanges: outbox.pending.count + (engine?.state.pendingRecordZoneChanges.count ?? 0),
            heldFetched: heldNames.count,
            oversized: bookkeeping.oversized.count,
            divergedOnFirstContact: bookkeeping.unresolvedDivergences,
            // A record this build cannot read never took this device's values.
            blockedRecords: try store.blockedRecordMetadata(scope).count)
        guard readiness.mayBeReady else { return readiness }
        var rowCount = 0
        var missing = 0
        for entity in SyncRecordNaming.applyOrder where schema[entity] != nil {
            var after: UUID?
            while true {
                let rows = try store.rows(of: entity, after: after, limit: 500)
                guard let last = rows.last else { break }
                after = last.id
                let names = rows.map { SyncRecordNaming.recordName(entity: entity, id: $0.id) }
                let known = try store.recordMetadata(scope, recordNames: names)
                rowCount += rows.count
                // No metadata: never acknowledged; empty system fields: the
                // server lost the record.
                missing += names.filter { known[$0]?.systemFields.isEmpty ?? true }.count
            }
        }
        readiness.rowsChecked = true
        readiness.rowCount = rowCount
        readiness.rowsWithoutServerRecord = missing
        readiness.wipeCommitted = wipeCommitted
        return readiness
    }

    /// Migrated rows replaced on first contact: all, and those unresolved.
    var divergenceCounts: (total: Int, unresolved: Int) {
        (bookkeeping.totalDivergences, bookkeeping.unresolvedDivergences)
    }

    /// The user chose the iCloud versions: every divergence recorded so far
    /// counts as resolved for the handoff. The replaced values stay kept.
    /// Returns how many were resolved now.
    @discardableResult
    func acknowledgeDivergences(at date: Date = .now) -> Int {
        let resolved = bookkeeping.acknowledgeDivergences(at: date)
        if resolved > 0 { persist() }
        return resolved
    }

    private func beginRemoteWrite() async {
        while remoteWriting {
            await withCheckedContinuation { remoteWriteWaiters.append($0) }
        }
        remoteWriting = true
    }

    private func endRemoteWrite() {
        remoteWriting = false
        if !remoteWriteWaiters.isEmpty { remoteWriteWaiters.removeFirst().resume() }
    }

    // MARK: - Delete All Data

    /// Forgets what bookkeeping kept of the data a committed Delete All Data
    /// removed (`CloudSyncBookkeeping.forgetWipedData`), in every scope,
    /// once per wipe. Between remote writes, so no batch computed before it
    /// commits divergences or held versions after it.
    func forgetWipedData() async {
        guard wipeUnhandled() else { return }
        await beginRemoteWrite()
        defer { endRemoteWrite() }
        forgetWipedDataNow()
    }

    /// A cheap look outside the remote-write turn: a committed wipe this
    /// scope has not handled.
    private func wipeUnhandled() -> Bool {
        guard let wipe = try? store.committedWipeID() else { return false }
        return wipe != bookkeeping.handledWipeID
    }

    /// `forgetWipedData` for a caller in the remote-write turn (or before
    /// the engine runs). Every scope's saved bookkeeping and record metadata
    /// forget first, in one transaction with their handled wipe id; only then
    /// does this engine's copy, so a failed pass leaves the wipe unhandled
    /// here and the next look runs it again.
    private func forgetWipedDataNow() {
        let wipe: UUID?
        do { wipe = try store.committedWipeID() } catch {
            logger.error("Reading the wipe receipt failed: \(error.localizedDescription)")
            return
        }
        seenWipeID = wipe
        if wipe != nil || bookkeeping.handledWipeID != nil { wipeCommitted = true }
        guard let wipe, bookkeeping.handledWipeID != wipe else { return }
        let hadDivergences: Bool
        do { hadDivergences = try Self.forgetWipe(wipe, store: store, bookkeeping: &bookkeeping) } catch {
            logger.error("Forgetting wiped data in sync storage failed: \(error.localizedDescription)")
            return
        }
        persist()
        if hadDivergences {
            report(.divergence(total: bookkeeping.totalDivergences, unresolved: bookkeeping.unresolvedDivergences))
        }
    }

    /// Handles `wipe` for a running engine's `bookkeeping`: the store-wide
    /// pass first (a failure throws, leaving `bookkeeping` unhandled), then
    /// the engine's copy. The caller saves `bookkeeping`. Returns whether it
    /// held divergences (reported again: dropped or resolved).
    nonisolated static func forgetWipe(
        _ wipe: UUID, store: any SyncStore, bookkeeping: inout CloudSyncBookkeeping
    ) throws -> Bool {
        try forgetWipedData(in: store)
        let hadDivergences = bookkeeping.totalDivergences > 0
        bookkeeping.forgetWipedData(wipe)
        return hadDivergences
    }

    /// The store-wide pass over every scope's saved bookkeeping and record
    /// metadata, with or without a running engine. Returns how many scopes
    /// changed.
    @discardableResult
    nonisolated static func forgetWipedData(in store: any SyncStore) throws -> Int {
        try store.forgetWipedData(entities: CloudSyncBookkeeping.wipedEntities) { wipe, data in
            // Bookkeeping that does not decode is never used (a start begins
            // afresh): it is replaced, so this scope's metadata forgets too.
            var bookkeeping = data.flatMap { try? JSONDecoder().decode(CloudSyncBookkeeping.self, from: $0) }
                ?? CloudSyncBookkeeping()
            guard bookkeeping.forgetWipedData(wipe) else { return nil }
            return try JSONEncoder().encode(bookkeeping)
        }
    }

    /// Records the legacy store deleted that the old app never deleted from
    /// its zone: each gets a tombstone here (no row with its id may exist)
    /// that uploads like any delete, so a device that fills its store from
    /// the old zone does not bring the row back. Idempotent: call again
    /// until nothing is pending.
    func tombstoneLegacyDeletes(_ keys: [SyncRowKey]) async throws -> LegacyDeleteTombstones {
        guard engine != nil else { throw CloudSyncFailure(description: "notRunning") }
        // Computed and written with no fetched batch in between: one prepared
        // before the tombstone could otherwise bring the row back after it.
        await beginRemoteWrite()
        defer { endRemoteWrite() }
        guard let engine else { throw CloudSyncFailure(description: "notRunning") }
        drainLocalChanges()
        forgetWipedDataNow()
        var status = LegacyDeleteTombstones()
        let rows = try store.rows(keys)
        let tombstones = try store.tombstones(keys)
        let names = keys.map { SyncRecordNaming.recordName(entity: $0.entity, id: $0.id) }
        let metadata = try store.recordMetadata(scope, recordNames: names)
        var toWrite: [SyncRowKey] = []
        var toSend: [String] = []
        for (key, name) in zip(keys, names) {
            if rows[key] != nil {
                status.keptLive += 1
            } else if tombstones[key] == nil {
                toWrite.append(key)
            } else if outbox.entry(name) == nil, metadata[name]?.systemFields.isEmpty == false {
                status.acknowledged += 1
            } else {
                if outbox.entry(name) == nil { toSend.append(outbox.enqueueDelete(key)) }
                status.pending += 1
            }
        }
        if !toWrite.isEmpty {
            // Generation 0, a migrated row's: it wins over a row brought
            // back at that generation, on either side.
            var batch = SyncRemoteBatch()
            batch.deletes = toWrite.map { SyncTombstone(key: $0, generation: 0) }
            batch.basedOnSeq = outbox.enqueuedThrough
            batch.basedOnWipeID = .some(seenWipeID)
            batch.state = currentState()
            do {
                try await store.applyRemote(batch, scope: scope)
                toSend += toWrite.map { outbox.enqueueDelete($0) }
                status.pending += toWrite.count
            } catch SyncStoreError.staleBatch, SyncStoreError.wipeUnhandled {
                // A local change touched one of them: the next call decides again.
                status.pending += toWrite.count
            }
        }
        if !toSend.isEmpty, self.engine === engine {
            schedule(toSend, in: engine)
            persist()
        }
        return status
    }

    func fetchNow() async throws {
        try await engine?.fetchChanges()
    }

    func sendNow() async throws {
        try await engine?.sendChanges()
    }

    // MARK: - Outbox

    /// After a local commit: its changes go out, and if it was Delete All
    /// Data, what bookkeeping kept of the wiped data goes.
    private func localChangesCommitted() async {
        drainLocalChanges()
        await forgetWipedData()
    }

    /// Reads new local changes into the outbox and the engine's pending list.
    func drainLocalChanges() {
        guard let engine else { return }
        do {
            while true {
                let page = try store.localChanges(after: outbox.enqueuedThrough, limit: 1000)
                if page.cursorExpired {
                    // The log no longer covers the gap: send every row, ours
                    // winning conflicts, and every tombstone, holding the
                    // cursor until it is done. A failed scan leaves the
                    // outbox as it was, so the gap is scanned again.
                    let saved = outbox
                    do {
                        let hold = outbox.enqueuedThrough + 1
                        outbox.skip(to: try store.latestChangeSeq())
                        try enqueueAllRows(onlyWithoutRecord: false, dirtyAll: true, holdingCursorAt: hold)
                        try enqueueAllTombstones(holdingCursorAt: hold)
                    } catch {
                        outbox = saved
                        throw error
                    }
                    continue
                }
                guard !page.changes.isEmpty else { break }
                schedule(outbox.ingest(page.changes), in: engine)
            }
        } catch {
            logger.error("Reading local changes failed: \(error.localizedDescription)")
        }
    }

    private func schedule(_ recordNames: [String], in engine: CKSyncEngine) {
        var adds: [CKSyncEngine.PendingRecordZoneChange] = []
        var removes: [CKSyncEngine.PendingRecordZoneChange] = []
        for name in recordNames {
            guard outbox.entry(name) != nil else { continue }
            let id = CKRecord.ID(recordName: name, zoneID: Self.zoneID)
            // Deletes travel as version-checked tombstone saves too.
            adds.append(.saveRecord(id))
            removes.append(.deleteRecord(id))
        }
        engine.state.remove(pendingRecordZoneChanges: removes)
        engine.state.add(pendingRecordZoneChanges: adds)
    }

    private func unschedule(_ recordName: String, in engine: CKSyncEngine) {
        let id = CKRecord.ID(recordName: recordName, zoneID: Self.zoneID)
        engine.state.remove(pendingRecordZoneChanges: [.saveRecord(id), .deleteRecord(id)])
    }

    /// Queues rows for a save: every row (a pruned log) or every row the
    /// server has no record of (first upload, zone reset).
    private func enqueueAllRows(onlyWithoutRecord: Bool, dirtyAll: Bool, holdingCursorAt hold: Int64? = nil) throws {
        guard let engine else { return }
        for entity in SyncRecordNaming.applyOrder {
            guard let table = schema[entity] else { continue }
            var after: UUID?
            while true {
                let rows = try store.rows(of: entity, after: after, limit: 500)
                guard let last = rows.last else { break }
                after = last.id
                let names = rows.map { SyncRecordNaming.recordName(entity: entity, id: $0.id) }
                let known = onlyWithoutRecord ? try store.recordMetadata(scope, recordNames: names) : [:]
                var queued: [String] = []
                for (row, name) in zip(rows, names) where known[name] == nil {
                    queued.append(outbox.enqueueResend(
                        SyncRowKey(entity: entity, id: row.id),
                        dirty: dirtyAll ? Set(table.defaults.keys) : [],
                        holdingCursorAt: hold))
                }
                schedule(queued, in: engine)
            }
        }
    }

    /// Re-sends every local delete: the pruned log may have held unsent ones,
    /// or the zone was rebuilt (`hold` nil: part of the upload sweep).
    private func enqueueAllTombstones(holdingCursorAt hold: Int64?) throws {
        guard let engine else { return }
        for entity in SyncRecordNaming.applyOrder where schema[entity] != nil {
            var after: UUID?
            while true {
                let tombstones = try store.tombstones(of: entity, after: after, limit: 500)
                guard let last = tombstones.last else { break }
                after = last.key.id
                schedule(tombstones.map { outbox.enqueueDelete($0.key, holdingCursorAt: hold) }, in: engine)
            }
        }
    }

    /// Uploads every row the server has no record of. Completes when all of
    /// them are acknowledged; a relaunch before that runs it again.
    private func queueSweep() {
        do {
            try enqueueAllRows(onlyWithoutRecord: true, dirtyAll: false)
            if bookkeeping.sweepResendsTombstones == true { try enqueueAllTombstones(holdingCursorAt: nil) }
            sweepQueued = true
            checkSweepDone()
        } catch {
            logger.error("Queueing the upload sweep failed: \(error.localizedDescription)")
        }
    }

    private func checkSweepDone() {
        guard sweepQueued, !bookkeeping.uploadSweepDone,
              !outbox.pending.values.contains(where: \.isResend) else { return }
        bookkeeping.uploadSweepDone = true
        bookkeeping.sweepResendsTombstones = nil
        sweepQueued = false
        persist()
    }

    /// A complete fetch brought no tombstone for records the server said it
    /// lacks: missing is not deleted, so the rows still here upload afresh.
    private func recreateVanishedRecords() {
        let due = bookkeeping.awaitingTombstone.filter { awaitingAtFetchStart.contains($0) }
        awaitingAtFetchStart = []
        guard let engine, !due.isEmpty else { return }
        let keys = due.compactMap(SyncRecordNaming.parse(recordName:))
        // A failed read keeps the obligation for the next complete fetch.
        guard let rows = try? store.rows(keys) else { return }
        var names: [String] = []
        for key in keys where rows[key] != nil {
            names.append(outbox.enqueueResend(key, dirty: schema[key.entity].map { Set($0.defaults.keys) } ?? []))
        }
        bookkeeping.awaitingTombstone.removeAll { due.contains($0) }
        schedule(names, in: engine)
        persist()
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        switch event {
        case .stateUpdate(let update):
            // Fetched changes were applied (or held) before the engine moved
            // its token, so this never runs ahead of the data.
            engineState = update.stateSerialization
            persist()

        case .accountChange(let change):
            handleAccountChange(change.changeType, syncEngine: syncEngine)

        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where deletion.zoneID == Self.zoneID {
                await handleZoneDeletion(deletion.reason)
            }

        case .fetchedRecordZoneChanges(let changes):
            await retryHeld()
            // The fetch scope already names only this zone; a change from
            // any other zone (the old app's mirror) or the migration's own
            // handoff records never reaches the store.
            let own = Self.ownZoneChanges(
                modifications: changes.modifications.map(\.record),
                deletions: changes.deletions.map { ($0.recordID, $0.recordType) })
            await applyFetched(own.records.map(Self.fetched(from:)), deletions: own.deletions)

        case .sentDatabaseChanges(let sent):
            if sent.savedZones.contains(where: { $0.zoneID == Self.zoneID }) {
                bookkeeping.zoneCreated = true
                persist()
            }
            for failure in sent.failedZoneSaves where failure.zone.zoneID == Self.zoneID {
                sendHardFailure = true
                reportFailure(.send, failure.error)
            }

        case .sentRecordZoneChanges(let sent):
            await handleSent(sent)

        case .willFetchChanges:
            let now = Date.now
            fetchStartedAt = now
            zoneFetchFailed = false
            awaitingAtFetchStart = Set(bookkeeping.awaitingTombstone)
            report(.fetchStarted(now))

        case .didFetchChanges:
            let ended = Date.now
            // A fetch that delivered no zone changes never retried them.
            if !heldNames.isEmpty { await retryHeld() }
            // Held versions mean the store is not caught up: hydration is not
            // complete and the upload sweep must wait.
            let caughtUp = heldNames.isEmpty
            if !zoneFetchFailed {
                // Held versions are not in the store yet: the fetch is not a
                // completed import (it would stamp hydration). They are applied
                // before the next fetch's changes; a failed apply was reported.
                if caughtUp {
                    report(.fetchFinished(started: fetchStartedAt ?? ended, ended: ended))
                } else {
                    report(.deferred(
                        operation: .fetch,
                        message: "\(heldNames.count) fetched record(s) wait to be applied", at: ended))
                }
                if caughtUp, !bookkeeping.initialFetchDone {
                    bookkeeping.initialFetchDone = true
                    persist()
                }
                recreateVanishedRecords()
            }
            fetchStartedAt = nil
            // Every record the server holds has landed, so a row still
            // without one is new to the server: upload it.
            if caughtUp, bookkeeping.initialFetchDone, !bookkeeping.uploadSweepDone, !sweepQueued { queueSweep() }

        case .didFetchRecordZoneChanges(let done):
            if let error = done.error, done.zoneID == Self.zoneID {
                zoneFetchFailed = true
                if error.code == .zoneNotFound || error.code == .userDeletedZone {
                    await handleZoneDeletion(error.code == .userDeletedZone ? .purged : .deleted)
                } else {
                    reportFailure(.fetch, error)
                }
            }

        case .willSendChanges:
            sendHardFailure = false
            sendRetrying = []
            sendListed = []

        case .didSendChanges:
            let pending = Set(syncEngine.state.pendingRecordZoneChanges.map { change -> String in
                switch change {
                case .saveRecord(let id), .deleteRecord(let id): id.recordName
                @unknown default: ""
                }
            })
            if Self.sendSucceeded(
                hardFailure: sendHardFailure, retrying: sendRetrying, pending: pending, listed: sendListed) {
                report(.sent(.now))
            }

        case .willFetchRecordZoneChanges:
            break

        @unknown default:
            break
        }
    }

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        Self.fetchOptions(from: context.options)
    }

    /// Every fetch reads this engine's zone only. Without a scope the engine
    /// fetches every zone the database reports changed, the old app's
    /// mirror zone included.
    nonisolated static func fetchOptions(
        from options: CKSyncEngine.FetchChangesOptions
    ) -> CKSyncEngine.FetchChangesOptions {
        var options = options
        options.scope = .zoneIDs([zoneID])
        return options
    }

    /// The fetched changes this engine applies: records and deletions of its
    /// own zone, minus the migration's handoff records (`MigrationHandoff`),
    /// which describe the migration and are no store rows.
    nonisolated static func ownZoneChanges(
        modifications: [CKRecord], deletions: [(id: CKRecord.ID, recordType: CKRecord.RecordType)]
    ) -> (records: [CKRecord], deletions: [String]) {
        let records = modifications.filter {
            $0.recordID.zoneID == zoneID && $0.recordType != MigrationHandoff.recordType
        }
        let deleted = deletions.filter {
            $0.id.zoneID == zoneID && $0.recordType != MigrationHandoff.recordType
        }
        return (records, deleted.map(\.id.recordName))
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        // A record whose fetched version could not be applied yet must not
        // be offered: its local copy is older than the server's.
        let held = heldNames
        let candidates = syncEngine.state.pendingRecordZoneChanges
            .filter { context.options.scope.contains($0) }
            .filter { change in
                switch change {
                case .saveRecord(let id), .deleteRecord(let id): !held.contains(id.recordName)
                @unknown default: true
                }
            }
            .prefix(Self.batchLimit)
        guard !candidates.isEmpty else { return nil }

        var saveIDs: [CKRecord.ID] = []
        var deleteIDs: [CKRecord.ID] = []
        for change in candidates {
            switch change {
            case .saveRecord(let id): saveIDs.append(id)
            case .deleteRecord(let id): deleteIDs.append(id)
            @unknown default: break
            }
        }

        do {
            let built = try buildRecords(for: saveIDs)
            for id in built.dropped {
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
                outbox.drop(id.recordName)
            }
            if !built.dropped.isEmpty { checkSweepDone(); persist() }
            // Unconditional deletes are never queued by this layer (deletes
            // travel as version-checked tombstone saves); one left in the
            // engine's state is sent as a tombstone instead.
            if !deleteIDs.isEmpty {
                syncEngine.state.remove(pendingRecordZoneChanges: deleteIDs.map { .deleteRecord($0) })
                syncEngine.state.add(pendingRecordZoneChanges: deleteIDs.map { .saveRecord($0) })
            }
            let records = Dictionary(built.records.map { ($0.recordID, $0) }, uniquingKeysWith: { a, _ in a })
            let offered = candidates.filter { change in
                if case .saveRecord(let id) = change { return records[id] != nil }
                return false
            }
            guard !offered.isEmpty else { return nil }
            // This initializer stops adding records at the request limits;
            // the rest stay pending for the next batch.
            return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: Array(offered)) { id in records[id] }
        } catch {
            logger.error("Building a send batch failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Building records

    /// Records for pending saves: the live row, or a tombstone when the row
    /// is deleted here. `dropped`: saves that cannot or need not go out
    /// (unparseable name, no row and no tombstone, read-only, oversized).
    private func buildRecords(for ids: [CKRecord.ID]) throws -> (records: [CKRecord], dropped: [CKRecord.ID]) {
        var keys: [CKRecord.ID: SyncRowKey] = [:]
        var singletonEntities: Set<String> = []
        var dropped: [CKRecord.ID] = []
        for id in ids {
            guard let key = SyncRecordNaming.parse(recordName: id.recordName) else {
                dropped.append(id); continue
            }
            keys[id] = key
            if SyncRecordNaming.descriptor(for: key.entity)?.identity == .singleton {
                singletonEntities.insert(key.entity)
            }
        }
        var rows = try store.rows(Array(keys.values))
        // A singleton's local row may carry any id; send whichever exists.
        for entity in singletonEntities {
            let key = SyncRowKey(entity: entity, id: SyncRecordNaming.singletonID(entity: entity))
            if rows[key] == nil, let row = try store.rows(of: entity, after: nil, limit: 1).first {
                rows[key] = row
            }
        }
        let tombstones = try store.tombstones(keys.values.filter { rows[$0] == nil })
        let metadata = try store.recordMetadata(scope, recordNames: ids.map(\.recordName))

        var records: [CKRecord] = []
        var blockedUpdates: [SyncRecordMetadata] = []
        for id in ids {
            guard let key = keys[id] else { continue }
            let name = id.recordName
            let meta = metadata[name]
            if var meta, meta.blockedPayload != nil {
                // A newer app wrote this record: read-only here. Keep what we
                // changed so an update can merge it.
                meta.blockedLocalDirty.formUnion(outbox.entry(name)?.dirty ?? [])
                blockedUpdates.append(meta)
                report(.requiresNewerApp(recordName: name))
                sendListed.insert(name)
                dropped.append(id)
                continue
            }
            let record = meta.flatMap { $0.systemFields.isEmpty ? nil : Self.record(fromSystemFields: $0.systemFields) }
                ?? CKRecord(recordType: SyncRecordNaming.recordType(for: key.entity), recordID: id)
            let payload: Data
            let generation: Int64
            if var row = rows[key] {
                if SyncRecordNaming.descriptor(for: key.entity)?.identity == .singleton {
                    row.columns["id"] = .blob(Self.uuidData(key.id))
                }
                generation = row.generation
                payload = try SyncPayloadCodec.encode(
                    row.columns, generation: generation,
                    unknown: SyncPayloadCodec.decodeExtras(meta?.unknownPayload))
            } else if let tombstone = tombstones[key] {
                generation = tombstone
                payload = try SyncPayloadCodec.encodeTombstone(generation: tombstone)
            } else {
                dropped.append(id)
                continue
            }
            if payload.count <= Self.inlinePayloadLimit {
                record.encryptedValues[SyncRecordNaming.payloadKey] = payload
                record[Self.payloadAssetKey] = nil
            } else if payload.count <= Self.assetPayloadLimit, let url = Self.writeAssetFile(payload) {
                record.encryptedValues[SyncRecordNaming.payloadKey] = nil
                record[Self.payloadAssetKey] = CKAsset(fileURL: url)
            } else {
                logger.error("Record \(name, privacy: .public) is too large to sync (\(payload.count) bytes).")
                reportOversized(name, bytes: payload.count)
                dropped.append(id)
                continue
            }
            inFlight[name] = (outbox.entry(name)?.maxSeq ?? 0, generation)
            records.append(record)
        }
        if !blockedUpdates.isEmpty {
            try saveMetadata(upserting: blockedUpdates, deleting: [])
        }
        return (records, dropped)
    }

    nonisolated static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    nonisolated static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    nonisolated static func uuidData(_ id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    nonisolated static func fetched(from record: CKRecord) -> CloudSyncFetchedRecord {
        var payload = record.encryptedValues[SyncRecordNaming.payloadKey] as? Data
        var needsRefetch = false
        if payload == nil, let asset = record[payloadAssetKey] as? CKAsset {
            payload = asset.fileURL.flatMap { try? Data(contentsOf: $0) }
            // An asset this fetch could not read: fetch the record again
            // later rather than lose this version.
            needsRefetch = payload == nil
        }
        return CloudSyncFetchedRecord(
            recordName: record.recordID.recordName, systemFields: systemFields(of: record),
            payload: payload, needsRefetch: needsRefetch)
    }

    private nonisolated static var assetDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SyncAssets", isDirectory: true)
    }

    private nonisolated static func writeAssetFile(_ payload: Data) -> URL? {
        let directory = assetDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(UUID().uuidString)
        do {
            try payload.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return url
        } catch {
            return nil
        }
    }

    private nonisolated static func removeAssetFile(of record: CKRecord) {
        guard let url = (record[payloadAssetKey] as? CKAsset)?.fileURL,
              url.path.hasPrefix(assetDirectory.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated static func removeAssetFiles() {
        try? FileManager.default.removeItem(at: assetDirectory)
    }

    // MARK: - Applying fetched changes

    /// Outbox work a batch implies, done only once the batch has committed,
    /// so a failed or stale apply leaves the outbox as it was. Every entry is
    /// bound to the revisions the batch was computed from: a local commit
    /// that lands after it stays pending.
    nonisolated struct ApplyEffects: Sendable {
        /// Record name -> newest revision the batch saw: acknowledged (the
        /// server matches, a server version superseded it, or it is blocked).
        var acknowledge: [String: Int64] = [:]
        /// Records read-only here, for reporting.
        var blocked: [String] = []
        /// Tombstones to send again (stale work tried to resurrect a row).
        var tombstones: [SyncRowKey] = []
        /// Rows to upload again (a newer local generation, or a recreate).
        var resends: [SyncRowKey] = []
        /// Merged versions that must go out again on the new change tag.
        var reschedule: [String] = []
        /// Names whose server state (version or tombstone) has now arrived.
        var settled: Set<String> = []
        /// Rows a first fetched version replaced with other values.
        var diverged: [FirstContactDivergence] = []
    }

    /// Applies fetched versions and explicit tombstones in one store
    /// transaction. A row the fetch does not mention is never touched.
    /// `heldBefore`: the records were held when the scope had handled this
    /// wipe; a later wipe forgets the ones of wiped tables (they would bring
    /// wiped rows back), even while this call runs.
    private func applyFetched(
        _ records: [CloudSyncFetchedRecord], deletions: [String], heldBefore: UUID?? = nil
    ) async {
        var records = records
        func dropWipedHeld() {
            guard let heldBefore, bookkeeping.handledWipeID != heldBefore else { return }
            records = records.compactMap(CloudSyncBookkeeping.keptAfterWipe)
        }
        // A wipe is handled before anything more is held.
        await forgetWipedData()
        dropWipedHeld()
        let unreadable = records.filter(\.needsRefetch)
        records.removeAll(where: \.needsRefetch)
        if !unreadable.isEmpty { hold(unreadable, deletions: []) }
        guard !records.isEmpty || !deletions.isEmpty else { return }
        await beginRemoteWrite()
        defer { endRemoteWrite() }
        do {
            var attempt = 0
            while true {
                // Read local changes first: the merge must see every local
                // commit up to `basedOnSeq`, and the store rejects the batch
                // if one lands on its rows after that.
                drainLocalChanges()
                // A wipe committed since: no divergence from this batch on.
                forgetWipedDataNow()
                dropWipedHeld()
                var (batch, effects) = try Self.makeBatch(FetchedBatchInput(
                    records: records, deletions: deletions, scope: scope, outbox: outbox, schema: schema,
                    tracksDivergence: tracksDivergence, wipeCommitted: wipeCommitted), store: store)
                batch.basedOnSeq = outbox.enqueuedThrough
                // A wipe committing before this batch does makes it stale.
                batch.basedOnWipeID = .some(seenWipeID)
                // A divergence commits with the rows that replace the
                // migrated version, or a crash after the batch loses it.
                batch.state = currentState(addingDivergences: effects.diverged)
                do {
                    if !batch.isEmpty { try await store.applyRemote(batch, scope: scope) }
                    finish(effects)
                    supersedeHeld(Set(records.map(\.recordName)).union(deletions))
                    let entities = Set(batch.upserts.map(\.row.entity) + batch.deletes.map(\.key.entity))
                    if !entities.isEmpty { report(.remoteChangesApplied(entities)) }
                    return
                } catch is SyncStoreError where attempt < 5 {
                    // Stale, or a wipe committed: the next attempt handles it first.
                    attempt += 1
                } catch where attempt < 2 {
                    attempt += 1
                    try? await Task.sleep(for: .milliseconds(250 * attempt))
                }
            }
        } catch {
            // The engine's token moves past these versions: hold them, and
            // apply them before the next fetch's changes.
            hold(records, deletions: deletions)
            reportFailure(.fetch, error)
        }
    }

    private func finish(_ effects: ApplyEffects) {
        guard let engine else { return }
        var names: [String] = []
        for (name, seq) in effects.acknowledge {
            outbox.acknowledge(name, sentSeq: seq)
            if outbox.entry(name) == nil { unschedule(name, in: engine) } else { names.append(name) }
        }
        for name in effects.blocked { report(.requiresNewerApp(recordName: name)) }
        sendListed.formUnion(effects.blocked)
        names += effects.reschedule
        names += effects.tombstones.map { outbox.enqueueDelete($0) }
        names += effects.resends.map { key in
            outbox.enqueueResend(key, dirty: schema[key.entity].map { Set($0.defaults.keys) } ?? [])
        }
        schedule(names, in: engine)
        if !effects.settled.isEmpty {
            bookkeeping.awaitingTombstone.removeAll { effects.settled.contains($0) }
        }
        // None of a wiped table once a wipe is handled (computed before it,
        // they are gone with it).
        let diverged = effects.diverged.filter {
            CloudSyncBookkeeping.tracksDivergence(of: $0.entity, wipeCommitted: bookkeeping.handledWipeID != nil)
        }
        if !diverged.isEmpty {
            bookkeeping.addDivergences(diverged)
            report(.divergence(total: bookkeeping.totalDivergences, unresolved: bookkeeping.unresolvedDivergences))
        }
        checkSweepDone()
        persist()
    }

    private nonisolated struct Incoming {
        var key: SyncRowKey
        var recordName: String
        var decoded: SyncPayloadCodec.Decoded
        var systemFields: Data
    }

    /// What `makeBatch` computes a batch from; everything else it reads
    /// from the store.
    nonisolated struct FetchedBatchInput: Sendable {
        var records: [CloudSyncFetchedRecord]
        var deletions: [String]
        var scope: SyncScope
        /// The outbox as of the batch; never changed by it.
        var outbox: SyncOutbox
        var schema: [String: SyncTableSchema]
        /// Rows replaced on first contact are kept as divergences: the
        /// update's handoff is open.
        var tracksDivergence: Bool
        /// A wipe has committed: rows of wiped tables are no longer migrated
        /// rows (`CloudSyncBookkeeping.tracksDivergence(of:wipeCommitted:)`).
        var wipeCommitted = false
        /// When a divergence is recorded as replaced; nil: the moment it is.
        var now: Date? = nil
    }

    private nonisolated static let batchLogger = Logger(subsystem: "com.travellog.app", category: "CloudSyncEngine")

    /// Pure with respect to the outbox: reads rows, tombstones and metadata
    /// and returns the batch plus the outbox work for after it commits.
    nonisolated static func makeBatch(
        _ input: FetchedBatchInput, store: any SyncStore
    ) throws -> (SyncRemoteBatch, ApplyEffects) {
        let records = input.records, deletions = input.deletions, scope = input.scope
        let outbox = input.outbox, schema = input.schema
        let logger = batchLogger
        var batch = SyncRemoteBatch()
        var effects = ApplyEffects()
        let existingMetadata = try store.recordMetadata(scope, recordNames: records.map(\.recordName) + deletions)
        func seen(_ name: String) -> Int64 { outbox.entry(name)?.maxSeq ?? 0 }

        var incoming: [Incoming] = []
        for record in records {
            guard let key = SyncRecordNaming.parse(recordName: record.recordName),
                  let table = schema[key.entity], let payload = record.payload
            else {
                logger.info("Skipped record \(record.recordName, privacy: .public) this build does not sync.")
                continue
            }
            do {
                incoming.append(Incoming(
                    key: key, recordName: record.recordName,
                    decoded: try SyncPayloadCodec.decode(payload, schema: table),
                    systemFields: record.systemFields))
            } catch SyncPayloadCodec.CodecError.requiresNewerApp {
                // Read-only until an update can read it; never overwritten.
                // Unsent local edits are kept with it, to merge after the update.
                let previous = existingMetadata[record.recordName]
                batch.metadataUpserts.append(SyncRecordMetadata(
                    recordName: record.recordName, entity: key.entity, rowID: key.id,
                    systemFields: record.systemFields,
                    unknownPayload: previous?.unknownPayload,
                    serverGeneration: previous?.serverGeneration ?? 0,
                    blockedPayload: payload,
                    blockedLocalDirty: (previous?.blockedLocalDirty ?? [])
                        .union(outbox.entry(record.recordName)?.dirty ?? [])))
                effects.blocked.append(record.recordName)
                effects.acknowledge[record.recordName] = seen(record.recordName)
            } catch {
                logger.error("Undecodable payload for \(record.recordName, privacy: .public).")
            }
        }

        let keys = incoming.map(\.key)
        var localRows = try store.rows(keys)
        let tombstones = try store.tombstones(keys)
        // A natural-key row this device holds under another id (a migrated
        // row) that a first-contact version replaces by key.
        var keyHolders: [String: [SyncValue: SyncRow]] = [:]
        for (entity, items) in Dictionary(grouping: incoming, by: \.key.entity) {
            guard let column = SyncRecordNaming.naturalKeyColumn(for: entity) else { continue }
            let values = items.compactMap { item -> SyncValue? in
                guard existingMetadata[item.recordName] == nil, localRows[item.key] == nil else { return nil }
                return item.decoded.columns(over: nil, schema: schema[entity]!)[column]
            }
            guard !values.isEmpty else { continue }
            for row in try store.rows(of: entity, naturalKeys: values) {
                if let value = row.columns[column] { keyHolders[entity, default: [:]][value] = row }
            }
        }

        for item in incoming {
            let name = item.recordName
            effects.settled.insert(name)
            var targets: [SyncRow] = []
            if SyncRecordNaming.descriptor(for: item.key.entity)?.identity == .singleton {
                targets = try store.rows(of: item.key.entity, after: nil, limit: 16)
                if localRows[item.key] == nil { localRows[item.key] = targets.first }
            } else if let row = localRows[item.key] {
                targets = [row]
            }
            let local = localRows[item.key]
            let generation = item.decoded.generation
            batch.metadataUpserts.append(SyncRecordMetadata(
                recordName: name, entity: item.key.entity, rowID: item.key.id,
                systemFields: item.systemFields,
                unknownPayload: item.decoded.isTombstone
                    ? existingMetadata[name]?.unknownPayload
                    : try SyncPayloadCodec.encodeExtras(item.decoded.unknown),
                serverGeneration: generation))

            let pending = outbox.entry(name)
            let outcome = SyncDeletionRule.arbitrate(
                serverGeneration: generation, serverIsTombstone: item.decoded.isTombstone,
                localGeneration: local?.generation,
                localHasPendingEdits: pending?.op == .upsert,
                localTombstoneGeneration: tombstones[item.key])
            switch outcome {
            case .keepLocal:
                // Our newer generation goes out on the server's change tag.
                if pending == nil { effects.resends.append(item.key) } else { effects.reschedule.append(name) }
                continue
            case .resendTombstone:
                effects.tombstones.append(item.key)
                continue
            case .applyServer where item.decoded.isTombstone:
                if targets.isEmpty {
                    batch.deletes.append(SyncTombstone(key: item.key, generation: generation))
                }
                for target in targets {
                    batch.deletes.append(SyncTombstone(
                        key: SyncRowKey(entity: item.key.entity, id: target.id), generation: generation))
                }
                effects.acknowledge[name] = seen(name)
                continue
            case .applyServer, .merge:
                break
            }

            var row = item.decoded.columns(over: local?.columns, schema: schema[item.key.entity]!)
            row["id"] = .blob(Self.uuidData(item.key.id))
            if let expected = SyncRecordNaming.expectedID(entity: item.key.entity, columns: row),
               expected != item.key.id {
                logger.error("Record \(name, privacy: .public) names a key its id does not match; skipped.")
                continue
            }
            if outcome == .merge, let pending, let local {
                let merged = SyncMerge.merge(
                    entity: item.key.entity, local: local.columns, server: row, localDirty: pending.dirty)
                if merged == row {
                    effects.acknowledge[name] = seen(name)
                } else {
                    effects.reschedule.append(name)
                }
                row = merged
                row["id"] = .blob(Self.uuidData(item.key.id))
            } else {
                // The server version supersedes this device's older work,
                // including edits of a generation that was since deleted.
                effects.acknowledge[name] = seen(name)
            }
            let holder = SyncRecordNaming.naturalKeyColumn(for: item.key.entity)
                .flatMap { row[$0] }.flatMap { keyHolders[item.key.entity]?[$0] }
            if input.tracksDivergence,
               CloudSyncBookkeeping.tracksDivergence(of: item.key.entity, wipeCommitted: input.wipeCommitted),
               existingMetadata[name] == nil, let previous = local ?? holder,
               Self.firstContactDiverges(
                entity: item.key.entity, local: previous.columns, final: row,
                localDirty: outcome == .merge ? (pending?.dirty ?? []) : []) {
                effects.diverged.append(FirstContactDivergence(
                    recordName: name, entity: item.key.entity, rowID: previous.id,
                    generation: previous.generation, columns: previous.columns, replacedAt: input.now ?? .now))
            }
            batch.upserts.append(.init(
                row: SyncRow(entity: item.key.entity, id: item.key.id, columns: row, generation: generation),
                replacingRowIDs: targets.map(\.id).filter { $0 != item.key.id }))
        }

        // Unconditional CloudKit deletes (another tool, an older build or a
        // cleanup): explicit, so honoured unless this device holds a newer
        // generation than the server version it last saw.
        if !deletions.isEmpty {
            let keys = deletions.compactMap(SyncRecordNaming.parse(recordName:))
            let rows = try store.rows(keys)
            for name in deletions {
                guard let key = SyncRecordNaming.parse(recordName: name) else { continue }
                effects.settled.insert(name)
                let lastServer = existingMetadata[name]?.serverGeneration
                var targets: [SyncRow] = []
                if SyncRecordNaming.descriptor(for: key.entity)?.identity == .singleton {
                    targets = try store.rows(of: key.entity, after: nil, limit: 16)
                } else if let row = rows[key] {
                    targets = [row]
                }
                batch.metadataDeletes.append(name)
                if let local = targets.first, !SyncDeletionRule.remoteDeleteApplies(
                    localGeneration: local.generation, lastServerGeneration: lastServer) {
                    effects.resends.append(key)
                    continue
                }
                let generation = lastServer ?? targets.map(\.generation).max() ?? 0
                if targets.isEmpty {
                    batch.deletes.append(SyncTombstone(key: key, generation: generation))
                }
                for target in targets {
                    batch.deletes.append(SyncTombstone(
                        key: SyncRowKey(entity: key.entity, id: target.id), generation: generation))
                }
                effects.acknowledge[name] = seen(name)
            }
        }

        let order = Dictionary(uniqueKeysWithValues: SyncRecordNaming.applyOrder.enumerated().map { ($1, $0) })
        batch.upserts.sort { (order[$0.row.entity] ?? .max) < (order[$1.row.entity] ?? .max) }
        batch.deletes.sort { (order[$0.key.entity] ?? .max) > (order[$1.key.entity] ?? .max) }
        return (batch, effects)
    }

    /// A row meeting the server's version for the first time (no metadata
    /// yet) whose values that version replaces, outside the columns changed
    /// here since. Natural-key rows count too (a version without local
    /// edits replaces them unmerged); the singleton is per-device state.
    nonisolated static func firstContactDiverges(
        entity: String, local: SyncColumns, final: SyncColumns, localDirty: Set<String>
    ) -> Bool {
        guard let descriptor = SyncRecordNaming.descriptor(for: entity), descriptor.identity == .rowID
        else { return false }
        let columns = Set(local.keys).union(final.keys).subtracting(localDirty).subtracting(["id"])
        return columns.contains { local[$0] != final[$0] }
    }

    /// Names whose fetched version is held (not yet applied).
    private var heldNames: Set<String> {
        Set(bookkeeping.deferred.map(\.recordName)).union(bookkeeping.deferredDeletions)
    }

    /// A version applied now supersedes any older held version of the same
    /// record, so a later retry can never resurrect or roll it back.
    private func supersedeHeld(_ names: Set<String>) {
        guard !bookkeeping.deferred.isEmpty || !bookkeeping.deferredDeletions.isEmpty else { return }
        bookkeeping.deferred.removeAll { names.contains($0.recordName) }
        bookkeeping.deferredDeletions.removeAll { names.contains($0) }
        persist()
    }

    private func hold(_ records: [CloudSyncFetchedRecord], deletions: [String]) {
        let names = Set(records.map(\.recordName)).union(deletions)
        bookkeeping.deferred.removeAll { names.contains($0.recordName) }
        bookkeeping.deferred.append(contentsOf: records)
        bookkeeping.deferredDeletions = bookkeeping.deferredDeletions.filter { !names.contains($0) } + deletions
        persist()
    }

    /// Applies held versions: ones the store failed to apply, ones whose
    /// asset must be fetched again, and read-only ones this build may now be
    /// able to read (with the local edits kept while they were read-only).
    private func retryHeld() async {
        await forgetWipedData()
        let handledWipe = bookkeeping.handledWipeID
        // Only these are settled below: a version held while the refetches
        // ran (or one a wipe rewrote) stays for the next retry.
        let retried = bookkeeping.deferred
        var records: [CloudSyncFetchedRecord] = []
        for held in bookkeeping.deferred {
            guard held.needsRefetch else { records.append(held); continue }
            let id = CKRecord.ID(recordName: held.recordName, zoneID: Self.zoneID)
            do {
                let fetched = Self.fetched(from: try await database.record(for: id))
                if held.onlyIfTombstone == true {
                    // A wipe emptied its table: only a deletion still applies.
                    guard let payload = fetched.payload, SyncPayloadCodec.isTombstone(payload) else {
                        if fetched.needsRefetch { records.append(held) }
                        continue
                    }
                }
                records.append(fetched)
            } catch let error as CKError where error.code == .unknownItem {
                // Gone since: a later fetch reports what replaced it.
                continue
            } catch {
                records.append(held)
            }
        }
        let deletions = bookkeeping.deferredDeletions
        if let blocked = try? store.blockedRecordMetadata(scope) {
            for meta in blocked {
                guard let payload = meta.blockedPayload, let table = schema[meta.entity],
                      (try? SyncPayloadCodec.decode(payload, schema: table)) != nil else { continue }
                if !meta.blockedLocalDirty.isEmpty {
                    outbox.enqueueResend(SyncRowKey(entity: meta.entity, id: meta.rowID), dirty: meta.blockedLocalDirty)
                }
                records.append(CloudSyncFetchedRecord(
                    recordName: meta.recordName, systemFields: meta.systemFields, payload: payload))
            }
        }
        guard !records.isEmpty || !deletions.isEmpty else {
            // Every one gone from the server, or a live version a wipe refused.
            if bookkeeping.deferred.contains(where: retried.contains) {
                bookkeeping.deferred.removeAll(where: retried.contains)
                persist()
            }
            return
        }
        bookkeeping.deferred.removeAll(where: retried.contains)
        bookkeeping.deferredDeletions = []
        await applyFetched(records, deletions: deletions, heldBefore: handledWipe)
        persist()
    }

    // MARK: - Sent changes

    private func handleSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) async {
        guard let engine else { return }
        var metadataUpserts: [SyncRecordMetadata] = []
        var metadataDeletes: [String] = []
        let existing = (try? store.recordMetadata(
            scope, recordNames: sent.savedRecords.map(\.recordID.recordName))) ?? [:]

        for record in sent.savedRecords {
            Self.removeAssetFile(of: record)
            let name = record.recordID.recordName
            guard let key = SyncRecordNaming.parse(recordName: name) else { continue }
            let carried = inFlight.removeValue(forKey: name)
            metadataUpserts.append(SyncRecordMetadata(
                recordName: name, entity: key.entity, rowID: key.id,
                systemFields: Self.systemFields(of: record),
                unknownPayload: existing[name]?.unknownPayload,
                serverGeneration: carried?.generation ?? existing[name]?.serverGeneration ?? 0))
            outbox.acknowledge(name, sentSeq: carried?.seq ?? 0)
        }
        for id in sent.deletedRecordIDs {
            metadataDeletes.append(id.recordName)
            outbox.acknowledge(id.recordName, sentSeq: inFlight.removeValue(forKey: id.recordName)?.seq ?? 0)
        }
        // Changes that arrived while these were in flight: the engine has
        // consumed its pending entry, so queue them again.
        let settled = sent.savedRecords.map(\.recordID.recordName) + sent.deletedRecordIDs.map(\.recordName)
        schedule(settled.filter { outbox.entry($0) != nil }, in: engine)

        var conflicts: [CKRecord] = []
        var needsZone = false
        var needsFetch = false
        for record in sent.savedRecords { sendRetrying.remove(record.recordID.recordName) }
        for id in sent.deletedRecordIDs { sendRetrying.remove(id.recordName) }
        sendRetrying.formUnion(sent.failedRecordSaves.map(\.record.recordID.recordName))
        sendRetrying.formUnion(sent.failedRecordDeletes.keys.map(\.recordName))
        for failure in sent.failedRecordSaves {
            let asset = failure.record[Self.payloadAssetKey] as? CKAsset
            let assetBytes = asset?.fileURL
                .flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
            Self.removeAssetFile(of: failure.record)
            let id = failure.record.recordID
            let name = id.recordName
            if Self.isOversizedRejection(failure.error.code, carriesAsset: asset != nil) {
                // Too large even as an asset: it stays local, is listed in
                // Settings and retried each start, like one too large to build.
                outbox.drop(name)
                reportOversized(name, bytes: assetBytes)
                inFlight[name] = nil
                continue
            }
            switch failure.error.code {
            case .serverRecordChanged:
                if let server = failure.error.serverRecord {
                    conflicts.append(server)
                } else {
                    engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
                }
            case .zoneNotFound:
                needsZone = true
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            case .userDeletedZone:
                await handleZoneDeletion(.purged)
                return
            case .unknownItem:
                // The version we last saw is gone from the server (an
                // unconditional delete). Forget its change tag but keep the
                // generation we saw, which arbitrates the tombstone if one comes.
                let key = SyncRecordNaming.parse(recordName: name)
                let previous = (try? store.recordMetadata(scope, recordNames: [name]))?[name]
                if var previous {
                    previous.systemFields = Data()
                    metadataUpserts.append(previous)
                }
                let local = key.flatMap { try? store.rows([$0])[$0] }
                let lastServer = previous?.serverGeneration
                if let local, !SyncDeletionRule.remoteDeleteApplies(
                    localGeneration: local.generation, lastServerGeneration: lastServer) {
                    // A recreate: upload it as a new record.
                    engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
                } else {
                    // Missing is not deleted: wait for the fetch to deliver a
                    // tombstone; without one the row is recreated after it.
                    outbox.drop(name)
                    if !bookkeeping.awaitingTombstone.contains(name) { bookkeeping.awaitingTombstone.append(name) }
                    needsFetch = true
                }
            case .quotaExceeded:
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
                sendHardFailure = true
                report(.quotaExceeded)
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                 .requestRateLimited, .notAuthenticated, .operationCancelled, .accountTemporarilyUnavailable:
                // The engine retries these itself.
                break
            case .batchRequestFailed:
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            case .limitExceeded:
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            default:
                // Permanent for this record: drop it so the cursor can move,
                // and say so in Settings. The row stays local.
                outbox.drop(name)
                sendHardFailure = true
                reportFailure(.send, failure.error)
            }
            inFlight[name] = nil
        }
        for (id, error) in sent.failedRecordDeletes {
            switch error.code {
            case .unknownItem:
                // Already gone: the tombstone holds.
                metadataDeletes.append(id.recordName)
                outbox.acknowledge(id.recordName, sentSeq: inFlight[id.recordName]?.seq ?? 0)
            case .zoneNotFound:
                metadataDeletes.append(id.recordName)
                outbox.drop(id.recordName)
            case .quotaExceeded:
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(id)])
                sendHardFailure = true
                report(.quotaExceeded)
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                 .requestRateLimited, .notAuthenticated, .operationCancelled, .accountTemporarilyUnavailable:
                break
            case .batchRequestFailed:
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(id)])
            default:
                outbox.drop(id.recordName)
                sendHardFailure = true
                reportFailure(.send, error)
            }
            inFlight[id.recordName] = nil
        }
        if needsZone {
            bookkeeping.zoneCreated = false
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        }

        do {
            try saveMetadata(upserting: metadataUpserts, deleting: metadataDeletes)
        } catch {
            logger.error("Saving record metadata failed: \(error.localizedDescription)")
        }
        if !conflicts.isEmpty { await resolveConflicts(conflicts) }
        checkSweepDone()
        persist()
        if needsFetch { Task.detached { try? await engine.fetchChanges() } }
    }

    /// serverRecordChanged: merge the server's version with ours, store the
    /// result locally (as a remote change: it must not re-enter the log) and
    /// send it again on the server's change tag.
    private func resolveConflicts(_ servers: [CKRecord]) async {
        let names = Set(servers.map(\.recordID.recordName))
        let known = (try? store.recordMetadata(scope, recordNames: Array(names))) ?? [:]
        for name in names {
            if outbox.entry(name)?.op == .delete { continue }
            guard let key = outbox.entry(name)?.key ?? SyncRecordNaming.parse(recordName: name) else { continue }
            // A record the server never had from us carries every column as
            // ours, also when the outbox entry did not survive a relaunch
            // (the engine's own pending list re-sent it).
            if known[name].map({ $0.systemFields.isEmpty }) ?? true, let table = schema[key.entity] {
                outbox.enqueueResend(key, dirty: Set(table.defaults.keys))
            }
        }
        await applyFetched(servers.map(Self.fetched(from:)), deletions: [])
    }

    // MARK: - Account and zone

    private func handleAccountChange(
        _ change: CKSyncEngine.Event.AccountChange.ChangeType, syncEngine: CKSyncEngine
    ) {
        switch change {
        case .signIn(let user):
            // The engine signs in as it starts; another user than this
            // scope's must never receive this scope's rows.
            guard user.recordName != scope.userRecordName else {
                // The engine drops its pending list on account transitions:
                // register the zone and every outbox operation again.
                if !bookkeeping.zoneCreated {
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                }
                schedule(Array(outbox.pending.keys), in: syncEngine)
                return
            }
            retireFromEvent()
            report(.accountChanged)
        case .signOut:
            retireFromEvent()
            report(.signedOut)
        case .switchAccounts:
            retireFromEvent()
            report(.accountChanged)
        @unknown default:
            break
        }
    }

    private func handleZoneDeletion(_ reason: CKDatabase.DatabaseChange.Deletion.Reason) async {
        switch reason {
        case .purged:
            // The user removed the app's data from iCloud in Settings: do not
            // upload it again behind their back. Sync turns off; rows stay.
            resetBookkeeping()
            retireFromEvent()
            report(.zonePurged)
        case .deleted, .encryptedDataReset:
            // Another device reset the zone, or the user reset their
            // encryption keys and the zone's data is unreadable: rebuild the
            // zone from this device's rows.
            // The rebuilt zone needs this device's deletes too, or a device
            // that never saw one uploads the row again (flag committed with the reset).
            resetBookkeeping(resendingTombstones: true)
            report(.zoneReset)
            if let old = engine {
                engine = nil
                Task.detached { await old.cancelOperations() }
            }
            makeEngine(state: nil)
            if let engine { schedule(Array(outbox.pending.keys), in: engine) }
            queueSweep()
            persist()
        @unknown default:
            break
        }
    }

    /// Forgets the scope's record metadata and engine state; keeps the
    /// outbox cursor and pending local changes, which still need sending.
    /// First-contact divergences stay (in the same transaction): the rows
    /// they replaced stay replaced, and a refetch cannot find them again.
    private func resetBookkeeping(resendingTombstones: Bool = false) {
        // The reset's save must carry a committed wipe as handled.
        forgetWipedDataNow()
        bookkeeping = bookkeeping.afterZoneReset(resendingTombstones: resendingTombstones)
        inFlight = [:]
        engineState = nil
        sweepQueued = false
        do {
            try store.resetSyncBookkeeping(scope, keeping: currentState())
        } catch SyncStoreError.wipeUnhandled {
            // A wipe committed since the look above: handle it, then reset in full.
            forgetWipedDataNow()
            do { try store.resetSyncBookkeeping(scope, keeping: currentState()) } catch {
                logger.error("Resetting sync bookkeeping failed: \(error.localizedDescription)")
                persist()
            }
        } catch {
            logger.error("Resetting sync bookkeeping failed: \(error.localizedDescription)")
            persist()
        }
    }

    // MARK: - Persistence and reporting

    /// Saves metadata built from metadata read earlier. A wipe that committed
    /// since may have made sync forget values it carries (extra columns, a
    /// payload held for a newer app): the wipe is handled first and those
    /// fields are carried as the store keeps them now.
    private func saveMetadata(upserting: [SyncRecordMetadata], deleting: [String]) throws {
        do {
            try store.saveRecordMetadata(scope, upserting: upserting, deleting: deleting, basedOnWipeID: seenWipeID)
        } catch SyncStoreError.wipeUnhandled {
            forgetWipedDataNow()
            // Not handled (the store-wide pass failed): nothing is saved; it runs again at the next look.
            guard let seenWipeID, bookkeeping.handledWipeID == seenWipeID else { throw SyncStoreError.wipeUnhandled }
            let current = try store.recordMetadata(scope, recordNames: upserting.map(\.recordName))
            let carried = upserting.map { metadata in
                var metadata = metadata
                let now = current[metadata.recordName]
                metadata.unknownPayload = now?.unknownPayload
                metadata.blockedPayload = now?.blockedPayload
                if now?.blockedPayload == nil { metadata.blockedLocalDirty = [] }
                return metadata
            }
            try store.saveRecordMetadata(scope, upserting: carried, deleting: deleting, basedOnWipeID: seenWipeID)
        }
    }

    private func currentState(addingDivergences diverged: [FirstContactDivergence] = []) -> SyncPersistedState {
        Self.persistedState(
            engineState: engineState.flatMap { try? JSONEncoder().encode($0) },
            outbox: outbox, bookkeeping: bookkeeping, addingDivergences: diverged)
    }

    /// The state to save. A batch's divergences are added here, so they
    /// commit in the batch's transaction with the rows that replace them.
    nonisolated static func persistedState(
        engineState: Data?, outbox: SyncOutbox, bookkeeping: CloudSyncBookkeeping,
        addingDivergences diverged: [FirstContactDivergence] = []
    ) -> SyncPersistedState {
        var bookkeeping = bookkeeping
        bookkeeping.addDivergences(diverged)
        return SyncPersistedState(
            engineState: engineState,
            outboxCursor: outbox.ackedThrough,
            bookkeeping: try? JSONEncoder().encode(bookkeeping),
            handledWipeID: bookkeeping.handledWipeID)
    }

    private func persist() {
        do {
            try store.saveSyncState(scope, currentState())
        } catch SyncStoreError.wipeUnhandled {
            // A wipe committed: forget first; that saves the state again.
            forgetWipedDataNow()
        } catch {
            logger.error("Saving sync state failed: \(error.localizedDescription)")
        }
    }

    /// Whether a send counts as a sync ("Last synced"). Not with a failure
    /// only the error text reports (quota, a dropped record, a zone save):
    /// "Last synced" would clear that text while the data stays unsent. Not
    /// while a failed record is still pending, unless Settings already lists
    /// it as too large or as needing an update: those wait on the user or an
    /// app update, and would otherwise hold every later send.
    nonisolated static func sendSucceeded(
        hardFailure: Bool, retrying: Set<String>, pending: Set<String>, listed: Set<String>
    ) -> Bool {
        !hardFailure && retrying.intersection(pending).isSubset(of: listed)
    }

    /// A save the server refused because the record itself is too large: a
    /// record already carrying its payload as an asset cannot shrink further.
    /// Without the asset it may be the batch: it is retried.
    nonisolated static func isOversizedRejection(_ code: CKError.Code, carriesAsset: Bool) -> Bool {
        code == .limitExceeded && carriesAsset
    }

    /// Errors CKSyncEngine retries by itself.
    nonisolated static let retriedCodes: Set<CKError.Code> = [
        .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
        .requestRateLimited, .notAuthenticated, .operationCancelled, .accountTemporarilyUnavailable,
    ]

    /// A row too large to sync: listed in Settings, retried each start.
    private func reportOversized(_ name: String, bytes: Int) {
        report(.oversized(recordName: name, bytes: bytes))
        if !bookkeeping.oversized.contains(name) { bookkeeping.oversized.append(name) }
        sendListed.insert(name)
    }

    private func reportFailure(_ operation: CloudSyncOperation, _ error: Error) {
        let message = String(describing: error)
        if let error = error as? CKError, Self.retriedCodes.contains(error.code) {
            report(.deferred(operation: operation, message: message, at: .now))
        } else {
            report(.failed(operation: operation, message: message, at: .now))
        }
    }
}
