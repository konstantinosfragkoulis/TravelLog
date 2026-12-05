//
//  DataWipe.swift
//  TravelLog
//
//  The "Delete All Data" store wipe as a result-returning service: a
//  partially failed wipe must never be presented as success.
//
//  The declared type lists below are the wipe's CONTRACT, pinned by
//  `DataWipeTests`: every entity in the current schema must appear in
//  exactly one of them, so a future schema bump that adds an entity
//  without deciding its wipe fate fails the suite instead of silently
//  surviving "Delete Everything".
//

import Foundation
import os.log
import UserNotifications

enum DataWipe {

    private static let logger = Logger(
        subsystem: "com.travellog.app", category: "DataWipe")

    /// The `@Model` types "Delete All Data" erases, in deletion order.
    /// Why each type is wiped:
    /// - `HiddenPhoto`/`PinnedPhoto`: no inverse on Trip, so SwiftData can't
    ///   cascade — wiped explicitly as subordinate photo metadata.
    /// - `PhotoImportState`: a stale completed/failed banner must not linger
    ///   over data that no longer exists, and a still-running background
    ///   import stops cleanly via its own `fetchState()==nil` guard.
    /// - `YearWrapped`/`PlannedTrip`: annual memories / upcoming cards of the
    ///   trips just deleted — stale by construction; both regrow from source
    ///   (calendar, next December's data).
    /// - `HomeAreaOverride`: derived FROM the erased travel history;
    ///   surviving rows would silently reshape whatever is imported next.
    /// - `Visit`: raw travel evidence, so rows are wiped.
    /// - `TripTitleVariant`: derived from an erased trip title. It is listed
    ///   explicitly even though the Trip relationship cascades, so schema
    ///   accounting and partial-store edge cases cannot let translated title
    ///   history survive a user-requested wipe.
    nonisolated static var wipedModelTypes: [any PersistentModel.Type] { [
        TripTitleVariant.self,
        Trip.self,
        Stay.self,
        LocationPing.self,
        HexVisit.self,
        HiddenPhoto.self,
        PinnedPhoto.self,
        PhotoImportState.self,
        YearWrapped.self,
        PlannedTrip.self,
        HomeAreaOverride.self,
        Visit.self,
    ] }

    /// Entities that deliberately SURVIVE the wipe: the user's own setup,
    /// not travel history. A temporary home is one of the user's homes; an
    /// active one wiped mid-stay would silently start a giant trip. Removed
    /// ones survive too, so a backup or another device cannot bring them back.
    nonisolated static let survivingEntityNames: Set<String> = [
        "Home", "RoutinePlace", "TemporaryHome",
    ]

