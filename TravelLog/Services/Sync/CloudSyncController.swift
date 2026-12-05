//
//  CloudSyncController.swift
//  TravelLog
//
//  Starts and stops the sync engine on the `iCloudSyncEnabled` switch
//  without a relaunch, decides which iCloud account a start may use, routes
//  silent pushes and background fetches to the engine, and publishes the
//  state Settings shows under the switch.
//

import CloudKit
import Foundation
import Observation
import os
import UIKit

/// UserDefaults keys the app already reads; the values must stay identical
/// to `AppDelegate`'s constants so Settings keeps working. The import stamps
/// live in `CloudImportStamps`.
nonisolated enum CloudSyncDefaultsKeys {
    static let iCloudSyncEnabled = "iCloudSyncEnabled"
    static let lastSuccessfulCloudSyncAt = "lastSuccessfulCloudSyncAt_v1"
    static let lastCloudKitError = "lastCloudKitError"
    static let lastCloudKitErrorEventType = "lastCloudKitErrorEventType_v1"
    static let cloudKitContainerIdentifier = "iCloud.com.kfragkoulis.TravelLog"
    /// Device-local: the iCloud user this store last synced with.
    static let lastSyncedUserRecordName = "cloudSyncLastUserRecordName_v1"
}

/// Where the launch's store stands, as the update reports it
/// (`CloudSyncController.reportMigrationStore`). Readable from any thread.
nonisolated enum MigrationStoreStatus: Sendable, Equatable {
    /// Nothing reported (tests, a build without the update wired).
    case unreported
    /// The update has not activated the store yet (migrating, probing iCloud
    /// for the old app's data, filling the store from it).
    case pending
    case active
}

/// What the update tells sync, implemented by the launch coordinator. Sync
/// never starts before the store is activated, and only for an account the
/// store's ownership decision (`AccountOwnership`) authorizes.
@MainActor
protocol MigrationSyncGate: AnyObject {
    /// Nil until the store is activated and attached.
    var cloudFacts: MigrationCloudFacts? { get }
    /// The cloud part of the migration state (state.json).
    func loadCloudState() -> MigrationCloudState
    /// Persists it durably; a throw leaves the previous state.
    func saveCloudState(_ state: MigrationCloudState) throws
    /// `loadCloudState`, with anything saved into state.json outside sync
    /// since (a wipe's retirement keeps `keptTableProof` and
    /// `ownershipSample` there).
    /// Throws when state.json can't be read.
    func reloadCloudState() throws -> MigrationCloudState
    /// The store activated empty because no account was signed in
    /// (`MigrationCloudFacts.mayHoldUnseenICloudData`), and sync is about to
    /// start for `account` for the first time: look in its old zone once,
    /// the way a fresh install does (probe, hydration, the strict pipeline,
    /// `HydrationProbe.recheckBeforeActivation`), and replace the store with
    /// the hydrated one only while it still holds no user rows (writers held
    /// meanwhile). Returns when that is settled; sync starts after it.
    func rehydrateEmptyStore(account: String) async -> EmptyStoreRehydration
}

extension MigrationSyncGate {
    /// A gate whose state only sync saves.
    func reloadCloudState() -> MigrationCloudState { loadCloudState() }
}

/// How the one look in iCloud for an empty store ended.
nonisolated enum EmptyStoreRehydration: Sendable, Equatable {
    /// The store was replaced by one filled from the old zone (its facts
    /// now say `.hydration`).
    case hydrated
    /// Nothing replaced: why.
    case notNeeded(MigrationCloudState.EmptyStoreRecheck.Outcome)
    /// It could not be settled now (offline, an unknown answer): ask again later.
    case retryLater
}

/// A sync failure as an `Error` for the app's hooks.
nonisolated struct CloudSyncFailure: Error, CustomStringConvertible, Sendable {
    var description: String
    /// The engine retries it by itself: neither recorded nor clearing a
    /// recorded failure (the old mirroring's deferred-request case).
    var isRetryable = false
}

@MainActor
@Observable
final class CloudSyncController {

    static let shared = CloudSyncController()

    enum Phase: Equatable, Sendable {
        case off
        /// Running, no complete fetch yet: the store may still be hydrating.
        case waitingForFirstSync
        case synced(Date)
        /// No usable iCloud account; starts when one signs in.
        case signedOut
        /// Another iCloud account than the one this store synced with; waits
        /// for `adoptCurrentAccount()`.
        case accountChanged
        case quotaExceeded
        /// The user deleted the app's iCloud data; sync was turned off.
        case zonePurged
        /// The update has not activated the store yet: sync waits for it.
        case waitingForUpdate
        /// Which account owns the updated store could not be checked yet
        /// (offline); retried with backoff.
        case checkingAccount
    }

    /// App work tied to engine transitions. AppDelegate wires these to its
    /// existing statics (`cloudImportStarted(at:)`, `cloudImportFinished`,
    /// `cloudExportFinished`, `rearmDatasetRepairsOnCloudTransition`,
    /// `cloudRemoteChangesApplied`).
    struct Hooks: Sendable {
        var engineStarted: @Sendable () -> Void = {}
        var engineStopped: @Sendable () -> Void = {}
        var importStarted: @Sendable (_ at: Date) -> Void = { _ in }
        var importFinished: @Sendable (_ start: Date, _ end: Date, _ succeeded: Bool, _ error: (any Error)?) -> Void = { _, _, _, _ in }
        var exportFinished: @Sendable (_ at: Date, _ succeeded: Bool, _ error: (any Error)?) -> Void = { _, _, _ in }
        var remoteChangesApplied: @Sendable (Set<String>) -> Void = { _ in }
    }

