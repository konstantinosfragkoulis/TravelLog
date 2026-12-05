//
//  ReplicaSyncEngine.swift
//  TravelLogTestSupport
//
//  `CloudSyncEngine`'s instance logic with the fake server standing in for
//  CKSyncEngine. Tests cannot drive the production actor: its work runs
//  inside `handleEvent(_:syncEngine:)`, whose `CKSyncEngine.Event` values
//  have no public initializers, and the engine it checks against is private.
//  What the engine exposes as functions is called, not copied: the fetched
//  batch (`CloudSyncEngine.makeBatch`), the state it saves and the
//  divergence commit (`persistedState`), Delete All Data's handling
//  (`forgetWipe`, `CloudSyncBookkeeping.keptAfterWipe`), and the static
//  rules (`ownZoneChanges`, `fetched(from:)`, `sendSucceeded`). Below the
//  engine everything is real: the store (`StoreSyncAdapter`, one SQLite
//  transaction per remote batch, its stale and wipe checks), `SyncOutbox`,
//  `SyncDeletionRule`, `SyncMerge`, `SyncPayloadCodec`, `SyncRecordNaming`,
//  `CloudSyncBookkeeping`. The rest (the event order, held versions, the
//  send, the wipe checks around them) is ported line for line;
//  `ReplicaDriftTests` (MigrationMultiDeviceTests.swift) fails when a
//  production function it ports changes, so it is re-read.
//
//  The CKSyncEngine parts it stands in for: the pending-change list and the
//  change token (persisted as the engine state), fetch pages (one per
//  fetch), version-checked saves, and the events' order: willFetch, fetched
//  changes, state update (token after apply), didFetch; willSend, sent
//  changes, didSend. A change tag lives in the system fields as
//  `fake-tag:<tag>`; empty system fields mean the server lost the record,
//  as in production. The store's local-change handler is not registered:
//  a test calls `localChangesCommitted()` where it would run, so every
//  effect is awaited.
//

import CloudKit
import Foundation
@testable import TravelLog

/// Where a replica engine can be made to "crash" (the process dies): the
/// actor is dropped, and a new one over the same store is the relaunch.
nonisolated enum ReplicaFaultPoint: String, Sendable, CaseIterable {
    /// A remote batch (fetched changes or a conflict's merge) committed in
    /// the store; `finish` (outbox acknowledgements, rescheduling,
    /// bookkeeping) never ran.
    case afterRemoteCommit
    /// A fetched batch committed; the outbox effects and the token did not persist.
    case fetchAfterApply
    /// The server saved a batch; this device never learned it.
    case sendAfterServerSave
    /// A conflict's merge committed; the metadata of the rest did not persist.
    case sendAfterConflictMerge
}

nonisolated struct ReplicaCrash: Error, Equatable {
    var point: ReplicaFaultPoint
}