    /// Executes the store wipe on the container's main context (the
    /// `performMerge` shape — static, no view state). Also clears the
    /// store-derived side state that would poison the next store: the
    /// home-area healing fingerprint + coverage snapshot (they describe the
    /// old store; the first heal against the new one must start honest), the
    /// dissolve review queue (its records point at stays that no longer exist
    /// — restoration is impossible by construction). The Visit and live
    /// acceptance floors advance together after a successful commit so
    /// pre-wipe callbacks, buffered fixes and failed-save retries are rejected.
    /// The temporary-home acknowledgements are cleared after the commit too:
    /// they schedule work about the old store, so a failure to clear them
    /// only replays a unit and is logged, not reported.
    /// The app's notifications go too, pending and delivered (country names,
    /// days away, the recap reminder), with the travel-notification state and
    /// recap latches and the dismissals that name deleted trips and stays.
    /// Alert preferences stay. Synced favourites also stay, since they are
    /// shared with devices that were not wiped.
    /// The Calendar thin-history probe state goes; the calendar selection
    /// (the user's consent scope) stays.
    ///
    /// The wipe receipt (`store_meta.wipe_receipt`, a new id per wipe) is
    /// written in the same transaction as the deletions. Only a committed
    /// receipt retires the one-time update's files (the legacy store
    /// families, the run folders with the pre-update backup, the update
    /// receipt): a rollback or a crash before the commit leaves none, and a
    /// crash after it leaves the retirement to the next launch
    /// (`WipeRetirement`).
    ///
    /// Returns `false` when any delete or the final save failed — the caller
    /// must surface that instead of reporting success. The dissolve queue is
    /// cleared only after the store commit: clearing it before a failed,
    /// rolled-back wipe would destroy recovery records for trips that remain.
    /// A post-commit queue failure falls back to removing the queue file
    /// directly. If personal queue data still remains, or a staged copy, an
    /// Inbox copy or the shared-trip ledger, the result is `false` even
    /// though the store deletion itself committed. The post-commit
    /// callback runs before that cleanup and never on rollback. Callers run
    /// this inside a `PipelineGate` unit; it never takes the gate itself.
    ///
    /// Everything it does outside `container` and `defaults` goes through
    /// `sideEffects`. Left nil, the application's own container gets
    /// `.application` and any other container `.isolated`, so a fixture wipe
    /// never reaches this device's files, notifications or broadcasts.
    @MainActor
    static func execute(
        container: ModelContainer,
        defaults: UserDefaults = .standard,
        sideEffects: SideEffects? = nil,
        beforeCommit: () throws -> Void = {},
        afterCommit: @MainActor () -> Void = {}
    ) -> Bool {
        let effects = sideEffects ?? .resolved(for: container)
        let modelContext = container.mainContext
        // Rollback is context-wide; preserve earlier pending edits first.
        guard preserveUnrelatedPendingEdits(in: modelContext) else { return false }
        // Durable before anything is deleted: if the app ends between the
        // commit and the revocation below, the next launch finishes it before
        // the Stats snapshot can show deleted totals. A rollback revokes too;
        // the snapshot is only a cache.
        effects.beginSnapshotRevocation()
        let receipt: WipeReceipt
        do {
            // Stage row-wise context deletions and commit once. The bulk
            // `delete(model:)` API bypasses rollback; registered row deletes
            // remain pending and are fully discarded if any step fails.
            for type in wipedModelTypes {
                try deleteAll(type, in: modelContext)
            }
            // Stamped as late as possible: the launch raises the acceptance
            // floors to it if the app ends before they are set below.
            receipt = WipeReceipt(
                // Unreadable: the defaults copy, kept at least the store's; it
                // is lower only after defaults were lost, which can only hold
                // a replay back.
                uncheckedLaunches: (try? uncheckedLaunches(container: container, defaults: defaults))
                    ?? defaults.integer(forKey: uncheckedLaunchesKey),
                inboxFiles: effects.inboxFileNumbers())
            modelContext.stageMetaWrite(key: WipeReceipt.metaKey, value: receipt.sqlValue)
            try beforeCommit()
            try modelContext.save()
        } catch {
            modelContext.rollback()
            effects.finishSnapshotRevocation()
            return false
        }
        effects.finishSnapshotRevocation()
        // Only a commit revokes the map: a rolled-back wipe deleted nothing,
        // and a later cleanup failure does not undo the deletion.
        effects.revokeMapSnapshot()
        effects.forgetWipedSyncData()
        afterCommit()
        return finishCommittedWipe(receipt, container: container, defaults: defaults, effects: effects, replaying: false)
    }

