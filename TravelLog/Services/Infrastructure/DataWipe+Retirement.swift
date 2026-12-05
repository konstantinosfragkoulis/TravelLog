//
//  DataWipe+Retirement.swift
//  TravelLog
//
//  Delete All Data also retires what the one-time update kept on this device
//  (plan 1.11): the legacy SwiftData store families, every run folder (with
//  the pre-update backup and the hydration mirror) and the update receipt.
//
//  The authority is the wipe receipt (`store_meta.wipe_receipt`), committed
//  in the same SQLite transaction as the wipe's row deletions. A wipe that
//  rolls back, or a crash before its commit, leaves no receipt, so nothing
//  is retired. A crash after the commit leaves a receipt that state.json
//  does not record as retired yet, and the next launch finishes it once the
//  store is active (`LaunchCoordinator`). Nothing else ever retires these
//  files.
//
//  Kept in the removal release: it uses no LegacyStoreKit or gateway types.
//

import Foundation
import os

/// `store_meta.wipe_receipt`: which Delete All Data committed, and when.
nonisolated struct WipeReceipt: Codable, Equatable, Sendable {
    static let metaKey = "wipe_receipt"

    /// A new id per wipe ("W"); state.json records the last one retired.
    var id: UUID
    var committedAt: Date
    /// How many launches had activated without being able to check for an
    /// interrupted wipe cleanup when this one committed
    /// (`DataWipe.uncheckedLaunches`); nil in receipts written before it.
    var uncheckedLaunches: Int?
    /// The Inbox copies waiting at the wipe, by file number: all a replay of
    /// its cleanup may remove there. Nil: none.
    var inboxFiles: [Int]?

    init(id: UUID = UUID(), committedAt: Date = .now, uncheckedLaunches: Int? = nil, inboxFiles: [Int]? = nil) {
        self.id = id
        self.committedAt = committedAt
        self.uncheckedLaunches = uncheckedLaunches
        self.inboxFiles = inboxFiles
    }

    var sqlValue: SQLValue {
        // Encoding plain fields cannot fail.
        .blob((try? JSONEncoder().encode(self)) ?? Data())
    }

    init?(sqlValue: SQLValue) {
        let data: Data
        switch sqlValue {
        case .blob(let blob): data = blob
        case .text(let text): data = Data(text.utf8)
        default: return nil
        }
        guard let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = decoded
    }

    /// The committed receipt of `container`'s store, nil when no wipe ever
    /// committed there. A receipt that does not decode authorizes nothing.
    static func committed(in container: ModelContainer) throws -> WipeReceipt? {
        try committed(in: container.database.read { try StoreMetaSnapshot(reading: $0) })
    }

    /// `committed(in:)` for the checks activation makes before anything
    /// writes the store: an attached store always answers, from `store_meta`
    /// as read at attach when a read fails (`activationStoreMeta`). Never for
    /// later readers: a wipe since would make that copy stale.
    static func committedAtActivation(in container: ModelContainer) throws -> WipeReceipt? {
        try committed(in: container.activationStoreMeta())
    }

    static func committed(in meta: StoreMetaSnapshot) -> WipeReceipt? {
        meta.values[metaKey].flatMap { WipeReceipt(sqlValue: $0) }
    }
}

