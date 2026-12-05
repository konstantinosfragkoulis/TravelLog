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
    /// unknownItem saves known when the current fetch began: only a fetch
    /// that started after the server lost them can prove no tombstone exists.
    private var awaitingAtFetchStart: Set<String> = []

    init(
        store: any SyncStore,
        database: CKDatabase,
        scope: SyncScope,
        report: @escaping @Sendable (CloudSyncEngineReport) -> Void
    ) {
        self.store = store
        self.database = database
        self.scope = scope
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
        Self.removeAssetFiles()
        makeEngine(state: engineState)
        store.setLocalChangeHandler { [weak self] _ in
            guard let self else { return }
            Task { await self.drainLocalChanges() }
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

    func fetchNow() async throws {
        try await engine?.fetchChanges()
    }

    func sendNow() async throws {
        try await engine?.sendChanges()
    }

    // MARK: - Outbox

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

    /// Re-sends every local delete: the pruned log may have held unsent ones.
    /// Deleting a record the server lacks is answered unknownItem: done.
    private func enqueueAllTombstones(holdingCursorAt hold: Int64) throws {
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
            await applyFetched(
                changes.modifications.map { Self.fetched(from: $0.record) },
                deletions: changes.deletions.map(\.recordID.recordName))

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
            try store.saveRecordMetadata(scope, upserting: blockedUpdates, deleting: [])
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
    private struct ApplyEffects {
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
    }

    /// Applies fetched versions and explicit tombstones in one store
    /// transaction. A row the fetch does not mention is never touched.
    private func applyFetched(_ records: [CloudSyncFetchedRecord], deletions: [String]) async {
        let unreadable = records.filter(\.needsRefetch)
        let records = records.filter { !$0.needsRefetch }
        if !unreadable.isEmpty { hold(unreadable, deletions: []) }
        guard !records.isEmpty || !deletions.isEmpty else { return }
        do {
            var attempt = 0
            while true {
                // Read local changes first: the merge must see every local
                // commit up to `basedOnSeq`, and the store rejects the batch
                // if one lands on its rows after that.
                drainLocalChanges()
                var (batch, effects) = try makeBatch(records, deletions: deletions)
                batch.basedOnSeq = outbox.enqueuedThrough
                batch.state = currentState()
                do {
                    if !batch.isEmpty { try await store.applyRemote(batch, scope: scope) }
                    finish(effects)
                    supersedeHeld(Set(records.map(\.recordName)).union(deletions))
                    let entities = Set(batch.upserts.map(\.row.entity) + batch.deletes.map(\.key.entity))
                    if !entities.isEmpty { report(.remoteChangesApplied(entities)) }
                    return
                } catch SyncStoreError.staleBatch where attempt < 5 {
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
        checkSweepDone()
        persist()
    }

    private struct Incoming {
        var key: SyncRowKey
        var recordName: String
        var decoded: SyncPayloadCodec.Decoded
        var systemFields: Data
    }

    /// Pure with respect to the outbox: reads rows, tombstones and metadata
    /// and returns the batch plus the outbox work for after it commits.
    private func makeBatch(
        _ records: [CloudSyncFetchedRecord], deletions: [String]
    ) throws -> (SyncRemoteBatch, ApplyEffects) {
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
        var records: [CloudSyncFetchedRecord] = []
        for held in bookkeeping.deferred {
            guard held.needsRefetch else { records.append(held); continue }
            let id = CKRecord.ID(recordName: held.recordName, zoneID: Self.zoneID)
            do {
                records.append(Self.fetched(from: try await database.record(for: id)))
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
        guard !records.isEmpty || !deletions.isEmpty else { return }
        bookkeeping.deferred = []
        bookkeeping.deferredDeletions = []
        await applyFetched(records, deletions: deletions)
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
            try store.saveRecordMetadata(scope, upserting: metadataUpserts, deleting: metadataDeletes)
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
            resetBookkeeping()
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
    private func resetBookkeeping() {
        do { try store.resetSyncBookkeeping(scope) } catch {
            logger.error("Resetting sync bookkeeping failed: \(error.localizedDescription)")
        }
        bookkeeping = CloudSyncBookkeeping()
        inFlight = [:]
        engineState = nil
        sweepQueued = false
        persist()
    }

    // MARK: - Persistence and reporting

    private func currentState() -> SyncPersistedState {
        SyncPersistedState(
            engineState: engineState.flatMap { try? JSONEncoder().encode($0) },
            outboxCursor: outbox.ackedThrough,
            bookkeeping: try? JSONEncoder().encode(bookkeeping))
    }

    private func persist() {
        do { try store.saveSyncState(scope, currentState()) } catch {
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