    /// The wipe's cleanup after its commit: device state outside the store
    /// that names the erased history. `execute` runs it right after the
    /// commit; a launch replays it (`finishInterruptedCleanup`) when the app
    /// ended before it ran through. Every step is idempotent. It records the
    /// receipt (`recordCleanupFinished`) once it ran through, failures included:
    /// a replay is owed only for a cleanup that never finished running, never
    /// to retry a failed step later, when it would erase state the user built
    /// after the wipe.
    @MainActor
    static func finishCommittedWipe(
        _ receipt: WipeReceipt,
        container: ModelContainer,
        defaults: UserDefaults,
        effects: SideEffects,
        replaying: Bool
    ) -> Bool {
        if replaying {
            // The receipt's time: a later floor stays.
            raiseAcceptanceFloors(to: receipt.committedAt, defaults: defaults)
        } else {
            // One committed instant for both floors: late Visit callbacks and
            // buffered or retried live fixes from before the wipe are rejected.
            let committedAt = Date.now
            defaults.set(committedAt, forKey: VisitRecorder.acceptanceFloorKey)
            defaults.set(committedAt, forKey: PingRecorder.liveAcceptanceFloorKey)
        }
        defaults.removeObject(forKey: HomeAreaHealing.fingerprintKey)
        defaults.removeObject(forKey: HomeAreaHealing.coverageKey)
        defaults.removeObject(forKey: HomeAreaHealing.coverageStampedAtKey)
        defaults.removeObject(forKey: AppDelegate.postImportHistoryTokenKey)
        // These observe rows the wipe just deleted.
        defaults.removeObject(forKey: PlacesDeduplicator.homeAliasesKey)
        defaults.removeObject(forKey: CoverageReconciliationQueue.pendingKey)
        defaults.removeObject(forKey: CoverageReconciliationQueue.removalHintsKey)
        defaults.removeObject(forKey: CoverageReconciliationQueue.temporaryHomeStatusKey)
        effects.postCoverageStatusChange()
        do {
            try effects.clearTemporaryHomeAcknowledgements()
        } catch {
            logger.error("Delete All Data could not clear the temporary-home acknowledgements: \(error.localizedDescription)")
        }
        // The retired temporary-home coverage trail, still on devices that ran it.
        defaults.removeObject(forKey: "temporaryHomeCoverageTrail_v1")
        // The retired title failure budgets, keyed by trip ids and input digests.
        defaults.removeObject(forKey: "failedLocalizedTripTitleKeys_v2")
        defaults.removeObject(forKey: "failedLocalizedTripTitleKeys_v1")
        defaults.removeObject(forKey: "failedTitleInputKeys_v2")
        defaults.removeObject(forKey: "failedTitleTripIDs_v1")
        defaults.removeObject(forKey: TripDeduplicator.firstObservedGhostsKey)
        defaults.removeObject(forKey: PhotoAnnotationDeduplicator.firstObservedOrphansKey)
        defaults.removeObject(forKey: PhotoImportPingDeduplicator.orphanPingFirstObservedKey)
        defaults.removeObject(forKey: PhotoImportService.phantomHexCellsKey)
        // Carry aliases and hidden-photo lineage name deleted trips; a stale
        // one must not re-key a favourite or photo row restored later under
        // the old UUID.
        defaults.removeObject(forKey: TripDeduplicator.carriedFavouritesKey)
        defaults.removeObject(forKey: PhotoLineageStore.defaultsKey)
        defaults.removeObject(forKey: PhotoLineageStore.splitDefaultsKey)
        defaults.removeObject(forKey: PhotoLineageStore.detachedMembersKey)
        defaults.removeObject(forKey: TripClassifier.sparedTripsKey)
        // Notifications name countries and days away; the dedup state and the
        // recap latches describe the erased history. A live add still in
        // flight at this instant can land afterwards; it is not awaited, so a
        // slow notification daemon never delays saving raw location batches.
        effects.removeAllNotifications()
        NotificationService.clearTravelState(defaults: defaults)
        YearWrappedGenerator.clearScheduledNotificationFlags(defaults: defaults)
        // Dismissals keyed by deleted trips, stays and import sessions.
        defaults.removeObject(forKey: FlightCandidateDismissals.defaultsKey)
        defaults.removeObject(forKey: FlightTimeOverrides.defaultsKey)
        defaults.removeObject(forKey: FlightStops.defaultsKey)
        defaults.removeObject(forKey: FlightRouteOverrides.defaultsKey)
        defaults.removeObject(forKey: TemporaryHomeSuggestion.dismissalsKey)
        defaults.removeObject(forKey: TemporaryHomeCards.endHintDismissalsKey)
        defaults.removeObject(forKey: TripGapAnswers.confirmedKey)
        // RootView's photo-import banner dismissal (its `@AppStorage` key).
        defaults.removeObject(forKey: "photoImportBannerDismissedSessionKey")
        // The live jump filter's anchor is this device's last accepted fix.
        defaults.removeObject(forKey: PingRecorder.jumpStateKey)
        // The Calendar thin-history probe copied an account name; Delete
        // Calendar Data clears the same state. The calendar selection stays.
        CalendarEnricher.clearThinHistoryProbeState(in: defaults)
        var postCommitCleanupSucceeded = true
        // The update's files (legacy store, run folders, pre-update backup,
        // update receipt) go with the history they hold. An unresolved iCloud
        // divergence would keep them; this explicit wipe resolves it. A
        // launch retires on its own (`WipeRetirement`), so a replay doesn't.
        if !replaying {
            let retirement = effects.retireUpdateFiles(receipt)
            if case .retired(_, overrodeDivergence: true) = retirement {
                effects.resolveDivergences()
            }
            if !retirement.isSettled {
                logger.error("Delete All Data committed, but the update's files are not retired yet (\(String(describing: retirement), privacy: .public)).")
                postCommitCleanupSucceeded = false
            }
        }
        // Staged backups, shares and diagnostics hold the erased history, so
        // may a received file the system copied into the Inbox, and the
        // shared-trip ledger names rows the wipe deleted. One left behind
        // fails the wipe; the cleanups below still run.
        // A replay removes only the Inbox copies the wipe saw before its
        // commit: the system may have launched the app to open a new one.
        if replaying, receipt.inboxFiles == nil {
            // The wipe could not list them: any copy still there stays (it may
            // be new), and the cleanup is not reported clear.
            logger.error("The replayed wipe cleanup has no list of the Inbox copies it may remove.")
            postCommitCleanupSucceeded = false
        }
        if !effects.removePrivateFiles(replaying ? Set(receipt.inboxFiles ?? []) : nil) {
            logger.error("Delete All Data committed, but a staged copy, Inbox copy or the shared-trip ledger remains on disk.")
            postCommitCleanupSucceeded = false
        }
        do {
            try PhotoImportCheckpointJournal.clear(in: container)
        } catch {
            logger.error("Delete All Data could not clear the import checkpoint journal: \(error.localizedDescription)")
            postCommitCleanupSucceeded = false
        }
        do {
            try effects.clearDissolvedQueue()
        } catch {
            logger.error(
                "Delete All Data committed, but the dissolved-trip queue could not be cleared: \(error.localizedDescription)")
            if let queueURL = effects.dissolvedQueueFileURL() {
                do {
                    try effects.removeDissolvedQueueFile(queueURL)
                } catch CocoaError.fileNoSuchFile {
                    // Missing is already clear.
                } catch {
                    logger.error(
                        "Delete All Data queue-file fallback failed: \(error.localizedDescription)")
                }
                if FileManager.default.fileExists(atPath: queueURL.path) {
                    logger.error("Delete All Data failed because dissolved-trip personal data remains on disk.")
                    postCommitCleanupSucceeded = false
                }
            } else {
                postCommitCleanupSucceeded = false
            }
        }
        recordCleanupFinished(receipt, container: container, defaults: defaults)
        return postCommitCleanupSucceeded
    }

