//
//  AppDelegate+CloudSync.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import UIKit
import BackgroundTasks
import UserNotifications
import CoreLocation
import os.log

/// The kinds of sync event the Settings diagnostic and the completed-import
/// pass tell apart. The sync engine reports fetches as imports and sends as
/// exports; `setup` is a failure to start, which no event clears.
nonisolated enum CloudSyncEventType: Sendable, Equatable {
    case setup
    case `import`
    case export
}

extension AppDelegate {

    // MARK: - Sync engine

    /// The container the sync engine serves, recorded once at launch.
    nonisolated private static let cloudSyncedContainer =
        OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)

    /// Hands the persistent store to the sync engine and points its events at
    /// the app's import/export bookkeeping. The controller then starts and
    /// stops the engine on the `iCloudSyncEnabled` switch, in this process.
    /// Call once at launch, before a push or background task can arrive. The
    /// in-memory fallback never syncs: it would upload nothing and hold
    /// whatever it fetched only until the process ends.
    static func configureCloudSync() {
        _ = modelContainer
        guard containerMode.isPersistent else { return }
        cloudSyncedContainer.withLock { $0 = ObjectIdentifier(modelContainer) }
        CloudSyncController.shared.configure(
            store: StoreSyncAdapter(container: modelContainer),
            hooks: CloudSyncController.Hooks(
                // The first sync after local-only running re-arms the dataset
                // repairs for the history it brings in (also mid-process).
                engineStarted: { rearmDatasetRepairsOnCloudTransition(syncsWithCloud: true) },
                // Repairs latched from here on ran without sync.
                engineStopped: { rearmDatasetRepairsOnCloudTransition(syncsWithCloud: false) },
                importStarted: { cloudImportStarted(at: $0) },
                importFinished: { cloudImportFinished(start: $0, end: $1, succeeded: $2, error: $3) },
                exportFinished: { cloudExportFinished(at: $0, succeeded: $1, error: $2) },
                remoteChangesApplied: { _ in cloudRemoteChangesApplied() }),
            // The update's launch coordinator (WP5) passes itself here; until
            // it does, the engine never starts (fail closed).
            migration: migrationSyncGate)
    }

    /// The update's side of sync (`MigrationSyncGate`), set by the launch
    /// coordinator before `configureCloudSync`. Nil: sync never starts.
    static var migrationSyncGate: (any MigrationSyncGate)?

    /// Remote rows landed outside a fetch (a send's conflict merge, held
    /// versions applied at start): no completed import will follow, so run
    /// the post-import pass for them. Inside a fetch the completed import does.
    nonisolated static func cloudRemoteChangesApplied() {
        guard !cloudImportInFlight.withLock({ $0 }),
              UserDefaults.standard.bool(forKey: iCloudSyncEnabledKey) else { return }
        Task.detached(priority: .utility) {
            await remotePushCoalescer.schedule(authoritative: true) {
                await runPostCloudImportMaintenance()
            }
        }
    }

    /// Whether the sync engine runs now. It starts and stops mid-process.
    nonisolated static var storeSyncsWithCloud: Bool {
        CloudSyncController.syncsWithCloud.withLock { $0 }
    }

    /// Whether rows may arrive from iCloud in this process: the engine runs,
    /// or the switch is on and it may start any moment (it is still asking
    /// for the account, or waits for a sign-in). Latches and hydration checks
    /// read this, so they never latch over a store the engine is about to fill.
    nonisolated static var storeMaySyncWithCloud: Bool {
        guard containerMode.isPersistent else { return false }
        return storeSyncsWithCloud || UserDefaults.standard.bool(forKey: iCloudSyncEnabledKey)
    }

    /// Whether `container` may receive rows from iCloud: it is the store the
    /// engine serves and `storeMaySyncWithCloud` holds, or its configuration
    /// names a CloudKit container (how tests declare a synced store).
    nonisolated static func containerMaySyncWithCloud(_ container: ModelContainer) -> Bool {
        if container.configurations.contains(where: { $0.cloudKitContainerIdentifier != nil }) { return true }
        guard cloudSyncedContainer.withLock({ $0 }) == ObjectIdentifier(container) else { return false }
        return storeMaySyncWithCloud
    }

    /// Dedup of rows that duplicate through sync, shared by launch, the
    /// completed import and the push; each runs it only with iCloud on (local
    /// writers upsert import states, calendar plans and home overrides).
    /// Every deduplicator takes its own short gate unit, never nested, so wake
    /// saves interleave between them, and every unit runs even after an
    /// earlier one failed. True when all of them completed.
    @discardableResult
    nonisolated static func deduplicateSyncedRows() async -> Bool {
        // Trip ghost sweep BEFORE the annotation dedup: a carry re-keys
        // hidden/pinned rows onto the winner, and the annotation pass then
        // collapses any (trip, photo) pair the user had marked on both rows.
        var completed: Bool = await PipelineGate.shared.runReturning(touching: [.trip, .hiddenPhoto, .pinnedPhoto]) {
            await TripDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        }
        completed = await PipelineGate.shared.runReturning(touching: [.hiddenPhoto, .pinnedPhoto]) {
            await PhotoAnnotationDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        } && completed
        // `.trip` too: reconciliation repairs and deletes emptied open trips. Its Stay
        // reconciliation defers while a local import runs.
        completed = await PipelineGate.shared.runReturning(
            touching: [.locationPing, .stay, .trip, .hexVisit]) {
            await PhotoImportPingDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        } && completed
        completed = await PipelineGate.shared.runReturning(touching: [.plannedTrip]) {
            await PlannedTripDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        } && completed
        completed = await PipelineGate.shared.runReturning(touching: [.homeAreaOverride]) {
            await HomeAreaOverrideDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        } && completed
        // Owns one short gate unit per bounded Trip batch.
        completed = await TripTitleVariantDeduplicator.deduplicateAll(
            modelContainer: Self.modelContainer) && completed
        return completed
    }

    /// Places dedup in its own gate unit: two devices can onboard the same
    /// places before sync propagates. Proximity guards keep distinct places
    /// apart. (A recap is one row per year by its natural key, so two devices
    /// can no longer mint twin recaps.) True when it completed.
    @discardableResult
    nonisolated static func deduplicatePlaces() async -> Bool {
        await PipelineGate.shared.runReturning(touching: [.home, .routinePlace, .trip, .homeAreaOverride]) {
            await PlacesDeduplicator.deduplicateAll(
                modelContainer: Self.modelContainer)
        }
    }

    /// Authoritative post-merge maintenance. A silent push merely asks for an
    /// import; every operation that depends on imported rows must run
    /// again after the successful completed-import event. The speculative push
    /// pass remains a latency optimization, never the sole correctness path.
    nonisolated static func runPostCloudImportMaintenance() async {
        let iCloudEnabled = UserDefaults.standard.bool(
            forKey: Self.iCloudSyncEnabledKey)
        guard iCloudEnabled else { return }

        // Map cells a photo discard kept for want of local evidence: judged once
        // a completed import reaches past their grace, whether or not this one
        // merged rows. Holds no token: a cell that cannot be judged stays queued.
        await PhotoImportService.sweepPhantomHexCells(modelContainer: Self.modelContainer)

        // Skip when no remote row landed since the last completed pass; the token
        // then moves past this device's own saves.
        let history = postImportHistoryWindow()
        guard history.mustRun else {
            Logger(subsystem: "com.travellog.app", category: "PostImportMaintenance")
                .info("Completed import merged no rows; post-import maintenance skipped.")
            recordPostImportHistoryToken(history.latest)
            return
        }

        // Each unit reports a failed required read or save, a skip or a deferral; an unfinished
        // pass drops the token. Rescue, classification and title work inside healing have
        // their own triggers and do not hold the token.
        var completed = await deduplicateSyncedRows()
        completed = await deduplicatePlaces() && completed
        completed = await Self.reconcileActiveHomeTitleFingerprint() != nil && completed
        completed = await HomeAreaHealing.healIfNeeded() && completed
        completed = await PipelineGate.shared.runReturning(touching: [.hiddenPhoto, .pinnedPhoto]) {
            await PhotoAnnotationDeduplicator.removeOrphans(
                modelContainer: Self.modelContainer)
        } && completed
        // Titles a device on an older build wrote; before Stage 5 so it titles
        // whatever the check left untitled. Only trips the history window
        // touched, unless the pass has no bounded window.
        let titleRepairScope = history.titleRepairScope
        // Stays an older build geocoded differently (a replaced metro name, a
        // country across a border): re-resolved first, so the title check reads
        // repaired stays. Its own gate units, scoped like the title check.
        completed = await Self.repairStaleStayGeocodes(
            modelContainer: Self.modelContainer, scope: titleRepairScope) && completed
        completed = await PipelineGate.shared.runReturning(touching: [.trip]) {
            Self.reconcileStoredTitles(
                modelContainer: Self.modelContainer, scope: titleRepairScope)
        } && completed

        await PhotoService.shared.invalidateTripCaches()
        await PhotoService.shared.runCloudIDMaintenance(
            backfill: false,
            refresh: true)
        await PhotoService.shared.notifyChange()
        await StoreChangeTracker.shared.bump(.all)
        _ = await tripClassifier.generateTitlesStage(maxTripsPerCall: 10)
        _ = await tripTitleLocalizationService.generateLocalizedTitlesStage(
            maxTripsPerCall: 10)
        // Titles the check replaced lost their translations: refill them all
        // in the foreground, outside the gate; in the background the next
        // foreground launch or pass does.
        if await MainActor.run(body: { UIApplication.shared.applicationState != .background }) {
            await refillLocalizedTitlesIfOwed()
        }
        // The `.all` bump above has the widget snapshot writer rewrite the
        // App Group snapshot and reload the widgets whose part changed.
        // The title stages, photo refresh and widget reload have their own triggers.
        finishPostImportPass(history, completed: completed && !Task.isCancelled)
    }

    /// Newest store change token the completed-import pass accounted for,
    /// JSON, with the store schema version it was read under. Device-local.
    /// Absent, unreadable or from another schema means a full pass.
    nonisolated static let postImportHistoryTokenKey = "postImportHistoryToken_v2"
    nonisolated static let postImportHistorySchemaKey = "postImportHistorySchema_v2"

    /// The schema stamp recorded beside the token.
    nonisolated static var postImportHistorySchema: String {
        String(StoreSchemaSQL.currentVersion)
    }

    /// When the last full pass completed: one whose title unit checked every
    /// titled trip (no other unit is scoped by the history window). A day
    /// without one runs a full pass whatever the history says: a backstop
    /// under the check, not its guarantee.
    nonisolated static let postImportLastFullPassAtKey = "postImportLastFullPassAt_v1"
    nonisolated static let postImportFullPassInterval: TimeInterval = 24 * 60 * 60

    /// Re-arms every restore-sensitive latch while a backup restore is still
    /// pending, and acknowledges the sentinel only after all of them are
    /// durable: an interruption before the acknowledgement repeats the re-arm
    /// on the next launch. The restored history token is dropped first, so no
    /// check can read it after the sentinel is rewritten. Every uninterrupted
    /// call also finishes first-run and incomplete sentinel setup. Returns
    /// true when a restore was consumed.
    @discardableResult
    nonisolated static func rearmRestoreSensitiveLatches(
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        invalidateSpotlight: @Sendable () async throws -> Void
    ) async -> Bool {
        if RestoreSentinel.isRestorePending(defaults: defaults, fileManager: fileManager) {
            defaults.removeObject(forKey: postImportHistoryTokenKey)
            CalendarEnricher.defaults.set(
                true, forKey: CalendarEnricher.selectionRevalidationPendingKey)
            do {
                try await invalidateSpotlight()
            } catch {
                Logger(subsystem: "com.travellog.app", category: "RestoreSentinel")
                    .error("Restore re-arm interrupted; the restore stays pending: \(error.localizedDescription)")
                return false
            }
        }
        return RestoreSentinel.consumeRestoreDetection(
            defaults: defaults, fileManager: fileManager)
    }

    /// Which trips the completed-import pass checks for stored titles that
    /// no longer stand (`TripTitleStore.titleStands`).
    nonisolated enum StoredTitleCheckScope: Equatable, Sendable {
        /// Every titled trip: the pass has no bounded history window, is the
        /// daily full pass, or the window touched too many rows to fetch one by one.
        case all
        /// Trip and Stay rows the window inserted or updated. A stay stands
        /// for the trip it belongs to when the unit runs, so a title that
        /// arrived ahead of its stays is checked when they land.
        case changed(trips: Set<PersistentIdentifier>, stays: Set<PersistentIdentifier>)
    }

    /// Above this many changed Trip and Stay rows, one batched scan of every
    /// titled trip is cheaper than fetching each row.
    nonisolated static let storedTitleCheckRowLimit = 64

    /// What `postImportHistoryWindow` decided: whether the pass runs, the
    /// token it records after completing, and its stored-title check scope.
    nonisolated struct PostImportHistoryWindow: Sendable {
        let mustRun: Bool
        let latest: StoreChangeToken?
        let titleRepairScope: StoredTitleCheckScope
    }

    #if DEBUG
    /// `postImportHistoryWindow` without the stored-title check scope.
    nonisolated static func postImportHistoryCheck(
        modelContainer: ModelContainer = AppDelegate.modelContainer,
        defaults: UserDefaults = .standard,
        isPersistentStore: Bool = AppDelegate.containerMode.isPersistent,
        fileManager: FileManager = .default,
        now: Date = .now
    ) -> (mustRun: Bool, latest: StoreChangeToken?) {
        let window = postImportHistoryWindow(
            modelContainer: modelContainer, defaults: defaults,
            isPersistentStore: isPersistentStore, fileManager: fileManager, now: now)
        return (window.mustRun, window.latest)
    }
    #endif

    /// Must the completed-import pass run, and which token does it record after
    /// it completes? Every save logs its rows in the store's change log with
    /// its origin, so a remote change is one the sync engine wrote. Ghost and
    /// orphan sweeps mature on a later import whether or not it merged rows, so
    /// their pending observations run the pass too. Titles from an older build
    /// can only have arrived in the window since the last completed pass (an
    /// unfinished pass drops the token), so a bounded window scopes the
    /// stored-title check; every other pass checks every titled trip.
    nonisolated static func postImportHistoryWindow(
        modelContainer: ModelContainer = AppDelegate.modelContainer,
        defaults: UserDefaults = .standard,
        isPersistentStore: Bool = AppDelegate.containerMode.isPersistent,
        fileManager: FileManager = .default,
        now: Date = .now
    ) -> PostImportHistoryWindow {
        guard isPersistentStore else {
            return PostImportHistoryWindow(mustRun: true, latest: nil, titleRepairScope: .all)
        }
        let context = ModelContext(modelContainer)
        // A backup restore brings back defaults that may have been captured apart
        // from the store, so no stored token can bound it until the launch consumes it.
        guard !RestoreSentinel.isRestorePending(defaults: defaults, fileManager: fileManager) else {
            return PostImportHistoryWindow(
                mustRun: true, latest: newestHistoryToken(in: context), titleRepairScope: .all)
        }
        let observing = [
            TripDeduplicator.firstObservedGhostsKey,
            PhotoAnnotationDeduplicator.firstObservedOrphansKey,
            PhotoImportPingDeduplicator.orphanPingFirstObservedKey,
        ].contains { defaults.dictionary(forKey: $0)?.isEmpty == false }
        guard defaults.string(forKey: postImportHistorySchemaKey) == postImportHistorySchema,
              let data = defaults.data(forKey: postImportHistoryTokenKey),
              let stored = try? JSONDecoder().decode(StoreChangeToken.self, from: data)
        else {
            return PostImportHistoryWindow(
                mustRun: true, latest: newestHistoryToken(in: context), titleRepairScope: .all)
        }
        // A token minted by another store file, one ahead of this file's log,
        // or one older than the oldest change the log still holds cannot bound
        // it: reading past such a token throws.
        let records: [StoreChangeRecord]
        do {
            records = try context.changes(after: stored)
        } catch {
            return PostImportHistoryWindow(
                mustRun: true, latest: newestHistoryToken(in: context), titleRepairScope: .all)
        }
        let remote = records.contains { $0.origin == StoreChangeRecord.remote }
        // A missing stamp or a clock set back counts as overdue.
        let overdue = (defaults.object(forKey: postImportLastFullPassAtKey) as? Date).map {
            now < $0 || now.timeIntervalSince($0) >= postImportFullPassInterval
        } ?? true
        let mustRun = remote || observing || overdue
        return PostImportHistoryWindow(
            mustRun: mustRun,
            latest: records.map(\.token).max() ?? stored,
            titleRepairScope: mustRun && !overdue
                ? storedTitleCheckScope(for: records) : .all)
    }

    /// The Trip and Stay rows a change window inserted or updated, or `.all`
    /// past `storedTitleCheckRowLimit`. Deletes are skipped: a deleted row has
    /// no title to check, and the daily full pass backstops the rare case of
    /// a deleted stay whose loss leaves a title stale.
    nonisolated static func storedTitleCheckScope(
        for records: [StoreChangeRecord]
    ) -> StoredTitleCheckScope {
        let tripEntity = Schema.entityName(for: Trip.self)
        let stayEntity = Schema.entityName(for: Stay.self)
        var trips = Set<PersistentIdentifier>()
        var stays = Set<PersistentIdentifier>()
        for record in records {
            if record.op == .delete { continue }
            let row = record.identifier
            if row.entityName == tripEntity {
                trips.insert(row)
            } else if row.entityName == stayEntity {
                stays.insert(row)
            } else {
                continue
            }
            guard trips.count + stays.count <= storedTitleCheckRowLimit else { return .all }
        }
        return .changed(trips: trips, stays: stays)
    }

    /// The newest change the store logged, or nil when its log is unreadable.
    nonisolated static func newestHistoryToken(in context: ModelContext) -> StoreChangeToken? {
        try? context.newestChangeToken()
    }

    /// Record only after the whole pass and only when every unit completed,
    /// so the landed rows stay visible to the next import's check.
    /// An unfinished pass drops the token: a pass that only a pending
    /// observation started has no remote row left to start the retry.
    /// A pass whose title unit checked only the window's rows is not a full
    /// pass, so frequent small imports cannot postpone the daily one.
    nonisolated static func finishPostImportPass(
        _ window: PostImportHistoryWindow, completed: Bool, now: Date = .now,
        defaults: UserDefaults = .standard
    ) {
        if completed {
            recordPostImportHistoryToken(
                window.latest, fullPassAt: window.titleRepairScope == .all ? now : nil,
                defaults: defaults)
        } else {
            defaults.removeObject(forKey: postImportHistoryTokenKey)
        }
    }

    /// `fullPassAt` stamps a completed full pass; a skip leaves the stamp alone.
    nonisolated static func recordPostImportHistoryToken(
        _ token: StoreChangeToken?, fullPassAt: Date? = nil, defaults: UserDefaults = .standard
    ) {
        guard let token, let data = try? JSONEncoder().encode(token) else { return }
        defaults.set(data, forKey: postImportHistoryTokenKey)
        defaults.set(postImportHistorySchema, forKey: postImportHistorySchemaKey)
        if let fullPassAt { defaults.set(fullPassAt, forKey: postImportLastFullPassAtKey) }
    }

    /// Reconciles the device-local hash after local or CloudKit Home changes.
    /// It owns a short gate unit so callers must invoke it after, never from
    /// inside, another PipelineGate unit. Nil when the read or save failed.
    @discardableResult
    nonisolated static func reconcileActiveHomeTitleFingerprint(
        modelContainer: ModelContainer = AppDelegate.modelContainer
    ) async -> Int? {
        await PipelineGate.shared.runReturning(touching: [.home, .trip]) {
            let context = ModelContext(modelContainer)
            do {
                return try TripTitleStore.reconcileActiveHomeTitleFingerprint(
                    in: context)
            } catch {
                Logger(
                    subsystem: "com.travellog.app",
                    category: "HomeTitleFingerprint"
                ).error("Home-title fingerprint reconciliation failed: \(error.localizedDescription)")
                return nil
            }
        }
    }

    // MARK: - Remote Notifications (CloudKit)

    nonisolated static func shouldRunPostCloudImportMaintenance(
        eventType: CloudSyncEventType,
        endDate: Date?,
        succeeded: Bool,
        iCloudEnabled: Bool
    ) -> Bool {
        iCloudEnabled && eventType == .import && endDate != nil && succeeded
    }

    /// Which import or export last wrote the Settings diagnostic. Absent when
    /// the diagnostic is a setup failure or there is none, so only a later
    /// success of the same operation clears it.
    nonisolated static let lastCloudKitErrorEventTypeKey = CloudSyncDefaultsKeys.lastCloudKitErrorEventType

    /// End of the last successful CloudKit import or export, as seconds since
    /// the reference date, for the Settings sync status. Device-local.
    nonisolated static let lastSuccessfulCloudSyncAtKey = CloudSyncDefaultsKeys.lastSuccessfulCloudSyncAt

    /// What a CloudKit event means for the Settings sync diagnostic.
    nonisolated enum CloudKitSyncDiagnosticChange: Equatable, Sendable {
        /// Nothing to record: still running, a setup event, or a failure the
        /// engine retries by itself.
        case none
        /// A completed import or export failed.
        case failed
        /// A completed import or export succeeded, so an earlier failure of
        /// the same operation no longer describes the sync.
        case succeeded
    }

    /// What Settings says about iCloud Sync under its toggle. The toggle shows
    /// the preference; the engine follows it in this process.
    nonisolated enum ICloudSyncStatus: Equatable, Sendable {
        case off
        case waitingForFirstSync
        case lastSynced(Date)
        /// No iCloud account; sync starts when one signs in.
        case signedOut
        /// Another iCloud account than this store's; waits for the user to
        /// confirm `adoptCurrentAccount()`.
        case accountChanged
        case quotaExceeded
        /// The user deleted the app's iCloud data, which turned sync off.
        case zonePurged
    }

    /// `lastSyncedAt` is the stored stamp of the last successful sync. While
    /// the engine starts (phase `.off` with the switch on) the stamp stands;
    /// an engine still on its first fetch for this account waits.
    static func iCloudSyncStatus(
        preference: Bool, phase: CloudSyncController.Phase, lastSyncedAt: Date?
    ) -> ICloudSyncStatus {
        guard preference else { return phase == .zonePurged ? .zonePurged : .off }
        switch phase {
        case .signedOut: return .signedOut
        case .accountChanged: return .accountChanged
        case .quotaExceeded: return .quotaExceeded
        case .waitingForFirstSync: return .waitingForFirstSync
        case .synced(let date): return .lastSynced(max(date, lastSyncedAt ?? date))
        // Not started yet (the update, or the account check, holds it).
        case .off, .zonePurged, .waitingForUpdate, .checkingAccount:
            return lastSyncedAt.map(ICloudSyncStatus.lastSynced) ?? .waitingForFirstSync
        }
    }

    /// An event with no end date is still in progress. A failure the engine
    /// retries by itself (`CloudSyncFailure.isRetryable`: network, throttling,
    /// a busy zone) is scheduling, so it neither records a failure nor clears one.
    nonisolated static func cloudKitSyncDiagnosticChange(
        eventType: CloudSyncEventType,
        endDate: Date?,
        succeeded: Bool,
        error: Error?
    ) -> CloudKitSyncDiagnosticChange {
        guard endDate != nil, eventType == .import || eventType == .export else { return .none }
        if succeeded { return .succeeded }
        if (error as? CloudSyncFailure)?.isRetryable == true { return .none }
        return .failed
    }

    /// The stored tag for an import or export; nil for any other event.
    nonisolated static func cloudKitErrorEventTag(
        _ eventType: CloudSyncEventType
    ) -> String? {
        switch eventType {
        case .import: "import"
        case .export: "export"
        case .setup: nil
        }
    }

    /// Records the Settings sync status for one CloudKit event: a success
    /// stamps the last sync and clears only a failure the same operation
    /// recorded (a setup failure, or the other operation's failure, still
    /// stands); a failure records its diagnostic.
    nonisolated static func applyCloudKitSyncDiagnostic(
        eventType: CloudSyncEventType,
        endDate: Date?,
        succeeded: Bool,
        error: Error?,
        defaults: UserDefaults = .standard
    ) {
        guard let tag = cloudKitErrorEventTag(eventType), let endDate else { return }
        switch cloudKitSyncDiagnosticChange(
            eventType: eventType, endDate: endDate, succeeded: succeeded, error: error) {
        case .none:
            return
        case .succeeded:
            defaults.set(endDate.timeIntervalSinceReferenceDate, forKey: lastSuccessfulCloudSyncAtKey)
            guard defaults.string(forKey: lastCloudKitErrorEventTypeKey) == tag else { return }
            defaults.removeObject(forKey: lastCloudKitErrorKey)
            defaults.removeObject(forKey: lastCloudKitErrorEventTypeKey)
        case .failed:
            let errorDescription = error.map { String(describing: $0) } ?? String(
                localized: "settings.icloud.sync-error.unknown-detail",
                defaultValue: "CloudKit did not provide error details.",
                comment: "Fallback detail when a failed asynchronous CloudKit event has no underlying error."
            )
            guard let message = cloudKitSyncFailureDescription(
                eventType: eventType, errorDescription: errorDescription, timestamp: endDate)
            else { return }
            defaults.set(message, forKey: lastCloudKitErrorKey)
            defaults.set(tag, forKey: lastCloudKitErrorEventTypeKey)
        }
    }

    /// Localized diagnostic persisted in the same Settings surface as setup
    /// failures. ISO 8601 keeps the recorded instant unambiguous across locale
    /// or time-zone changes after the event.
    nonisolated static func cloudKitSyncFailureDescription(
        eventType: CloudSyncEventType,
        errorDescription: String,
        timestamp: Date
    ) -> String? {
        let timestampText = ISO8601DateFormatter().string(from: timestamp)
        switch eventType {
        case .import:
            return String(
                localized: "settings.icloud.sync-error.import",
                defaultValue: "iCloud import failed at \(timestampText): \(errorDescription)",
                comment: "Settings iCloud diagnostic for a failed asynchronous import; arguments are timestamp and error detail."
            )
        case .export:
            return String(
                localized: "settings.icloud.sync-error.export",
                defaultValue: "iCloud export failed at \(timestampText): \(errorDescription)",
                comment: "Settings iCloud diagnostic for a failed asynchronous export; arguments are timestamp and error detail."
            )
        case .setup:
            return nil
        }
    }

    // MARK: - One-shot backfill latch policy

    // The last completed import and the last push are `CloudImportStamps`:
    // stamped by `CloudSyncController` (imports only from completed fetches,
    // pushes only from the push handler) and scoped to the account and zone.

    /// True between a CloudKit import's start and end events. In memory only:
    /// a process that dies mid-import starts the next launch with no import
    /// running until the container reports one.
    nonisolated static let cloudImportInFlight = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Start of the latest CloudKit import this process saw begin, succeeded
    /// or not. In memory only, like the flag.
    nonisolated static let lastCloudImportStartedAt = OSAllocatedUnfairLock<Date?>(initialState: nil)

    /// The sync mode the store last ran in: true from an engine start, false
    /// from an engine stop or a launch with the switch off. (The key keeps its
    /// launch-era name.)
    nonisolated static let lastLaunchSyncedWithCloudKey = "lastLaunchSyncedWithCloud"

    /// The one-shot dataset repairs a launch may latch after one pass over
    /// its store.
    nonisolated static var datasetRepairCompletionKeys: [String] {
        [
            airportBackfillDatasetKey,
            visitStayRelinkCompletedKey,
            tripCountryCodesRecomputeCompletedKey,
            offlineGeocoderBackfillCompletedKey,
            restoreWipedStayCountryCompletedKey,
            tripSummaryMetroRefreshCompletedKey,
            localityCountryNameSweepCompletedKey,
            stayLocalityFallbackBackfillCompletedKey,
        ]
    }

    /// A local-only run latches these repairs over whatever its store holds,
    /// an empty one at first setup included, so the first engine start after
    /// local-only running re-arms them, mid-process too: history iCloud brings
    /// in then is repaired like any other store's. A missing marker (an
    /// install from before it was recorded, or a fresh one) re-arms too,
    /// once: it cannot prove the latches ran over synced history. Called with
    /// true by the engine start, with false by an engine stop and by a launch
    /// with the switch off. Returns true when it re-armed.
    @discardableResult
    nonisolated static func rearmDatasetRepairsOnCloudTransition(
        syncsWithCloud: Bool = storeSyncsWithCloud,
        isPersistentStore: Bool = containerMode.isPersistent,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard isPersistentStore else { return false }
        let previous = defaults.object(forKey: lastLaunchSyncedWithCloudKey) as? Bool
        let rearm = previous != true && syncsWithCloud
        if rearm {
            for key in datasetRepairCompletionKeys { defaults.removeObject(forKey: key) }
        }
        defaults.set(syncsWithCloud, forKey: lastLaunchSyncedWithCloudKey)
        return rearm
    }

    /// May a one-shot repair backfill latch its completion gate now?
    /// The PASS always runs (idempotent); only the permanent latch defers
    /// while the CloudKit store may still be hydrating. See
    /// `BackfillLatchPolicy` for the rule. A store whose engine may still
    /// start counts as syncing (`storeMaySyncWithCloud`).
    nonisolated static func mayLatchOneShotBackfill(
        processedRows: Int, passStartedAt: Date
    ) -> Bool {
        let stamps = CloudImportStamps.read()
        return BackfillLatchPolicy.mayLatch(.init(
            isPersistentStore: containerMode.isPersistent,
            iCloudSyncEnabled: storeMaySyncWithCloud,
            processedRowCount: processedRows,
            lastRemoteImportAt: stamps.lastRemotePushAt,
            lastSuccessfulImportAt: stamps.lastImportAt,
            lastSuccessfulImportStartedAt: stamps.lastImportStartedAt,
            importInFlight: cloudImportInFlight.withLock { $0 },
            lastImportStartedAt: lastCloudImportStartedAt.withLock { $0 },
            passStartedAt: passStartedAt,
            now: .now
        ))
    }

    /// Cheap COUNT over the table a backfill repairs, for the latch policy.
    nonisolated static func backfillRowCount<T: PersistentModel>(
        _ type: T.Type, in container: ModelContainer = AppDelegate.modelContainer
    ) -> Int {
        (try? ModelContext(container).fetchCount(FetchDescriptor<T>())) ?? 0
    }
}