    private(set) var phase: Phase = .off
    /// Rows too large to sync; they stay on this device.
    private(set) var oversizedRecordNames: Set<String> = []
    /// Records written by a newer app version, held read-only.
    private(set) var recordsNeedingUpdate: Set<String> = []

    /// Whether the engine runs now. Replaces `storeSyncsWithCloudThisLaunch`:
    /// sync can start and stop mid-process. Readable from any thread.
    nonisolated static let syncsWithCloud = OSAllocatedUnfairLock(initialState: false)

    @ObservationIgnored private var store: (any SyncStore)?
    @ObservationIgnored private var hooks = Hooks()
    @ObservationIgnored private var engine: CloudSyncEngine?
    @ObservationIgnored private var observedPreference: Bool?
    /// Start and stop run one after another, in switch order.
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var fetchStartedAt: Date?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let logger = Logger(subsystem: "com.travellog.app", category: "CloudSync")

    /// The update's side (nil: sync never starts).
    @ObservationIgnored private var migration: (any MigrationSyncGate)?
    @ObservationIgnored private let cloud: CloudMigrationServices
    @ObservationIgnored private lazy var oldZoneMonitor = OldZoneMonitor(defaults: defaults, source: cloud.oldZone)
    @ObservationIgnored private var scope: SyncScope?
    @ObservationIgnored private var handoffEvaluation: Task<Void, Never>?
    /// A coverage gap is checked again once per launch.
    @ObservationIgnored private var gapCheckedThisLaunch = false
    @ObservationIgnored private var markerCheckedThisLaunch = false
    /// The current engine completed a fetch: a zone deleted or reset while
    /// the device was away is handled, so readiness may vouch for the zone.
    @ObservationIgnored private var engineHasFetched = false
    @ObservationIgnored private var ownershipRetry: Task<Void, Never>?
    @ObservationIgnored private var ownershipAttempts = 0
    /// The update is looking in iCloud for an empty store: sync waits.
    @ObservationIgnored private var rehydration: Task<Void, Never>?

    /// Whether the store is activated, as the update last reported it.
    nonisolated static let migrationStoreStatus = OSAllocatedUnfairLock<MigrationStoreStatus>(initialState: .unreported)

    init(defaults: UserDefaults = .standard, cloud: CloudMigrationServices = .live) {
        self.defaults = defaults
        self.cloud = cloud
    }

    private var container: CKContainer {
        CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
    }

    // MARK: - Lifecycle