    /// Everything a wipe does outside its container and defaults suite.
    struct SideEffects {
        var clearDissolvedQueue: () throws -> Void
        var dissolvedQueueFileURL: () -> URL?
        var removeDissolvedQueueFile: (URL) throws -> Void
        var clearTemporaryHomeAcknowledgements: () throws -> Void
        var removeAllNotifications: () -> Void
        var postCoverageStatusChange: () -> Void
        /// Staged exports and shares, Inbox copies (only those with the given
        /// file numbers, when there are some), the shared-trip ledger and the
        /// diagnostics recorders; false while any could remain.
        var removePrivateFiles: (_ inboxFiles: Set<Int>?) -> Bool
        /// The Inbox copies waiting before the commit, by file number, for the
        /// receipt (nil when the Inbox can't be listed).
        var inboxFileNumbers: () -> [Int]?
        /// The Stats snapshot's durable revocation: begun before the
        /// deletes, finished after the commit or the rollback.
        var beginSnapshotRevocation: () -> Void
        var finishSnapshotRevocation: () -> Void
        /// After the commit only: the exploration map drops what it shows.
        var revokeMapSnapshot: () -> Void
        /// After the commit only: retires the update's files for the
        /// committed receipt (`WipeRetirement`).
        var retireUpdateFiles: (WipeReceipt) -> WipeRetirement.Outcome
        /// The retirement overrode an unresolved iCloud divergence: it is
        /// recorded resolved and sync counts it as resolved too, so it
        /// neither holds the handoff back nor shows its notice for rows that
        /// no longer exist.
        var resolveDivergences: () -> Void
        /// After the commit only: sync's bookkeeping forgets the values it
        /// kept of the wiped rows (`CloudSyncController.forgetWipedData`),
        /// with sync on or off.
        var forgetWipedSyncData: () -> Void