/// Trailing-edge coalescer shared by the CloudKit remote-push optimization and
/// completed-import correctness path. A large import's sync-back arrives as a
/// burst; `schedule` collapses pending work behind a ~1.5 s quiet window while
/// completed-import work has priority over speculative pushes. Each caller
/// awaits the pass it scheduled or joined, and an already-running pass remains
/// serialized with any genuinely later authoritative work.
actor RemotePushCoalescer {
    private var pending: Task<Void, Never>?
    private var pendingIsAuthoritative = false
    private var pendingToken: UUID?

    /// Track executing work separately from pending sleep cancellation;
    /// new passes must await this handle to keep maintenance serialized.
    private var running: Task<Void, Never>?
    private var runningToken: UUID?

    /// Debounce window. Long enough to swallow a push burst, short enough that
    /// an isolated sync reflects within a beat (well under CloudKit's own
    /// propagation latency).
    private let quietWindow: Duration
    #if DEBUG
    private var quietWaitForTesting: (@Sendable () async throws -> Void)?
    private var admittedForTesting: (@Sendable () async -> Void)?

    init(waitForQuietWindow: @escaping @Sendable () async throws -> Void,
         admitted: @escaping @Sendable () async -> Void) {
        quietWindow = .zero
        quietWaitForTesting = waitForQuietWindow
        admittedForTesting = admitted
    }
    #endif

    init(quietWindow: Duration = .milliseconds(1500)) {
        self.quietWindow = quietWindow
    }

    /// An authoritative completed-import pass replaces pending speculative
    /// push work. A later speculative push instead joins that authoritative
    /// pass, so it can never cancel the post-merge correctness path. A push
    /// superseded by or joined to that pass also awaits it, and every
    /// completed-import pass that later replaces it, before returning.
    func schedule(
        authoritative: Bool = false,
        _ work: @escaping @Sendable () async -> Void
    ) async {
        if !authoritative, pendingIsAuthoritative, let pending, let pendingToken {
            #if DEBUG
            await admittedForTesting?()
            #endif
            await pending.value
            await awaitAuthoritativeReplacements(of: pendingToken)
            return
        }
        pending?.cancel()
        let token = UUID()
        let quietWindow = quietWindow
        #if DEBUG
        let quietWait = quietWaitForTesting
        #endif
        let task = Task { [weak self] in
            // A newer push cancels this sleep → we bail without running `work`;
            // that newer push's task carries the trailing pass instead.
            do {
                #if DEBUG
                if let quietWait { try await quietWait() }
                else { try await Task.sleep(for: quietWindow) }
                #else
                try await Task.sleep(for: quietWindow)
                #endif
            }
            catch { return }
            // Serialize with any pass already executing (see `running`).
            await self?.awaitRunningPass()
            // Cancellation may have arrived while this task was suspended on
            // the prior pass. The replacement owns the trailing execution.
            guard !Task.isCancelled else { return }
            guard let (token, execution) = await self?.beginRunning(work) else {
                return
            }
            await execution.value
            await self?.endRunning(token)
        }
        pending = task
        pendingIsAuthoritative = authoritative
        pendingToken = token
        #if DEBUG
        await admittedForTesting?()
        #endif
        await task.value
        if pendingToken == token {
            pending = nil
            pendingIsAuthoritative = false
            pendingToken = nil
        }
        await awaitAuthoritativeReplacements(of: token)
    }

    /// Completed-import passes run outside any background window, and a newer
    /// completed import replaces one still pending or running. Hold the
    /// caller's window through each replacement until the last one finishes.
    private func awaitAuthoritativeReplacements(of token: UUID) async {
        var awaited = token
        while pendingToken != awaited, pendingIsAuthoritative,
              let next = pending, let nextToken = pendingToken {
            await next.value
            awaited = nextToken
        }
    }

    private func awaitRunningPass() async {
        guard let running, let token = runningToken else { return }
        await running.value
        // A waiter can resume before the original owner's post-await cleanup.
        // Clear the completed handle here too so the atomic replacement
        // registration does not mistake finished work for an active pass.
        endRunning(token)
    }

    private func beginRunning(
        _ work: @escaping @Sendable () async -> Void
    ) -> (UUID, Task<Void, Never>)? {
        // Registration and the empty-running check are one actor-isolated
        // operation, so two replacement tasks cannot both start work.
        guard !Task.isCancelled, running == nil else { return nil }
        let token = UUID()
        let task = Task { await work() }
        running = task
        runningToken = token
        return (token, task)
    }

    private func endRunning(_ token: UUID) {
        // Only clear our own handle — a newer pass may have replaced it.
        if runningToken == token {
            running = nil
            runningToken = nil
        }
    }
}