    /// Call once at launch, before any push or background task can arrive.
    /// `migration` is the update's launch coordinator; without one the engine
    /// never starts.
    func configure(store: any SyncStore, hooks: Hooks, migration: (any MigrationSyncGate)?) {
        self.store = store
        self.hooks = hooks
        self.migration = migration
        CloudImportStamps.removeLegacyStamps(defaults)
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.preferenceMayHaveChanged() }
        })
        // A sign-in (or a switch back) while waiting: try again.
        observers.append(NotificationCenter.default.addObserver(
            forName: .CKAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateAccountBoundState()
                self?.accountMayHaveChanged()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
        preferenceMayHaveChanged()
    }

    /// Delete All Data committed (or may have, before this launch): sync's
    /// bookkeeping forgets the divergences it kept, with their values, and
    /// the held fetched versions of wiped tables, in every scope. The
    /// running engine does it in turn with its remote writes; without one
    /// the saved bookkeeping is rewritten directly. A later start checks again.
    func forgetWipedData() async {
        if let engine {
            await engine.forgetWipedData()
            return
        }
        guard let store else { return }
        do { try CloudSyncEngine.forgetWipedData(in: store) } catch {
            logger.error("Forgetting wiped data in sync bookkeeping failed: \(error.localizedDescription)")
        }
    }

    /// The update reports where the store stands. Activation lets a waiting
    /// start go ahead.
    nonisolated static func reportMigrationStore(_ status: MigrationStoreStatus) {
        migrationStoreStatus.withLock { $0 = status }
    }

    /// Called by the update once the store is active (after `configure`).
    func migrationDidActivate() {
        Self.reportMigrationStore(.active)
        // A wipe that committed before a crash, or while sync was off.
        Task { await forgetWipedData() }
        guard engine == nil, defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled),
              phase == .waitingForUpdate || phase == .off else { return }
        enqueueTransition { controller in await controller.start() }
    }

    private func didBecomeActive() {
        if engine == nil, phase == .checkingAccount, defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled) {
            enqueueTransition { controller in await controller.start() }
        }
        guard engine != nil, let scope else { return }
        Task { await oldZoneMonitor.check(account: scope.userRecordName, trigger: .foreground) }
    }

    private func preferenceMayHaveChanged() {
        let enabled = defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled)
        guard enabled != observedPreference else { return }
        observedPreference = enabled
        enqueueTransition { controller in enabled ? await controller.start() : await controller.stop() }
    }

    private func accountMayHaveChanged() {
        guard engine == nil, defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled),
              phase == .signedOut || phase == .accountChanged || phase == .checkingAccount else { return }
        enqueueTransition { controller in await controller.start() }
    }

    private func enqueueTransition(_ work: @escaping @MainActor (CloudSyncController) async -> Void) {
        let previous = transition
        transition = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
    }

    func start() async {
        guard engine == nil, rehydration == nil, let store,
              defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled) else { return }
        let container = container
        guard (try? await container.accountStatus()) == .available,
              let user = try? await container.userRecordID() else {
            phase = .signedOut
            return
        }
        // The update's ownership decision for this account comes first: it
        // may seed the previous user (an owner, or the sentinel that makes
        // the account policy ask) before the policy reads it.
        switch await MigrationStartCheck.evaluate(
            gate: migration, account: user.recordName, defaults: defaults, lookup: cloud.lookup,
            accounts: cloud.accounts, handoffs: cloud.handoffs,
            userRows: { try MigrationStartCheck.holdsUserRows(store) }) {
        case .notActive:
            phase = .waitingForUpdate
            return
        case .rehydrate:
            // The engine does not start: its first fetch would fill the
            // store from the new zone before the old one was looked at.
            phase = .waitingForUpdate
            rehydrate(account: user.recordName)
            return
        case .notReady:
            phase = .checkingAccount
            scheduleOwnershipRetry()
            return
        case .needsConfirmation:
            // The scan gate probes the signed-in account: its history may
            // arrive once adopted, so this store no longer counts as imported.
            CloudImportStamps.invalidate(defaults)
            phase = .accountChanged
            return
        case .start:
            break
        }
        // The legacy store's unsent deletes stand as tombstones before the
        // first fetch, so a copy another device uploaded cannot bring one back.
        switch await LegacyDeleteIntent.establishIfDue(
            gate: migration, account: user.recordName, accounts: cloud.accounts, deleteIDs: cloud.deleteIDs,
            store: store) {
        case .retryLater(let reason):
            logger.error("Sync waits for the legacy deletes: \(reason, privacy: .public)")
            if reason == LegacyDeleteIntent.evidenceUnreadable {
                recordInReceipt { $0.status = .waiting; $0.waiting = .legacyDeleteEvidence }
            }
            phase = .checkingAccount
            // Backs off to every 15 minutes: an unreadable file is retried, never in a tight loop.
            scheduleOwnershipRetry()
            return
        case .unknown(let unknown):
            logger.error("Sync goes on without the legacy deletes: \(unknown.reason.rawValue, privacy: .public)")
        case .established, .notNeeded:
            break
        }
        if let unknown = migration?.loadCloudState().legacyDeletesUnknown {
            recordInReceipt { $0.legacyDeletesUnknown = unknown }
        }
        ownershipAttempts = 0
        // The engine may have been started meanwhile (the check awaited).
        guard self.engine == nil else { return }
        defaults.set(user.recordName, forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        let scope = SyncScope(userRecordName: user.recordName, zoneName: SyncRecordNaming.zoneName)
        let engine = CloudSyncEngine(
            store: store, database: container.privateCloudDatabase, scope: scope,
            tracksDivergence: handoffIsOpen
        ) { [weak self] report in
            Task { @MainActor in self?.receive(report, scope: scope) }
        }
        do {
            try await engine.start()
        } catch {
            logger.error("Starting iCloud sync failed: \(error.localizedDescription)")
            recordFailure(.fetch, message: String(describing: error), at: .now)
            return
        }
        self.engine = engine
        engineHasFetched = false
        self.scope = scope
        Self.syncsWithCloud.withLock { $0 = true }
        // A setup failure (no event tag) described the old container's open;
        // a started engine supersedes it.
        if defaults.string(forKey: CloudSyncDefaultsKeys.lastCloudKitErrorEventType) == nil {
            defaults.removeObject(forKey: CloudSyncDefaultsKeys.lastCloudKitError)
        }
        UIApplication.shared.registerForRemoteNotifications()
        phase = await engine.hasCompletedInitialFetch ? lastSyncedPhase() : .waitingForFirstSync
        hooks.engineStarted()
        syncDidStart(account: user.recordName)
    }

    func stop() async {
        guard let engine else {
            if phase != .zonePurged { phase = .off }
            return
        }
        self.engine = nil
        scope = nil
        handoffEvaluation?.cancel()
        Self.syncsWithCloud.withLock { $0 = false }
        await engine.stop()
        if phase != .zonePurged { phase = .off }
        hooks.engineStopped()
    }

    /// After `.accountChanged`, on the user's confirmation: make the
    /// signed-in account this store's account and start. Local rows are kept
    /// and uploaded to it; the previous account's bookkeeping stays apart.
    /// Its import stamps are dropped (`CloudImportStamps`): the new
    /// account's zone has never been fetched.
    func adoptCurrentAccount() async {
        guard let user = try? await container.userRecordID() else { return }
        CloudImportStamps.invalidate(defaults)
        defaults.set(user.recordName, forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        enqueueTransition { controller in
            await controller.stop()
            await controller.start()
        }
    }

    /// The engine stopped itself (account change, purge).
    private func engineEnded() {
        guard engine != nil else { return }
        engine = nil
        scope = nil
        handoffEvaluation?.cancel()
        Self.syncsWithCloud.withLock { $0 = false }
        hooks.engineStopped()
    }

    // MARK: - Push and background

    /// The silent-push path (`didReceiveRemoteNotification`). Returns whether
    /// the push was this container's and a fetch ran.
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo),
              notification.containerIdentifier == CloudSyncDefaultsKeys.cloudKitContainerIdentifier
        else { return false }
        // A push newer than the last completed fetch marks one as pending,
        // which defers one-shot latches exactly as before.
        CloudImportStamps.recordRemotePush(at: .now, defaults: defaults)
        if (notification as? CKDatabaseNotification)?.subscriptionID == LegacyCloudZone.subscriptionID,
           engine != nil, let scope {
            // The old app's subscription: an old-app device may have written.
            Task { await oldZoneMonitor.check(account: scope.userRecordName, trigger: .oldSubscriptionPush) }
        }
        guard let engine else { return false }
        do {
            try await engine.fetchNow()
            return true
        } catch {
            logger.error("Push-triggered fetch failed: \(error.localizedDescription)")
            return false
        }
    }

    /// For the existing background refresh task: fetch, then send. False
    /// when sync is off or either step failed.
    func performBackgroundSync() async -> Bool {
        guard let engine else { return false }
        do {
            try await engine.fetchNow()
            try await engine.sendNow()
            return true
        } catch {
            logger.error("Background sync failed: \(error.localizedDescription)")
            return false
        }
    }

    /// False while the store may still be hydrating from iCloud.
    func hasCompletedInitialFetch() async -> Bool {
        await engine?.hasCompletedInitialFetch ?? false
    }

    // MARK: - Reports

    private func receive(_ report: CloudSyncEngineReport, scope: SyncScope) {
        switch report {
        case .fetchStarted(let date):
            fetchStartedAt = date
            hooks.importStarted(date)
        case .fetchFinished(let started, let ended):
            fetchStartedAt = nil
            CloudImportStamps.recordImport(started: started, ended: ended, scope: scope, defaults: defaults)
            recordSuccess(.fetch, at: ended)
            hooks.importFinished(started, ended, true, nil)
            if self.scope == scope { engineHasFetched = true }
            checkMarkerOnce(scope: scope)
            evaluateHandoffIfDue()
        case .sent(let date):
            recordSuccess(.send, at: date)
            hooks.exportFinished(date, true, nil)
            evaluateHandoffIfDue()
        case .remoteChangesApplied(let entities):
            hooks.remoteChangesApplied(entities)
        case .signedOut:
            phase = .signedOut
            engineEnded()
            invalidateAccountBoundState()
        case .accountChanged:
            phase = .accountChanged
            CloudImportStamps.invalidate(defaults)
            engineEnded()
            invalidateAccountBoundState()
            // A switch back to the store's own account starts without asking.
            accountMayHaveChanged()
        case .zonePurged:
            phase = .zonePurged
            CloudImportStamps.invalidate(defaults)
            engineEnded()
            // Turning the switch off records the user's choice; the observer
            // then finds the engine already stopped.
            defaults.set(false, forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled)
        case .zoneReset:
            // The rebuilt zone has not been fetched yet.
            CloudImportStamps.invalidate(defaults)
            if self.scope == scope { engineHasFetched = false }
            markerLost(in: scope)
        case .quotaExceeded:
            phase = .quotaExceeded
            let message = CKError(.quotaExceeded).localizedDescription
            recordFailure(.send, message: message, at: .now)
            hooks.exportFinished(.now, false, CloudSyncFailure(description: message))
        case .oversized(let name, let bytes):
            oversizedRecordNames.insert(name)
            recordFailure(.send, message: "\(name) is too large to sync (\(bytes) bytes)", at: .now)
        case .requiresNewerApp(let name):
            recordsNeedingUpdate.insert(name)
        case .divergence(let total, let unresolved):
            recordDivergence(total: total, unresolved: unresolved)
        case .failed(let operation, let message, let at):
            recordFailure(operation, message: message, at: at)
            switch operation {
            case .fetch:
                hooks.importFinished(fetchStartedAt ?? at, at, false, CloudSyncFailure(description: message))
                fetchStartedAt = nil
            case .send:
                hooks.exportFinished(at, false, CloudSyncFailure(description: message))
            }
        case .deferred(let operation, let message, let at):
            let failure = CloudSyncFailure(description: message, isRetryable: true)
            switch operation {
            case .fetch:
                hooks.importFinished(fetchStartedAt ?? at, at, false, failure)
                fetchStartedAt = nil
            case .send:
                hooks.exportFinished(at, false, failure)
            }
        }
    }

    // MARK: - Update (ownership, handoff, old zone)

    /// Sync runs for `account`: baseline the old-zone monitor, tell the user
    /// once to update the other devices, and see whether a handoff is due.
    private func syncDidStart(account: String) {
        if let origin = migration?.cloudFacts?.origin, origin == .legacyStore || origin == .hydration {
            LegacyNoticeCenter.shared.raise(.otherDevices)
        }
        recordInReceipt { $0.status = .running; $0.waiting = nil }
        Task { await oldZoneMonitor.check(account: account, trigger: .syncStarted) }
        if let engine {
            Task { [weak self] in
                let counts = await engine.divergenceCounts
                guard counts.total > 0 else { return }
                self?.recordDivergence(total: counts.total, unresolved: counts.unresolved)
            }
            queueStandingDeletes(engine: engine, account: account)
        }
        evaluateHandoffIfDue()
    }

    /// The start's legacy-delete tombstones go out from every sync start
    /// until the handoff, whatever the old zone lists and whether or not the
    /// handoff is evaluated (a coverage gap skips it).
    private func queueStandingDeletes(engine: CloudSyncEngine, account: String) {
        guard let migration, let facts = migration.cloudFacts else { return }
        let state = migration.loadCloudState()
        let standing = Self.standing(state, account: account)
        guard !(state.handoff ?? facts.initialHandoff).isFinal, !standing.isEmpty else { return }
        Task { _ = try? await engine.tombstoneLegacyDeletes(standing) }
    }

    /// Whether the update's handoff is still open (divergences count).
    private var handoffIsOpen: Bool {
        guard let migration, let facts = migration.cloudFacts else { return false }
        return !(migration.loadCloudState().handoff ?? facts.initialHandoff).isFinal
    }

    /// The one look in iCloud for a store that activated empty without an
    /// account; sync starts once it is settled.
    private func rehydrate(account: String) {
        guard rehydration == nil, let migration else { return }
        recordInReceipt { $0.emptyStoreRecheck = .looking }
        rehydration = Task { [weak self] in
            let result = await migration.rehydrateEmptyStore(account: account)
            guard let self else { return }
            // An answer about another account settles nothing for this one.
            let current = try? await self.cloud.accounts.currentUserRecordName()
            self.rehydration = nil
            switch result {
            case .hydrated:
                self.recordEmptyStoreRecheck(.hydrated)
                self.enqueueTransition { controller in await controller.start() }
            case .notNeeded(let outcome):
                if current == account { self.recordEmptyStoreRecheck(outcome) }
                self.enqueueTransition { controller in await controller.start() }
            case .retryLater:
                self.phase = .checkingAccount
                self.scheduleOwnershipRetry()
            }
        }
    }

    private func recordEmptyStoreRecheck(_ outcome: MigrationCloudState.EmptyStoreRecheck.Outcome) {
        if let migration, migration.cloudFacts != nil {
            var state = migration.loadCloudState()
            state.emptyStoreRecheck = .init(outcome: outcome, at: .now)
            do { try migration.saveCloudState(state) } catch {
                logger.error("Saving the empty-store check failed: \(error.localizedDescription)")
            }
        }
        let recorded = MigrationReceipt.SyncSummary.EmptyStoreRecheck(rawValue: outcome.rawValue)
        recordInReceipt { $0.emptyStoreRecheck = recorded }
    }

    /// Migrated rows iCloud replaced: recorded for the update (legacy files
    /// stay while any is unresolved), the receipt and the notice.
    private func recordDivergence(total: Int, unresolved: Int) {
        if let migration, migration.cloudFacts != nil {
            var state = migration.loadCloudState()
            let resolvedAt = unresolved == 0 ? (state.divergence?.resolvedAt ?? .now) : nil
            let divergence = MigrationCloudState.Divergence(total: total, unresolved: unresolved, resolvedAt: resolvedAt)
            if state.divergence != divergence {
                state.divergence = divergence
                do { try migration.saveCloudState(state) } catch {
                    logger.error("Saving the divergence state failed: \(error.localizedDescription)")
                }
            }
        }
        recordInReceipt {
            $0.divergedCount = total
            $0.divergedUnresolved = unresolved
        }
        if unresolved > 0 {
            // A new divergence, or a week later, shows it again: dismissing
            // never resolves it.
            LegacyNoticeCenter.shared.raise(.iCloudVersionsDiffer, occurrence: Self.divergenceOccurrence(total: total))
        } else {
            LegacyNoticeCenter.shared.withdraw(.iCloudVersionsDiffer)
        }
    }

    nonisolated static func divergenceOccurrence(total: Int, now: Date = .now) -> String {
        let week = Calendar(identifier: .iso8601).dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
        return "\(total)@\(week.yearForWeekOfYear ?? 0)-\(week.weekOfYear ?? 0)"
    }

    /// The user chose the iCloud versions for every divergence so far: they
    /// no longer hold the handoff back. The replaced values stay kept.
    /// Delete All Data's retirement overrode a divergence
    /// (`LaunchCoordinator.wipeResolvedDivergence`): the engine handles the
    /// wipe (it resolves the divergences from before it) and its counts are
    /// recorded, so one recorded after the wipe stays unresolved.
    func wipeOverrodeDivergence() async {
        guard let engine else { return }
        await engine.forgetWipedData()
        let counts = await engine.divergenceCounts
        recordDivergence(total: counts.total, unresolved: counts.unresolved)
        gapCheckedThisLaunch = false
        evaluateHandoffIfDue()
    }

    func useICloudVersions() async {
        guard let engine else { return }
        await engine.acknowledgeDivergences()
        let counts = await engine.divergenceCounts
        recordDivergence(total: counts.total, unresolved: counts.unresolved)
        gapCheckedThisLaunch = false
        evaluateHandoffIfDue()
    }

    private func scheduleOwnershipRetry() {
        ownershipRetry?.cancel()
        ownershipAttempts += 1
        let delay = MigrationStartCheck.retryDelay(attempt: ownershipAttempts)
        ownershipRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.engine == nil, self.phase == .checkingAccount else { return }
            self.enqueueTransition { controller in await controller.start() }
        }
    }

    /// Another account (or none): state bound to the previous account goes.
    /// An ownership decision no start has used is made again for the new
    /// account; the old-zone baseline and its banner belong to the old one.
    private func invalidateAccountBoundState() {
        handoffEvaluation?.cancel()
        let accounts = cloud.accounts
        Task { [weak self] in
            let account = try? await accounts.currentUserRecordName()
            guard let self else { return }
            if let migration = self.migration, migration.cloudFacts != nil {
                var state = migration.loadCloudState()
                let lastUser = self.defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
                let kept = AccountOwnership.invalidated(state.ownership, newAccount: account, lastSyncedUser: lastUser)
                if kept != state.ownership {
                    state.ownership = kept
                    try? migration.saveCloudState(state)
                }
            }
            if self.oldZoneMonitor.baseline?.accountRecordName != account { self.oldZoneMonitor.accountChanged() }
        }
    }

    /// The done handoff's marker went missing in `scope`'s zone (a zone
    /// reset deleted every record of it): it is saved again once the
    /// rebuilt zone holds this device's rows (`resaveMarkerIfDue`).
    private func markerLost(in scope: SyncScope) {
        guard let migration, migration.cloudFacts != nil,
              let state = MigrationHandoff.markerLost(migration.loadCloudState(), account: scope.userRecordName)
        else { return }
        do {
            try migration.saveCloudState(state)
        } catch {
            logger.error("Recording the lost handoff marker failed: \(error.localizedDescription)")
        }
    }

    /// Once per launch, after its first completed fetch (a zone deleted or
    /// reset while the device was away is handled by then, so readiness no
    /// longer counts the lost zone's acknowledgements), a done handoff looks
    /// for its marker: a loss whose record did not survive (a crash, a failed
    /// save) is noticed here.
    private func checkMarkerOnce(scope: SyncScope) {
        guard !markerCheckedThisLaunch, let migration, migration.cloudFacts != nil,
              migration.loadCloudState().doneHandoffAccount == scope.userRecordName else { return }
        markerCheckedThisLaunch = true
        let handoffs = cloud.handoffs
        Task { [weak self] in
            guard await handoffs.markerPresence() == .absent else { return }
            guard let self, self.scope == scope else { return }
            self.markerLost(in: scope)
            self.evaluateHandoffIfDue()
        }
    }

    private func resaveMarkerIfDue(
        _ repair: MigrationCloudState.MarkerRepair, facts: MigrationCloudFacts, engine: CloudSyncEngine, scope: SyncScope
    ) {
        let evaluator = MigrationHandoffEvaluator(
            accounts: cloud.accounts, oldZone: cloud.oldZone, store: cloud.handoffs, deleteIDs: cloud.deleteIDs)
        let account = scope.userRecordName
        let accounts = cloud.accounts
        handoffEvaluation = Task { [weak self] in
            defer { self?.handoffEvaluation = nil }
            guard (try? await accounts.currentUserRecordName()) == account,
                  let readiness = try? await engine.handoffReadiness(), readiness.isReady else { return }
            // Everything the save rests on, checked after the last await: a
            // zone reset meanwhile raised the repair or voided the fetch.
            guard !Task.isCancelled, let self, self.scope == scope, self.engine === engine, self.engineHasFetched,
                  let migration = self.migration, migration.loadCloudState().markerRepair == repair else { return }
            guard await evaluator.resaveMarker(rowCount: readiness.rowCount, completedAt: .now, runID: facts.runID)
            else { return }
            guard !Task.isCancelled, self.scope == scope,
                  let state = MigrationHandoff.markerRepaired(migration.loadCloudState(), repair) else { return }
            do {
                try migration.saveCloudState(state)
            } catch {
                self.logger.error("Saving the handoff state failed: \(error.localizedDescription)")
            }
        }
    }

    /// After a completed fetch or send while the handoff is open: one
    /// evaluation at a time; a coverage gap once per launch.
    private func evaluateHandoffIfDue() {
        guard handoffEvaluation == nil, let migration, let facts = migration.cloudFacts,
              let engine, let scope else { return }
        let state = migration.loadCloudState()
        let handoff = state.handoff ?? facts.initialHandoff
        if let repair = state.markerRepair, repair.account == scope.userRecordName,
           state.doneHandoffAccount == repair.account {
            // Only once this engine fetched: before, its readiness may rest
            // on a zone that was reset while the device was away.
            if engineHasFetched { resaveMarkerIfDue(repair, facts: facts, engine: engine, scope: scope) }
            return
        }
        guard !handoff.isFinal else { return }
        if case .coverageGap = handoff, gapCheckedThisLaunch { return }
        // Ownership and source first: the readiness scan reads every row.
        if let blocked = MigrationHandoffEvaluator.precondition(
            facts: facts, ownership: state.ownership, account: scope.userRecordName) {
            if blocked == .notApplicable { apply(blocked, account: scope.userRecordName) }
            return
        }
        let evaluator = MigrationHandoffEvaluator(
            accounts: cloud.accounts, oldZone: cloud.oldZone, store: cloud.handoffs, deleteIDs: cloud.deleteIDs)
        handoffEvaluation = Task { [weak self] in
            defer { self?.handoffEvaluation = nil }
            let outcome = await evaluator.evaluate(
                facts: facts, ownership: state.ownership, account: scope.userRecordName,
                keptProof: state.keptTableProof, standing: Self.standing(state, account: scope.userRecordName),
                readiness: { try await engine.handoffReadiness() },
                tombstones: { keys in
                    let status = try await engine.tombstoneLegacyDeletes(keys)
                    let standing = status.acknowledged + status.pending
                    _ = try? MigrationReceiptStore.shared.update { $0.sync.legacyDeleteTombstones = standing }
                    return status
                })
            guard !Task.isCancelled, let self, self.scope == scope else { return }
            self.apply(outcome, account: scope.userRecordName)
        }
    }

    /// The tombstones `account`'s start stands for: the recorded ones, and
    /// those still journalled (replayed when the deletes are unknowable).
    nonisolated static func standing(_ state: MigrationCloudState, account: String) -> [SyncRowKey] {
        var keys = state.legacyDeletes.flatMap { $0.account == account ? $0.standing : nil } ?? []
        let journalled = state.legacyDeleteJournal?[account] ?? []
        keys += journalled.filter { !keys.contains($0) }
        return keys
    }

    private func apply(_ outcome: MigrationHandoffEvaluator.Outcome, account: String) {
        guard let migration else { return }
        var state = migration.loadCloudState()
        switch outcome {
        case .wrote(let at):
            state.handoff = .done(at: at)
            state.handoffAccount = account
            recordInReceipt { $0.handoff = .done; $0.coverageGapCount = nil }
        case .gap(let gap):
            gapCheckedThisLaunch = true
            state.handoff = .coverageGap(gap.total)
            logger.info("Migration handoff withheld: \(gap.total, privacy: .public) old-zone record(s) not proven.")
            recordInReceipt { $0.handoff = .coverageGap; $0.coverageGapCount = gap.total }
        case .notApplicable:
            state.handoff = .notApplicable
            recordInReceipt { $0.handoff = .notApplicable }
        case .waiting, .failed:
            return
        }
        do {
            try migration.saveCloudState(state)
        } catch {
            logger.error("Saving the handoff state failed: \(error.localizedDescription)")
        }
    }

    private func recordInReceipt(_ body: @escaping @Sendable (inout MigrationReceipt.SyncSummary) -> Void) {
        Task.detached(priority: .utility) {
            _ = try? MigrationReceiptStore.shared.update { body(&$0.sync) }
        }
    }

    private func lastSyncedPhase() -> Phase {
        let seconds = defaults.double(forKey: CloudSyncDefaultsKeys.lastSuccessfulCloudSyncAt)
        return seconds > 0 ? .synced(Date(timeIntervalSinceReferenceDate: seconds)) : .waitingForFirstSync
    }

    private static func tag(_ operation: CloudSyncOperation) -> String {
        operation == .fetch ? "import" : "export"
    }

    /// Stamps "Last synced" and clears only a failure the same operation
    /// recorded, as the mirroring diagnostic did.
    private func recordSuccess(_ operation: CloudSyncOperation, at date: Date) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: CloudSyncDefaultsKeys.lastSuccessfulCloudSyncAt)
        if phase != .quotaExceeded || operation == .send { phase = .synced(date) }
        guard defaults.string(forKey: CloudSyncDefaultsKeys.lastCloudKitErrorEventType) == Self.tag(operation)
        else { return }
        defaults.removeObject(forKey: CloudSyncDefaultsKeys.lastCloudKitError)
        defaults.removeObject(forKey: CloudSyncDefaultsKeys.lastCloudKitErrorEventType)
    }

    private func recordFailure(_ operation: CloudSyncOperation, message: String, at date: Date) {
        let timestampText = ISO8601DateFormatter().string(from: date)
        let text = switch operation {
        case .fetch:
            String(
                localized: "settings.icloud.sync-error.import",
                defaultValue: "iCloud import failed at \(timestampText): \(message)",
                comment: "Settings iCloud diagnostic for a failed asynchronous import; arguments are timestamp and error detail.")
        case .send:
            String(
                localized: "settings.icloud.sync-error.export",
                defaultValue: "iCloud export failed at \(timestampText): \(message)",
                comment: "Settings iCloud diagnostic for a failed asynchronous export; arguments are timestamp and error detail.")
        }
        defaults.set(text, forKey: CloudSyncDefaultsKeys.lastCloudKitError)
        defaults.set(Self.tag(operation), forKey: CloudSyncDefaultsKeys.lastCloudKitErrorEventType)
    }
}