        /// This device's sidecar files, notification center and broadcasts.
        static var application: SideEffects {
            SideEffects(
                clearDissolvedQueue: { try DissolvedTripQueue.clear() },
                dissolvedQueueFileURL: { DissolvedTripQueue.fileURL() },
                removeDissolvedQueueFile: { try FileManager.default.removeItem(at: $0) },
                clearTemporaryHomeAcknowledgements: {
                    try CoverageReconciliationQueue.Acknowledgements.clear()
                },
                removeAllNotifications: {
                    let center = UNUserNotificationCenter.current()
                    center.removeAllPendingNotificationRequests()
                    center.removeAllDeliveredNotifications()
                },
                postCoverageStatusChange: { CoverageReconciliationQueue.postStatusDidChange() },
                removePrivateFiles: { PrivateFileCleanup.removeDeleteAllDataFiles(inboxFiles: $0) },
                inboxFileNumbers: { OpenedFile.inboxFileNumbers() },
                beginSnapshotRevocation: { StatsSnapshotStore.beginRevocation() },
                finishSnapshotRevocation: { _ = StatsSnapshotStore.finishRevocation() },
                revokeMapSnapshot: { MapSnapshotRevocation.shared.revoke() },
                retireUpdateFiles: { receipt in
                    // The coordinator's state store: one writer of state.json.
                    let retirement = WipeRetirement.application
                    guard retirement.isEnabled else { return .disabled }
                    return retirement.retire(
                        receipt, stateStore: LaunchCoordinator.shared.environment.stateStore,
                        container: LaunchCoordinator.shared.runner.container)
                },
                resolveDivergences: { LaunchCoordinator.shared.wipeResolvedDivergence() },
                forgetWipedSyncData: { Task { await CloudSyncController.shared.forgetWipedData() } })
        }

        /// Touches nothing outside the container and defaults suite: what a
        /// fixture wipe gets, with any effect it observes replaced.
        static var isolated: SideEffects {
            SideEffects(
                clearDissolvedQueue: {},
                dissolvedQueueFileURL: { nil },
                removeDissolvedQueueFile: { _ in },
                clearTemporaryHomeAcknowledgements: {},
                removeAllNotifications: {},
                postCoverageStatusChange: {},
                removePrivateFiles: { _ in true },
                inboxFileNumbers: { [] },
                beginSnapshotRevocation: {},
                finishSnapshotRevocation: {},
                revokeMapSnapshot: {},
                retireUpdateFiles: { _ in .disabled },
                resolveDivergences: {},
                forgetWipedSyncData: {})
        }

        /// `.application` for the application's own container only.
        static func resolved(for container: ModelContainer) -> SideEffects {
            container === AppDelegate.modelContainer ? .application : .isolated
        }
    }

    @MainActor
    private static func deleteAll<T: PersistentModel>(
        _ type: T.Type, in context: ModelContext
    ) throws {
        // `context.delete(model:)` issues a store-level batch delete that
        // SwiftData does not roll back when a later entity fails. Fetching
        // and deleting registered rows keeps the whole wipe inside the
        // surrounding transaction's actual undo boundary.
        for row in try context.fetch(FetchDescriptor<T>()) {
            context.delete(row)
        }
    }
}