actor ReplicaSyncEngine {

    nonisolated static let zoneID = CloudSyncEngine.zoneID
    nonisolated static let batchLimit = CloudSyncEngine.batchLimit

    let scope: SyncScope
    let device: String
    private let store: any SyncStore
    private let services: FakeCloudServices
    private let tracksDivergence: Bool
    private var crashes: [ReplicaFaultPoint: Int] = [:]
    /// A crash inside `applyFetched` (which handles its own errors), thrown
    /// by the caller once it returns.
    private var pendingCrash: ReplicaCrash?

    /// The CKSyncEngine state this replica persists.
    private struct EngineState: Codable {
        var token: Data?
        var pending: [String]
    }

    private var running = false
    private var schema: [String: SyncTableSchema] = [:]
    private var outbox = SyncOutbox(cursor: 0)
    private var bookkeeping = CloudSyncBookkeeping()
    private var token: Data?
    /// CKSyncEngine's pending record-zone changes (saves; deletes travel as tombstone saves).
    private var pendingSaves: Set<String> = []
    private var inFlight: [String: (seq: Int64, generation: Int64)] = [:]
    private var zoneFetchFailed = false
    private var sendHardFailure = false
    private var sendRetrying: Set<String> = []
    private var sendListed: Set<String> = []
    private var sweepQueued = false
    private var remoteWriting = false
    private var remoteWriteWaiters: [CheckedContinuation<Void, Never>] = []
    private var awaitingAtFetchStart: Set<String> = []
    private var reports: [CloudSyncEngineReport] = []
    /// Delete All Data has committed in this store (`CloudSyncEngine.wipeCommitted`).
    private var wipeCommitted = false
    /// The committed wipe receipt id as last read (`CloudSyncEngine.seenWipeID`).
    private var seenWipeID: UUID?
    /// Saves the store refused (`SyncStoreError`), by call site, in order.
    private(set) var refusals: [String] = []
    /// Runs once, right before the `applyRemote` of the first fetched batch
    /// that holds `recordName` (a test commits a wipe there, between the
    /// batch's computation and its commit).
    private var beforeRemoteCommit: (recordName: String, hook: @Sendable () async -> Void)?
    /// Runs once, after a held version's refetch (`database.record(for:)`)
    /// got its answer and before the engine resumes.
    private var duringRefetch: (@Sendable () async -> Void)?
    /// Foreign changes the server delivers on the next fetch (another zone's
    /// records, handoff records): what the scope and filter must keep out.
    private var foreign: [CKRecord] = []
    private var foreignDeletions: [(id: CKRecord.ID, recordType: CKRecord.RecordType)] = []

    init(store: any SyncStore, services: FakeCloudServices, scope: SyncScope, tracksDivergence: Bool) {
        self.store = store
        self.services = services
        self.scope = scope
        self.device = services.device
        self.tracksDivergence = tracksDivergence
    }

    // MARK: - Test hooks

    func crash(at point: ReplicaFaultPoint, times: Int = 1) { crashes[point, default: 0] += times }

    private func hit(_ point: ReplicaFaultPoint) throws {
        if let crash = pendingCrash { pendingCrash = nil; throw crash }
        guard let left = crashes[point], left > 0 else { return }
        crashes[point] = left - 1
        running = false
        throw ReplicaCrash(point: point)
    }

    /// Records a crash at `point` for `hit` to throw; true if armed.
    private func crashesHere(_ point: ReplicaFaultPoint) -> Bool {
        guard let left = crashes[point], left > 0 else { return false }
        crashes[point] = left - 1
        running = false
        pendingCrash = ReplicaCrash(point: point)
        return true
    }

    func deliverForeign(_ records: [CKRecord], deletions: [(id: CKRecord.ID, recordType: CKRecord.RecordType)] = []) {
        foreign += records
        foreignDeletions += deletions
    }

    func setBeforeRemoteCommit(holding recordName: String, _ hook: @escaping @Sendable () async -> Void) {
        beforeRemoteCommit = (recordName, hook)
    }

    func setDuringRefetch(_ hook: @escaping @Sendable () async -> Void) { duringRefetch = hook }

    func takeReports() -> [CloudSyncEngineReport] {
        defer { reports = [] }
        return reports
    }

    var bookkeepingSnapshot: CloudSyncBookkeeping { bookkeeping }
    var pendingCount: Int { pendingSaves.count + outbox.pending.count }
    var isRunning: Bool { running }
    var hasCompletedInitialFetch: Bool { bookkeeping.initialFetchDone }

    private func report(_ report: CloudSyncEngineReport) { reports.append(report) }

    // MARK: - Lifecycle (CloudSyncEngine.start)

    func start() async throws {
        guard !running else { return }
        schema = store.syncSchema()
        if let persisted = try store.loadSyncState(scope) {
            outbox = SyncOutbox(cursor: persisted.outboxCursor)
            bookkeeping = persisted.bookkeeping
                .flatMap { try? JSONDecoder().decode(CloudSyncBookkeeping.self, from: $0) } ?? CloudSyncBookkeeping()
            let state = persisted.engineState.flatMap { try? JSONDecoder().decode(EngineState.self, from: $0) }
            token = state?.token
            pendingSaves = Set(state?.pending ?? [])
        } else {
            outbox = SyncOutbox(cursor: try store.latestChangeSeq())
            bookkeeping = CloudSyncBookkeeping()
            token = nil
            pendingSaves = []
            persist()
        }
        // Before anything reads or applies what bookkeeping kept.
        forgetWipedDataNow()
        running = true
        // The engine signs in as it starts: every outbox operation is
        // registered again (handleAccountChange, .signIn of this user).
        drainLocalChanges()
        schedule(Array(outbox.pending.keys))
        await retryHeld()
        if bookkeeping.initialFetchDone, !bookkeeping.uploadSweepDone { queueSweep() }
        if !bookkeeping.oversized.isEmpty {
            let names = bookkeeping.oversized.compactMap { name in
                SyncRecordNaming.parse(recordName: name).map { outbox.enqueueResend($0, dirty: []) }
            }
            bookkeeping.oversized = []
            schedule(names)
        }
    }

    func stop() {
        guard running else { return }
        running = false
        inFlight = [:]
        persist()
    }

    // MARK: - Readiness and divergence (CloudSyncEngine)

    func handoffReadiness() async throws -> MigrationHandoff.Readiness {
        await forgetWipedData()
        var readiness = MigrationHandoff.Readiness(
            running: running,
            uploadSweepDone: bookkeeping.uploadSweepDone,
            pendingChanges: outbox.pending.count + pendingSaves.count,
            heldFetched: heldNames.count,
            oversized: bookkeeping.oversized.count,
            divergedOnFirstContact: bookkeeping.unresolvedDivergences,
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
                missing += names.filter { known[$0]?.systemFields.isEmpty ?? true }.count
            }
        }
        readiness.rowsChecked = true
        readiness.rowCount = rowCount
        readiness.rowsWithoutServerRecord = missing
        readiness.wipeCommitted = wipeCommitted
        return readiness
    }

    var divergenceCounts: (total: Int, unresolved: Int) {
        (bookkeeping.totalDivergences, bookkeeping.unresolvedDivergences)
    }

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

    // MARK: - Delete All Data (CloudSyncEngine)

    func forgetWipedData() async {
        guard wipeUnhandled() else { return }
        await beginRemoteWrite()
        defer { endRemoteWrite() }
        forgetWipedDataNow()
    }

    private func wipeUnhandled() -> Bool {
        guard let wipe = try? store.committedWipeID() else { return false }
        return wipe != bookkeeping.handledWipeID
    }

    private func forgetWipedDataNow() {
        let wipe: UUID?
        do { wipe = try store.committedWipeID() } catch { return }
        seenWipeID = wipe
        if wipe != nil || bookkeeping.handledWipeID != nil { wipeCommitted = true }
        guard let wipe, bookkeeping.handledWipeID != wipe else { return }
        let hadDivergences: Bool
        do { hadDivergences = try CloudSyncEngine.forgetWipe(wipe, store: store, bookkeeping: &bookkeeping) } catch {
            return
        }
        persist()
        if hadDivergences {
            report(.divergence(total: bookkeeping.totalDivergences, unresolved: bookkeeping.unresolvedDivergences))
        }
    }

    /// The store's local-change handler (`CloudSyncEngine.localChangesCommitted`).
    func localChangesCommitted() async {
        drainLocalChanges()
        await forgetWipedData()
    }

    func tombstoneLegacyDeletes(_ keys: [SyncRowKey]) async throws -> LegacyDeleteTombstones {
        guard running else { throw CloudSyncFailure(description: "notRunning") }
        await beginRemoteWrite()
        defer { endRemoteWrite() }
        guard running else { throw CloudSyncFailure(description: "notRunning") }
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
            var batch = SyncRemoteBatch()
            batch.deletes = toWrite.map { SyncTombstone(key: $0, generation: 0) }
            batch.basedOnSeq = outbox.enqueuedThrough
            batch.basedOnWipeID = .some(seenWipeID)
            batch.state = currentState()
            do {
                try await store.applyRemote(batch, scope: scope)
                toSend += toWrite.map { outbox.enqueueDelete($0) }
                status.pending += toWrite.count
            } catch let error as SyncStoreError where error == .staleBatch || error == .wipeUnhandled {
                refusals.append("legacyDeletes.\(error)")
                status.pending += toWrite.count
            }
        }
        if !toSend.isEmpty, running {
            schedule(toSend)
            persist()
        }
        return status
    }

    // MARK: - Outbox

    func drainLocalChanges() {
        guard running else { return }
        do {
            while true {
                let page = try store.localChanges(after: outbox.enqueuedThrough, limit: 1000)
                if page.cursorExpired {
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
                schedule(outbox.ingest(page.changes))
            }
        } catch {}
    }

    private func schedule(_ recordNames: [String]) {
        for name in recordNames where outbox.entry(name) != nil { pendingSaves.insert(name) }
    }

    private func unschedule(_ recordName: String) { pendingSaves.remove(recordName) }

    private func enqueueAllRows(onlyWithoutRecord: Bool, dirtyAll: Bool, holdingCursorAt hold: Int64? = nil) throws {
        guard running else { return }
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
                schedule(queued)
            }
        }
    }

    private func enqueueAllTombstones(holdingCursorAt hold: Int64?) throws {
        guard running else { return }
        for entity in SyncRecordNaming.applyOrder where schema[entity] != nil {
            var after: UUID?
            while true {
                let tombstones = try store.tombstones(of: entity, after: after, limit: 500)
                guard let last = tombstones.last else { break }
                after = last.key.id
                schedule(tombstones.map { outbox.enqueueDelete($0.key, holdingCursorAt: hold) })
            }
        }
    }

    private func queueSweep() {
        do {
            try enqueueAllRows(onlyWithoutRecord: true, dirtyAll: false)
            if bookkeeping.sweepResendsTombstones == true { try enqueueAllTombstones(holdingCursorAt: nil) }
            sweepQueued = true
            checkSweepDone()
        } catch {}
    }

    private func checkSweepDone() {
        guard sweepQueued, !bookkeeping.uploadSweepDone,
              !outbox.pending.values.contains(where: \.isResend) else { return }
        bookkeeping.uploadSweepDone = true
        bookkeeping.sweepResendsTombstones = nil
        sweepQueued = false
        persist()
    }

    private func recreateVanishedRecords() {
        let due = bookkeeping.awaitingTombstone.filter { awaitingAtFetchStart.contains($0) }
        awaitingAtFetchStart = []
        guard running, !due.isEmpty else { return }
        let keys = due.compactMap(SyncRecordNaming.parse(recordName:))
        guard let rows = try? store.rows(keys) else { return }
        var names: [String] = []
        for key in keys where rows[key] != nil {
            names.append(outbox.enqueueResend(key, dirty: schema[key.entity].map { Set($0.defaults.keys) } ?? []))
        }
        bookkeeping.awaitingTombstone.removeAll { due.contains($0) }
        schedule(names)
        persist()
    }

    // MARK: - Account

    /// CKSyncEngine reports the account it runs under; another user than
    /// the scope's (or none) retires the engine (`handleAccountChange`).
    private func accountStillOurs() -> Bool {
        let current = services.account.current
        guard current == scope.userRecordName else {
            running = false
            inFlight = [:]
            persist()
            report(current == nil ? .signedOut : .accountChanged)
            return false
        }
        return true
    }

    // MARK: - Fetch (willFetchChanges ... didFetchChanges)

    /// One fetch: every change since the token as one page.
    func fetch() async throws {
        guard running, accountStillOurs() else { return }
        let started = Date.now
        zoneFetchFailed = false
        awaitingAtFetchStart = Set(bookkeeping.awaitingTombstone)
        report(.fetchStarted(started))

        if services.shouldFail(.newZoneFetch) {
            // didFetchRecordZoneChanges with an error.
            zoneFetchFailed = true
            report(.deferred(operation: .fetch, message: "networkUnavailable", at: .now))
        } else {
            let changes = services.server.newZoneChanges(account: scope.userRecordName, since: token, device: device)
            let tags = Dictionary((changes.records + changes.handoffs).map { ($0.name, $0.tag) }, uniquingKeysWith: { $1 })
            var modifications = changes.records.map { record -> CKRecord in
                let ck = CKRecord(recordType: record.recordType,
                                  recordID: CKRecord.ID(recordName: record.name, zoneID: Self.zoneID))
                ck.encryptedValues[SyncRecordNaming.payloadKey] = record.payload
                return ck
            }
            modifications += changes.handoffs.map {
                CKRecord(recordType: $0.recordType, recordID: CKRecord.ID(recordName: $0.name, zoneID: Self.zoneID))
            }
            modifications += foreign
            let deletions = foreignDeletions
            foreign = []
            foreignDeletions = []
            // .fetchedRecordZoneChanges
            await retryHeld()
            let own = CloudSyncEngine.ownZoneChanges(modifications: modifications, deletions: deletions)
            let fetched = own.records.map { record -> CloudSyncFetchedRecord in
                var fetched = CloudSyncEngine.fetched(from: record)
                fetched.systemFields = Self.systemFields(tag: tags[record.recordID.recordName] ?? "")
                if services.server.assetUnreadable(record.recordID.recordName, for: device) {
                    // The payload asset did not download: fetch it again later.
                    fetched.payload = nil
                    fetched.needsRefetch = true
                }
                return fetched
            }
            await applyFetched(fetched, deletions: own.deletions)
            try hit(.fetchAfterApply)
            // .stateUpdate: the token moves only after the changes were applied (or held).
            token = changes.token
            persist()
        }

        // .didFetchChanges
        let ended = Date.now
        if !heldNames.isEmpty { await retryHeld() }
        let caughtUp = heldNames.isEmpty
        if !zoneFetchFailed {
            if caughtUp {
                report(.fetchFinished(started: started, ended: ended))
            } else {
                report(.deferred(operation: .fetch, message: "\(heldNames.count) fetched record(s) wait to be applied", at: ended))
            }
            if caughtUp, !bookkeeping.initialFetchDone {
                bookkeeping.initialFetchDone = true
                persist()
            }
            recreateVanishedRecords()
        }
        if caughtUp, bookkeeping.initialFetchDone, !bookkeeping.uploadSweepDone, !sweepQueued { queueSweep() }
    }

    nonisolated static func systemFields(tag: String) -> Data { Data("fake-tag:\(tag)".utf8) }

    nonisolated static func tag(of systemFields: Data) -> String? {
        let text = String(decoding: systemFields, as: UTF8.self)
        guard text.hasPrefix("fake-tag:") else { return nil }
        return String(text.dropFirst("fake-tag:".count))
    }

    // MARK: - Send (willSendChanges ... didSendChanges)

    /// Sends pending changes batch by batch until none is left or a batch
    /// makes no progress (a retried failure).
    func send() async throws {
        guard running, accountStillOurs() else { return }
        drainLocalChanges()
        sendHardFailure = false
        sendRetrying = []
        sendListed = []
        var attempted: Set<String> = []
        while running {
            let held = heldNames
            let candidates = pendingSaves.subtracting(held).subtracting(attempted).sorted().prefix(Self.batchLimit)
            guard !candidates.isEmpty else { break }
            attempted.formUnion(candidates)
            let ids = candidates.map { CKRecord.ID(recordName: $0, zoneID: Self.zoneID) }
            let built: (records: [BuiltRecord], dropped: [CKRecord.ID])
            do { built = try buildRecords(for: ids) } catch { break }
            for id in built.dropped {
                pendingSaves.remove(id.recordName)
                outbox.drop(id.recordName)
            }
            if !built.dropped.isEmpty { checkSweepDone(); persist() }
            guard !built.records.isEmpty else { continue }
            if !bookkeeping.zoneCreated { bookkeeping.zoneCreated = true; persist() }

            var sent = SentChanges()
            if services.shouldFail(.newZoneSave) {
                // A network failure: CKSyncEngine keeps them pending and retries.
                sent.retried = built.records.map(\.name)
            } else {
                for record in built.records {
                    pendingSaves.remove(record.name)
                    switch services.server.save(
                        account: scope.userRecordName, device: device, name: record.name,
                        recordType: record.recordType, payload: record.payload, baseTag: record.baseTag,
                        isTombstone: record.isTombstone) {
                    case .saved(let tag): sent.saved.append((record.name, tag))
                    case .conflict(let server): sent.conflicts.append(server)
                    case .unknownItem: sent.unknownItem.append(record.name)
                    }
                }
            }
            try hit(.sendAfterServerSave)
            try await handleSent(sent)
        }
        let pending = pendingSaves
        if CloudSyncEngine.sendSucceeded(
            hardFailure: sendHardFailure, retrying: sendRetrying, pending: pending, listed: sendListed) {
            report(.sent(.now))
        }
    }

    private struct BuiltRecord {
        var name: String
        var recordType: String
        var payload: Data
        var baseTag: String?
        var isTombstone: Bool
    }

    private struct SentChanges {
        var saved: [(name: String, tag: String)] = []
        var conflicts: [FakeCloudServer.NewRecord] = []
        var unknownItem: [String] = []
        var retried: [String] = []
    }

    /// `CloudSyncEngine.buildRecords`: the live row, or a tombstone.
    private func buildRecords(for ids: [CKRecord.ID]) throws -> (records: [BuiltRecord], dropped: [CKRecord.ID]) {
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
        for entity in singletonEntities {
            let key = SyncRowKey(entity: entity, id: SyncRecordNaming.singletonID(entity: entity))
            if rows[key] == nil, let row = try store.rows(of: entity, after: nil, limit: 1).first {
                rows[key] = row
            }
        }
        let tombstones = try store.tombstones(keys.values.filter { rows[$0] == nil })
        let metadata = try store.recordMetadata(scope, recordNames: ids.map(\.recordName))

        var records: [BuiltRecord] = []
        var blockedUpdates: [SyncRecordMetadata] = []
        for id in ids {
            guard let key = keys[id] else { continue }
            let name = id.recordName
            let meta = metadata[name]
            if var meta, meta.blockedPayload != nil {
                meta.blockedLocalDirty.formUnion(outbox.entry(name)?.dirty ?? [])
                blockedUpdates.append(meta)
                report(.requiresNewerApp(recordName: name))
                sendListed.insert(name)
                dropped.append(id)
                continue
            }
            let baseTag = meta.flatMap { $0.systemFields.isEmpty ? nil : Self.tag(of: $0.systemFields) }
            let payload: Data
            let generation: Int64
            let isTombstone: Bool
            if var row = rows[key] {
                if SyncRecordNaming.descriptor(for: key.entity)?.identity == .singleton {
                    row.columns["id"] = .blob(CloudSyncEngine.uuidData(key.id))
                }
                generation = row.generation
                payload = try SyncPayloadCodec.encode(
                    row.columns, generation: generation,
                    unknown: SyncPayloadCodec.decodeExtras(meta?.unknownPayload))
                isTombstone = false
            } else if let tombstone = tombstones[key] {
                generation = tombstone
                payload = try SyncPayloadCodec.encodeTombstone(generation: tombstone)
                isTombstone = true
            } else {
                dropped.append(id)
                continue
            }
            guard payload.count <= CloudSyncEngine.assetPayloadLimit else {
                report(.oversized(recordName: name, bytes: payload.count))
                if !bookkeeping.oversized.contains(name) { bookkeeping.oversized.append(name) }
                sendListed.insert(name)
                dropped.append(id)
                continue
            }
            inFlight[name] = (outbox.entry(name)?.maxSeq ?? 0, generation)
            records.append(BuiltRecord(
                name: name, recordType: SyncRecordNaming.recordType(for: key.entity), payload: payload,
                baseTag: baseTag, isTombstone: isTombstone))
        }
        if !blockedUpdates.isEmpty {
            try saveMetadata(upserting: blockedUpdates, deleting: [])
        }
        return (records, dropped)
    }

    /// `CloudSyncEngine.handleSent`.
    private func handleSent(_ sent: SentChanges) async throws {
        var metadataUpserts: [SyncRecordMetadata] = []
        let existing = (try? store.recordMetadata(scope, recordNames: sent.saved.map(\.name))) ?? [:]
        for (name, tag) in sent.saved {
            guard let key = SyncRecordNaming.parse(recordName: name) else { continue }
            let carried = inFlight.removeValue(forKey: name)
            metadataUpserts.append(SyncRecordMetadata(
                recordName: name, entity: key.entity, rowID: key.id,
                systemFields: Self.systemFields(tag: tag),
                unknownPayload: existing[name]?.unknownPayload,
                serverGeneration: carried?.generation ?? existing[name]?.serverGeneration ?? 0))
            outbox.acknowledge(name, sentSeq: carried?.seq ?? 0)
        }
        let settled = sent.saved.map(\.name)
        schedule(settled.filter { outbox.entry($0) != nil })

        var needsFetch = false
        for (name, _) in sent.saved { sendRetrying.remove(name) }
        sendRetrying.formUnion(sent.conflicts.map(\.name) + sent.unknownItem + sent.retried)
        for name in sent.retried { pendingSaves.insert(name) }
        for name in sent.unknownItem {
            let key = SyncRecordNaming.parse(recordName: name)
            let previous = (try? store.recordMetadata(scope, recordNames: [name]))?[name]
            if var previous {
                previous.systemFields = Data()
                metadataUpserts.append(previous)
            }
            let local = key.flatMap { try? store.rows([$0])[$0] }
            if let local, !SyncDeletionRule.remoteDeleteApplies(
                localGeneration: local.generation, lastServerGeneration: previous?.serverGeneration) {
                pendingSaves.insert(name)
            } else {
                outbox.drop(name)
                if !bookkeeping.awaitingTombstone.contains(name) { bookkeeping.awaitingTombstone.append(name) }
                needsFetch = true
            }
            inFlight[name] = nil
        }
        for server in sent.conflicts { inFlight[server.name] = nil }
        try? saveMetadata(upserting: metadataUpserts, deleting: [])
        if !sent.conflicts.isEmpty { try await resolveConflicts(sent.conflicts) }
        checkSweepDone()
        persist()
        _ = needsFetch
    }

    /// `CloudSyncEngine.resolveConflicts`.
    private func resolveConflicts(_ servers: [FakeCloudServer.NewRecord]) async throws {
        let names = Set(servers.map(\.name))
        let known = (try? store.recordMetadata(scope, recordNames: Array(names))) ?? [:]
        for name in names {
            if outbox.entry(name)?.op == .delete { continue }
            guard let key = outbox.entry(name)?.key ?? SyncRecordNaming.parse(recordName: name) else { continue }
            if known[name].map({ $0.systemFields.isEmpty }) ?? true, let table = schema[key.entity] {
                outbox.enqueueResend(key, dirty: Set(table.defaults.keys))
            }
        }
        await applyFetched(servers.map(Self.fetched(from:)), deletions: [])
        try hit(.sendAfterConflictMerge)
    }

    nonisolated static func fetched(from server: FakeCloudServer.NewRecord) -> CloudSyncFetchedRecord {
        CloudSyncFetchedRecord(recordName: server.name, systemFields: systemFields(tag: server.tag), payload: server.payload)
    }

    // MARK: - Applying fetched changes (CloudSyncEngine.applyFetched, finish, makeBatch)

    private func applyFetched(
        _ records: [CloudSyncFetchedRecord], deletions: [String], heldBefore: UUID?? = nil
    ) async {
        var records = records
        func dropWipedHeld() {
            guard let heldBefore, bookkeeping.handledWipeID != heldBefore else { return }
            records = records.compactMap(CloudSyncBookkeeping.keptAfterWipe)
        }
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
                drainLocalChanges()
                forgetWipedDataNow()
                dropWipedHeld()
                var (batch, effects) = try CloudSyncEngine.makeBatch(CloudSyncEngine.FetchedBatchInput(
                    records: records, deletions: deletions, scope: scope, outbox: outbox, schema: schema,
                    tracksDivergence: tracksDivergence, wipeCommitted: wipeCommitted), store: store)
                batch.basedOnSeq = outbox.enqueuedThrough
                batch.basedOnWipeID = .some(seenWipeID)
                batch.state = currentState(addingDivergences: effects.diverged)
                do {
                    if let pending = beforeRemoteCommit, records.contains(where: { $0.recordName == pending.recordName }) {
                        beforeRemoteCommit = nil
                        await pending.hook()
                    }
                    if !batch.isEmpty { try await store.applyRemote(batch, scope: scope) }
                    if crashesHere(.afterRemoteCommit) { return }
                    finish(effects)
                    supersedeHeld(Set(records.map(\.recordName)).union(deletions))
                    let entities = Set(batch.upserts.map(\.row.entity) + batch.deletes.map(\.key.entity))
                    if !entities.isEmpty { report(.remoteChangesApplied(entities)) }
                    return
                } catch let error as SyncStoreError where attempt < 5 {
                    refusals.append("applyRemote.\(error)")
                    attempt += 1
                } catch where attempt < 2 {
                    attempt += 1
                    try? await Task.sleep(for: .milliseconds(250 * attempt))
                }
            }
        } catch {
            hold(records, deletions: deletions)
            report(.failed(operation: .fetch, message: String(describing: error), at: .now))
        }
    }

    private func finish(_ effects: CloudSyncEngine.ApplyEffects) {
        guard running else { return }
        var names: [String] = []
        for (name, seq) in effects.acknowledge {
            outbox.acknowledge(name, sentSeq: seq)
            if outbox.entry(name) == nil { unschedule(name) } else { names.append(name) }
        }
        for name in effects.blocked { report(.requiresNewerApp(recordName: name)) }
        sendListed.formUnion(effects.blocked)
        names += effects.reschedule
        names += effects.tombstones.map { outbox.enqueueDelete($0) }
        names += effects.resends.map { key in
            outbox.enqueueResend(key, dirty: schema[key.entity].map { Set($0.defaults.keys) } ?? [])
        }
        schedule(names)
        if !effects.settled.isEmpty {
            bookkeeping.awaitingTombstone.removeAll { effects.settled.contains($0) }
        }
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

    private var heldNames: Set<String> {
        Set(bookkeeping.deferred.map(\.recordName)).union(bookkeeping.deferredDeletions)
    }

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

    private func retryHeld() async {
        await forgetWipedData()
        let handledWipe = bookkeeping.handledWipeID
        let retried = bookkeeping.deferred
        var records: [CloudSyncFetchedRecord] = []
        for held in bookkeeping.deferred {
            guard held.needsRefetch else { records.append(held); continue }
            // database.record(for:): a failure keeps it held; a record gone
            // from the server (unknownItem) is dropped.
            let failed = services.shouldFail(.newZoneFetch)
            let server = services.server.newRecords(account: scope.userRecordName)[held.recordName]
            // The answer is in; the engine resumes later.
            if let hook = duringRefetch {
                duringRefetch = nil
                await hook()
            }
            if failed { records.append(held); continue }
            guard let server else { continue }
            var fetched = Self.fetched(from: server)
            if services.server.assetUnreadable(held.recordName, for: device) {
                fetched.payload = nil
                fetched.needsRefetch = true
            }
            if held.onlyIfTombstone == true {
                guard let payload = fetched.payload, SyncPayloadCodec.isTombstone(payload) else {
                    if fetched.needsRefetch { records.append(held) }
                    continue
                }
            }
            records.append(fetched)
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

    // MARK: - Persistence

    /// `CloudSyncEngine.saveMetadata`: metadata read before a wipe that
    /// committed since is saved only once the wipe is handled.
    private func saveMetadata(upserting: [SyncRecordMetadata], deleting: [String]) throws {
        do {
            try store.saveRecordMetadata(scope, upserting: upserting, deleting: deleting, basedOnWipeID: seenWipeID)
        } catch SyncStoreError.wipeUnhandled {
            refusals.append("metadata.wipeUnhandled")
            forgetWipedDataNow()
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
        CloudSyncEngine.persistedState(
            engineState: try? JSONEncoder().encode(EngineState(token: token, pending: pendingSaves.sorted())),
            outbox: outbox, bookkeeping: bookkeeping, addingDivergences: diverged)
    }

    private func persist() {
        do {
            try store.saveSyncState(scope, currentState())
        } catch SyncStoreError.wipeUnhandled {
            refusals.append("persist.wipeUnhandled")
            forgetWipedDataNow()
        } catch {}
    }
}