/// Retires the update's leftovers for a committed wipe receipt. Idempotent:
/// files already gone count as removed, and a receipt state.json already
/// records as retired is left alone.
nonisolated struct WipeRetirement: Sendable {
    enum Refusal: String, Sendable, Equatable {
        /// No state.json: this store was never activated by the coordinator.
        case noState
        /// Protected data not readable yet.
        case stateNotReady
        case stateUnreadable
        /// state.json does not say the store is active.
        case notActive
    }

    enum Outcome: Sendable, Equatable {
        /// Off for this process (the DEBUG test host's container).
        case disabled
        /// No committed wipe receipt: nothing is authorized.
        case noReceipt
        case alreadyRetired(UUID)
        /// `overrodeDivergence`: an unresolved first-contact divergence
        /// would have kept the legacy files; the caller resolves it.
        case retired(UUID, overrodeDivergence: Bool)
        /// Something could not be removed or recorded; tried again at the
        /// next launch.
        case incomplete(UUID)
        case refused(Refusal)

        /// Whether the wipe owes nothing more here.
        var isSettled: Bool {
            switch self {
            case .disabled, .noReceipt, .alreadyRetired, .retired: true
            case .incomplete, .refused: false
            }
        }
    }

    /// Where the legacy families live.
    var locator: LegacySourceLocator
    /// The update receipt in `Application Support/LegacyMigration`, the
    /// folder that also holds runs/ and state.json. The instance every
    /// receipt writer uses, so removing it is serialized with their updates.
    var receipts: MigrationReceiptStore
    /// `legacyStoreRemovalPending_v1`: the released app (and the locator)
    /// never migrate the app container's family again.
    var markLegacyStoreRemovalPending: @Sendable () -> Void
    /// KVS `legacyMigration.oldZoneRetired_v1`: fresh installs of this
    /// account don't hydrate the old zone (best effort; the zone is kept).
    var markOldZoneRetired: @Sendable () -> Void
    /// Raises the Visit and live acceptance floors to a committed wipe's
    /// time (never lowers them).
    var raiseAcceptanceFloors: @Sendable (Date) -> Void
    var isEnabled = true
    /// Reads the committed receipt for the acceptance floors at activation
    /// (tests inject a read failure).
    var readCommittedReceipt: @Sendable (ModelContainer) throws -> WipeReceipt? = {
        try WipeReceipt.committedAtActivation(in: $0)
    }

    private static let logger = Logger(subsystem: "com.travellog.app", category: "DataWipe")
    /// One retirement at a time in the process (a wipe and the launch check).
    private static let lock = NSLock()

    /// The device's own files. Off in the DEBUG test host, whose container
    /// is a private test store: its wipes never reach the simulator app's
    /// legacy store or update files.
    static var application: WipeRetirement {
        WipeRetirement(
            locator: .production,
            receipts: .shared,
            markLegacyStoreRemovalPending: {
                UserDefaults.standard.set(true, forKey: LegacySourceLocator.removalPendingKey)
            },
            markOldZoneRetired: {
                NSUbiquitousKeyValueStore.default.set(true, forKey: HydrationProbe.retiredKVSKey)
                NSUbiquitousKeyValueStore.default.synchronize()
            },
            raiseAcceptanceFloors: { DataWipe.raiseAcceptanceFloors(to: $0, defaults: .standard) },
            isEnabled: !LaunchCoordinator.isTestHost)
    }

    var migrationDirectory: URL { receipts.directory }
    var runsDirectory: URL { migrationDirectory.appending(path: "runs", directoryHint: .isDirectory) }

    /// The main photo-import checkpoint the released app kept beside its
    /// store (`PhotoImportCheckpointJournal`).
    static let photoCheckpointSuffix = ".photo-import-checkpoint.json"

    /// Whether the files a run kept may be retired. A first-contact
    /// divergence keeps them (they hold the versions iCloud replaced) for
    /// every retirement except one an explicit Delete All Data authorized:
    /// the user asked for all of it to go, so nothing is left to diverge.
    static func mayRetire(_ record: MigrationStateRecord, explicitWipe: Bool) -> Bool {
        explicitWipe || !(record.cloud?.blocksLegacyRetirement ?? false)
    }

    /// Activation, before anything replays held location callbacks: the
    /// wipe sets its acceptance floors right after its commit, so a crash in
    /// between would let the inbox replay pre-wipe fixes into the wiped
    /// store. The committed receipt's time stands in for them.
    /// False when the receipt could not be read: the floors are unknown, so
    /// the caller keeps held callbacks from replaying and asks again (never
    /// a floor of "now", which would reject real post-wipe fixes).
    @discardableResult
    func reassertAcceptanceFloors(container: ModelContainer) -> Bool {
        guard isEnabled else { return true }
        do {
            if let receipt = try readCommittedReceipt(container) {
                raiseAcceptanceFloors(receipt.committedAt)
            }
            return true
        } catch {
            Self.logger.error("The wipe receipt could not be read for the acceptance floors: \((error as NSError).code, privacy: .public)")
            return false
        }
    }

    /// Launch (plan 1.11 step 5): the store is active and attached; a
    /// receipt committed before a crash is retired now.
    @discardableResult
    func finishPendingRetirement(container: ModelContainer, stateStore: MigrationStateStore) async -> Outcome {
        let outcome = retirePending(container: container, stateStore: stateStore)
        switch outcome {
        case .disabled, .noReceipt, .alreadyRetired:
            break
        case .retired:
            Self.logger.notice("Finished the retirement a committed Delete All Data authorized.")
        case .incomplete, .refused:
            Self.logger.error("The retirement a committed Delete All Data authorized is still owed (\(String(describing: outcome), privacy: .public)).")
        }
        return outcome
    }

    /// Reads the committed receipt from `container`, then retires it.
    func retirePending(container: ModelContainer, stateStore: MigrationStateStore) -> Outcome {
        guard isEnabled else { return .disabled }
        let receipt: WipeReceipt?
        do {
            // Live, never the attach copy: it runs detached, maybe after a
            // wipe in this process, and a stale receipt must not be retired
            // over a newer one.
            receipt = try WipeReceipt.committed(in: container)
        } catch {
            Self.logger.error("The wipe receipt could not be read: \((error as NSError).code, privacy: .public)")
            return .refused(.stateUnreadable)
        }
        guard let receipt else { return .noReceipt }
        return retire(receipt, stateStore: stateStore, container: container)
    }

    /// Retires for `receipt`, which must be committed in the active store.
    /// state.json records it only once every file is gone, so a failure or a
    /// crash part way leaves it owed.
    /// `container`: the active store, for what must outlive state.json
    /// (`keepRunCopies`); without it a corrupt proof keeps the retirement owed.
    func retire(_ receipt: WipeReceipt, stateStore: MigrationStateStore, container: ModelContainer? = nil) -> Outcome {
        guard isEnabled else { return .disabled }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let record: MigrationStateRecord
        do throws(MigrationStateStore.LoadError) {
            guard let loaded = try stateStore.load() else { return .refused(.noState) }
            record = loaded
        } catch {
            return .refused(error == .notReady ? .stateNotReady : .stateUnreadable)
        }
        guard record.state == .active else { return .refused(.notActive) }
        let wipeID = receipt.id.uuidString
        if record.retired, record.retiredWipeID == wipeID { return .alreadyRetired(receipt.id) }
        // Only a committed Delete All Data retires anything (plan 1.11), so
        // the divergence never holds this one back.
        guard Self.mayRetire(record, explicitWipe: true) else { return .incomplete(receipt.id) }

        // Durable authority first: a crash part way never lets the app
        // container's family be migrated again.
        markLegacyStoreRemovalPending()
        markOldZoneRetired()
        // runs/ holds the only copy of what the first sync start still reads.
        guard keepRunCopies(record, stateStore: stateStore, container: container) else { return .incomplete(receipt.id) }

        var removed = true
        var touched: Set<URL> = []
        for kind in [MigrationStateRecord.SourceKind.appGroup, .appContainer] {
            guard let family = locator.family(kind) else { continue }
            let main = family.mainName
            let names = LegacyFamily.sidecarSuffixes.map { main + $0 }
                + [main, family.supportName, main + Self.photoCheckpointSuffix]
            for name in names {
                removed = PrivateFileCleanup.remove(family.directory.appending(path: name)) && removed
            }
            touched.insert(family.directory)
        }
        removed = PrivateFileCleanup.remove(runsDirectory) && removed
        // Settings offers the update section while a receipt exists.
        removed = receipts.remove() && removed
        // And the temp files killed writes left beside the receipt and state.json.
        removed = receipts.removeTemporaryFiles() && removed
        removed = stateStore.removeTemporaryFiles() && removed
        touched.insert(migrationDirectory)
        // The removals must be durable before state.json says they happened.
        for directory in touched where FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            do {
                try DurableFile.syncDirectory(directory)
            } catch {
                removed = false
            }
        }
        guard removed else {
            Self.logger.error("Delete All Data committed, but an update file could not be removed; retried at the next launch.")
            return .incomplete(receipt.id)
        }
        // The divergence is judged as the record stands at the write (sync
        // may have recorded one since the read above). Its resolution is
        // sync's state, saved through the coordinator (`wipeResolvedDivergence`)
        // so it is serialized with sync's own saves; never written here.
        var overrodeDivergence = false
        do {
            try stateStore.update { record in
                record.retiredWipeID = wipeID
                record.retired = true
                overrodeDivergence = record.cloud?.blocksLegacyRetirement ?? false
            }
        } catch {
            Self.logger.error("The retirement could not be recorded: \((error as NSError).code, privacy: .public)")
            return .incomplete(receipt.id)
        }
        if overrodeDivergence {
            Self.logger.notice("Delete All Data overrode an unresolved iCloud divergence: the update's files are retired.")
        }
        Self.logger.notice("Retired the update's files for a committed Delete All Data.")
        return .retired(receipt.id, overrodeDivergence: overrodeDivergence)
    }

    /// What the run's proof file comes to when it can't be read
    /// (`MigrationHandoffEvaluator.proof`).
    static func proofFileState(_ facts: MigrationCloudFacts) -> OldZoneEvidenceRecord.FileState {
        switch facts.origin {
        case .legacyStore:
            guard case .records? = facts.evidence, let file = facts.evidenceFile else { return .absent }
            return OldZoneEvidenceRecord.inspect(file)
        case .hydration:
            guard let file = facts.hydrationCaptureFile else { return .absent }
            if MigrationRunner.confirmedAbsent(file) { return .absent }
            guard let data = try? Data(contentsOf: file) else { return .unreadable }
            guard (try? JSONDecoder().decode(OldZoneSnapshot.self, from: data)) != nil else {
                return .corrupt(size: data.count, sha256: MigrationCloudState.LegacyDeletesUnknown.digest(data))
            }
            return .readable
        case .adoptedExisting, .freshEmpty, .continuedWithoutOlderTrips, .continuedWithoutICloudData:
            return .absent
        }
    }

    /// Saves into state.json, before runs/ goes, what the first sync start
    /// still reads from the run's files:
    /// - the proof for the tables a wipe keeps, as that start does, for the
    ///   handoff's coverage (`MigrationHandoffEvaluator`);
    /// - the legacy store's unsent deletes, every table's, record name, type
    ///   and change tag only (`LegacyDeleteIntent.retained`): a delete intent
    ///   agrees with the wipe, and a deleted row's copy another device
    ///   uploaded must not come back;
    /// - the ownership decision's sample (`AccountOwnership.sampleCandidates`).
    /// Nothing else of the wiped tables' evidence is kept.
    ///
    /// A proof that can't be read: one possibly passing (I/O, data protection
    /// before the first unlock) holds the retirement back, so the files stay
    /// and it is retried at the next launch. A corrupt one never does: the
    /// legacy deletes are recorded unknowable first (state.json and
    /// `store_meta` of `container`), then the files go. One already gone has
    /// nothing left to keep. False: retried later, nothing removed.
    func keepRunCopies(_ record: MigrationStateRecord, stateStore: MigrationStateStore, container: ModelContainer?) -> Bool {
        let facts = LaunchCoordinator.cloudFacts(for: record, runsDirectory: runsDirectory)
        let state = record.cloud ?? MigrationCloudState()
        let open = !(state.handoff ?? facts.initialHandoff).isFinal
        let needsProof = MigrationHandoff.needsKeptProof(facts: facts, state: state)
        // A legacy store's evidence is all the ownership decision reads.
        let needsSample = open && state.ownershipSample == nil && facts.origin == .legacyStore
        // Any account's start may still establish them (`LegacyDeleteIntent.isDue`).
        // Readable deletes are kept even with an unknowable flag recorded.
        var needsDeletes = open && state.pendingLegacyDeletes == nil && facts.origin == .legacyStore
        if case .records? = facts.evidence {} else { needsDeletes = false }
        guard needsProof || needsSample || needsDeletes else { return true }
        guard let proof = MigrationHandoffEvaluator.proof(for: facts) else {
            let unknown: MigrationCloudState.LegacyDeletesUnknown
            switch Self.proofFileState(facts) {
            case .unreadable, .readable:
                Self.logger.error("The run's proof could not be read; the update's files stay until it can be kept.")
                return false
            case .absent:
                guard needsDeletes else {
                    Self.logger.error("The run's proof is gone; the wipe retires the rest unkept.")
                    return true
                }
                unknown = .init(reason: .evidenceGone)
            case .corrupt(let size, let sha):
                guard needsDeletes else {
                    Self.logger.error("The run's proof is corrupt; the wipe retires it unkept.")
                    return true
                }
                unknown = .init(reason: .evidenceCorrupt, fileSize: size, sha256: sha)
            }
            // Recorded first, in both places; a failed write keeps it owed.
            do {
                guard let container else { throw CocoaError(.fileWriteUnknown) }
                try unknown.persist(in: container)
                try stateStore.update { record in
                    var cloud = record.cloud ?? MigrationCloudState()
                    if cloud.legacyDeletesUnknown == nil { cloud.legacyDeletesUnknown = unknown }
                    record.cloud = cloud
                }
            } catch {
                Self.logger.error("The legacy deletes could not be recorded unknowable: \((error as NSError).code, privacy: .public)")
                return false
            }
            Self.logger.error("""
                The run's proof is \(unknown.reason.rawValue, privacy: .public) \
                (\(unknown.fileSize ?? 0, privacy: .public) bytes, SHA-256 \(unknown.sha256 ?? "-", privacy: .public)): \
                the legacy deletes are recorded unknowable and the wipe retires it.
                """)
            return true
        }
        let kept = MigrationHandoff.keptProof(from: proof)
        var sample: [String]?
        var deletes: [OldZoneEvidenceRecord]?
        if case .evidence(let records) = proof {
            sample = AccountOwnership.sampleCandidates(records)
            deletes = LegacyDeleteIntent.retained(records)
        }
        do {
            try stateStore.update { record in
                var cloud = record.cloud ?? MigrationCloudState()
                // A sync start saved the proof meanwhile (the same run's).
                if needsProof, cloud.keptTableProof == nil { cloud.keptTableProof = kept }
                if needsSample, cloud.ownershipSample == nil { cloud.ownershipSample = sample }
                if needsDeletes, cloud.pendingLegacyDeletes == nil { cloud.pendingLegacyDeletes = deletes }
                record.cloud = cloud
            }
            return true
        } catch {
            Self.logger.error("The run's proof for the kept tables could not be saved: \((error as NSError).code, privacy: .public)")
            return false
        }
    }
}

extension DataWipe {
    /// Raises the Visit and live acceptance floors to `date`; a later floor
    /// stays (floors only ever rise).
    nonisolated static func raiseAcceptanceFloors(to date: Date, defaults: UserDefaults) {
        for key in [VisitRecorder.acceptanceFloorKey, PingRecorder.liveAcceptanceFloorKey] {
            if let current = defaults.object(forKey: key) as? Date, current >= date { continue }
            defaults.set(date, forKey: key)
        }
    }
}
