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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var container: CKContainer {
        CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
    }

    // MARK: - Lifecycle

    /// Call once at launch, before any push or background task can arrive.
    func configure(store: any SyncStore, hooks: Hooks) {
        self.store = store
        self.hooks = hooks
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
            MainActor.assumeIsolated { self?.accountMayHaveChanged() }
        })
        preferenceMayHaveChanged()
    }

    private func preferenceMayHaveChanged() {
        let enabled = defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled)
        guard enabled != observedPreference else { return }
        observedPreference = enabled
        enqueueTransition { controller in enabled ? await controller.start() : await controller.stop() }
    }

    private func accountMayHaveChanged() {
        guard engine == nil, defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled),
              phase == .signedOut || phase == .accountChanged else { return }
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
        guard engine == nil, let store,
              defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled) else { return }
        let container = container
        guard (try? await container.accountStatus()) == .available,
              let user = try? await container.userRecordID() else {
            phase = .signedOut
            return
        }
        let lastUser = defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        guard CloudSyncAccountPolicy.decide(currentUser: user.recordName, lastSyncedUser: lastUser) == .start else {
            // The scan gate probes the signed-in account: its history may
            // arrive once adopted, so this store no longer counts as imported.
            CloudImportStamps.invalidate(defaults)
            phase = .accountChanged
            return
        }
        defaults.set(user.recordName, forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        let scope = SyncScope(userRecordName: user.recordName, zoneName: SyncRecordNaming.zoneName)
        let engine = CloudSyncEngine(
            store: store, database: container.privateCloudDatabase, scope: scope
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
        Self.syncsWithCloud.withLock { $0 = true }
        // A setup failure (no event tag) described the old container's open;
        // a started engine supersedes it.
        if defaults.string(forKey: CloudSyncDefaultsKeys.lastCloudKitErrorEventType) == nil {
            defaults.removeObject(forKey: CloudSyncDefaultsKeys.lastCloudKitError)
        }
        UIApplication.shared.registerForRemoteNotifications()
        phase = await engine.hasCompletedInitialFetch ? lastSyncedPhase() : .waitingForFirstSync
        hooks.engineStarted()
    }

    func stop() async {
        guard let engine else {
            if phase != .zonePurged { phase = .off }
            return
        }
        self.engine = nil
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
        case .sent(let date):
            recordSuccess(.send, at: date)
            hooks.exportFinished(date, true, nil)
        case .remoteChangesApplied(let entities):
            hooks.remoteChangesApplied(entities)
        case .signedOut:
            phase = .signedOut
            engineEnded()
        case .accountChanged:
            phase = .accountChanged
            CloudImportStamps.invalidate(defaults)
            engineEnded()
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