// MARK: - Update services

/// The CloudKit reads the update's sync work uses; fakes in tests.
nonisolated struct CloudMigrationServices: Sendable {
    var accounts: any CloudAccountReading
    var oldZone: any OldZoneChangeSource
    var lookup: any OldZoneRecordLookup
    var handoffs: any MigrationHandoffStore
    var deleteIDs: any LegacyRecordIDResolving

    static var live: CloudMigrationServices {
        CloudMigrationServices(
            accounts: CloudKitAccountReader(), oldZone: CloudKitOldZoneSource(),
            lookup: CloudKitOldZoneRecordLookup(), handoffs: CloudKitHandoffStore(),
            deleteIDs: CloudKitLegacyRecordIDResolver())
    }
}

/// Whether the engine may start for an account, given the update: the store
/// must be active, and the store's ownership decision (made here on first
/// need, for that account) must authorize it. Seeds the previous-user value
/// the account policy then reads.
@MainActor
enum MigrationStartCheck {
    enum Decision: Sendable, Equatable {
        /// No update gate, or the store is not active: never start.
        case notActive
        /// No usable ownership decision (the check failed): retry later.
        case notReady
        case needsConfirmation
        case start
        /// The store activated empty without an account and still holds no
        /// user rows: the update looks in this account's old zone first
        /// (`MigrationSyncGate.rehydrateEmptyStore`); the engine waits.
        case rehydrate
    }

    /// `accounts` is read again after the lookups: they ran against
    /// whichever account was signed in, so a switch meanwhile proves nothing.
    static func evaluate(
        gate: (any MigrationSyncGate)?, account: String, defaults: UserDefaults,
        lookup: some OldZoneRecordLookup, accounts: any CloudAccountReading,
        handoffs: any MigrationHandoffStore, userRows: () throws -> Bool, now: Date = .now
    ) async -> Decision {
        guard let gate, let facts = gate.cloudFacts else { return .notActive }
        var state = gate.loadCloudState()
        if facts.mayHoldUnseenICloudData, state.ownership == nil, state.emptyStoreRecheck == nil {
            // First start with an account for a store that never looked in
            // iCloud: look once, unless a handoff says the data is in the new
            // zone already or the store has rows of its own by now.
            let outcome: MigrationCloudState.EmptyStoreRecheck.Outcome
            switch await handoffs.markerPresence() {
            case .unknown: return .notReady
            case .present: outcome = .handoffExists
            case .absent:
                guard let holdsRows = try? userRows() else { return .notReady }
                outcome = .userRowsPresent
                if !holdsRows {
                    guard gate.cloudFacts != nil else { return .notActive }
                    guard (try? await accounts.currentUserRecordName()) == account else { return .notReady }
                    return .rehydrate
                }
            }
            guard gate.cloudFacts != nil else { return .notActive }
            guard (try? await accounts.currentUserRecordName()) == account else { return .notReady }
            state = gate.loadCloudState()
            state.emptyStoreRecheck = .init(outcome: outcome, at: now)
            do { try gate.saveCloudState(state) } catch { return .notReady }
            let recorded = MigrationReceipt.SyncSummary.EmptyStoreRecheck(rawValue: outcome.rawValue)
            Task.detached(priority: .utility) {
                _ = try? MigrationReceiptStore.shared.update { $0.sync.emptyStoreRecheck = recorded }
            }
        }
        let key = CloudSyncDefaultsKeys.lastSyncedUserRecordName
        if AccountOwnership.needsDecision(
            state.ownership, account: account, lastSyncedUser: defaults.string(forKey: key)) {
            var record = await AccountOwnership.decide(
                source: facts.ownershipSource, account: account, lookup: lookup, now: now)
            if record.state == .unknown, facts.origin == .legacyStore, case .records? = facts.evidence {
                // The evidence file is gone: a wipe's retirement keeps the
                // sample in state.json before it removes the file, so read
                // now, after the file failed, it is there if it ever will be.
                let saved: MigrationCloudState
                do { saved = try gate.reloadCloudState() } catch { return .notReady }
                if let sample = saved.ownershipSample {
                    record = await AccountOwnership.decide(
                        source: facts.ownershipSource, account: account, lookup: lookup, keptSample: sample, now: now)
                }
            }
            // The decision awaited the network: the store must still be
            // active and the account the one the lookups were for.
            guard gate.cloudFacts != nil else { return .notActive }
            guard (try? await accounts.currentUserRecordName()) == account else { return .notReady }
            state = gate.loadCloudState()
            state.ownership = record
            if state.handoff == nil { state.handoff = facts.initialHandoff }
            do {
                try gate.saveCloudState(state)
            } catch {
                // An unrecorded decision authorizes nothing.
                return .notReady
            }
            let ownership = MigrationReceipt.SyncSummary.Ownership(rawValue: record.state.rawValue)
            let handoff = state.handoff
            Task.detached(priority: .utility) {
                _ = try? MigrationReceiptStore.shared.update { receipt in
                    receipt.sync.ownership = ownership
                    if receipt.sync.handoff == nil { receipt.sync.handoff = handoff.map(Self.receiptHandoff) }
                }
            }
        }
        guard let record = state.ownership else { return .notReady }
        var lastUser = defaults.string(forKey: key)
        if let seed = AccountOwnership.seededLastUser(for: record, account: account, lastSyncedUser: lastUser) {
            defaults.set(seed, forKey: key)
            lastUser = seed
        }
        switch AccountOwnership.authorize(record, account: account, lastSyncedUser: lastUser) {
        case .start: return .start
        case .needsConfirmation: return .needsConfirmation
        case .notReady: return .notReady
        }
    }

    /// Whether the store holds any synced user row (the per-device photo
    /// import state does not count).
    nonisolated static func holdsUserRows(_ store: any SyncStore) throws -> Bool {
        for entity in SyncRecordNaming.applyOrder
        where SyncRecordNaming.descriptor(for: entity)?.identity != .singleton {
            if try !store.rows(of: entity, after: nil, limit: 1).isEmpty { return true }
        }
        return false
    }

    nonisolated static func receiptHandoff(_ state: MigrationHandoff.State) -> MigrationReceipt.SyncSummary.Handoff {
        switch state {
        case .notApplicable: .notApplicable
        case .pending: .pending
        case .coverageGap: .coverageGap
        case .done: .done
        }
    }

    /// Wait before ownership attempt `attempt` (1-based): 1, 5, then 15 minutes.
    nonisolated static func retryDelay(attempt: Int) -> Duration {
        switch attempt {
        case ...1: .seconds(60)
        case 2: .seconds(300)
        default: .seconds(900)
        }
    }
}
