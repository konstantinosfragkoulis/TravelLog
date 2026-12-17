//
//  LaunchCoordinator.swift
//  TravelLog
//
//  Decides, before anything opens the store, what this launch does (plan
//  1.2): open the active store, finish or resume the one-time move from the
//  SwiftData store, adopt a populated store, probe iCloud on a fresh install,
//  or show why it can't go on. The app's `ModelContainer` stays detached until
//  this coordinator attaches it; every store consumer starts from
//  `onActivated`.
//
//  Fail closed: the legacy family is never written; an active store that
//  can't be opened is retried, never migrated over; a store already in the
//  final place is moved aside, never deleted; an unsupported legacy schema
//  never leads to an empty store.
//

import BackgroundTasks
import CloudKit
import Foundation
import Observation
import UIKit
import os

// MARK: - Seams for WP6

/// WP6's probe, hydration and recheck (plan 1.10), behind one protocol so
/// tests stand in for CloudKit.
nonisolated protocol HydrationServices: Sendable {
    /// Is there old-zone data this fresh install should hydrate from?
    func probe() async -> HydrationProbe.Eligibility
    /// Fills `runDirectory/source/Mirror.store` from `account`'s old zone
    /// and writes the capture beside it.
    func hydrate(runDirectory: URL, account: String) async throws(HydrationDriver.Failure) -> HydrationDriver.Outcome
    /// Right before a hydrated store activates.
    func recheckBeforeActivation(hydratedAccount: String) async -> HydrationProbe.Recheck
}

nonisolated struct CloudKitHydrationServices: HydrationServices {
    func probe() async -> HydrationProbe.Eligibility {
        await HydrationProbe.probe(
            accounts: CloudKitAccountReader(), oldZone: CloudKitOldZoneSource(), handoffs: CloudKitHandoffStore())
    }

    func hydrate(runDirectory: URL, account: String) async throws(HydrationDriver.Failure) -> HydrationDriver.Outcome {
        try await HydrationDriver.hydrate(
            runDirectory: runDirectory, account: account, accounts: CloudKitAccountReader(),
            oldZone: CloudKitOldZoneSource(), mirror: LegacyStoreHydrationMirror())
    }

    func recheckBeforeActivation(hydratedAccount: String) async -> HydrationProbe.Recheck {
        await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: hydratedAccount, accounts: CloudKitAccountReader(), handoffs: CloudKitHandoffStore())
    }
}

/// The process's background-time facilities, behind a protocol for tests.
@MainActor
protocol MigrationBackgroundExecution: AnyObject {
    /// Seconds the process may still run (effectively unlimited in the foreground).
    var remainingTime: TimeInterval { get }
    func begin(expiration: @escaping @MainActor () -> Void) -> Int
    func end(_ token: Int)
    /// Asks for a `BGProcessingTask` to continue the run later.
    func scheduleProcessingTask()
}

@MainActor
final class ApplicationBackgroundExecution: MigrationBackgroundExecution {
    nonisolated static let processingTaskIdentifier = "com.kfragkoulis.TravelLog.legacyMigration"

    var remainingTime: TimeInterval { UIApplication.shared.backgroundTimeRemaining }

    func begin(expiration: @escaping @MainActor () -> Void) -> Int {
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "LegacyMigration") {
            MainActor.assumeIsolated { expiration() }
        }
        return identifier.rawValue
    }

    func end(_ token: Int) {
        let identifier = UIBackgroundTaskIdentifier(rawValue: token)
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }

    func scheduleProcessingTask() {
        Task.detached(priority: .utility) {
            let request = BGProcessingTaskRequestFactory.make(identifier: Self.processingTaskIdentifier)
            do {
                try await BackgroundTaskSubmitter.submit(request)
            } catch {
                Logger(subsystem: "com.travellog.app", category: "Migration")
                    .error("Could not schedule the migration processing task: \((error as NSError).code, privacy: .public)")
            }
        }
    }
}

// MARK: - Coordinator

@Observable
@MainActor
final class LaunchCoordinator {
    enum State: Equatable, Sendable {
        case resolving
        case waitingForFirstUnlock
        case probingCloud
        case pending(MigrationStateRecord.Phase)
        case failed(MigrationStateRecord.FailureKind, MigrationFailureCode)
        case deferredFailed
        case active
    }

    /// Where the current failure came from: a run (state.json records it)
    /// or opening at launch (state.json is left as it is).
    enum FailureOrigin: Equatable, Sendable {
        case run, launch
    }

    private(set) var state: State = .resolving
    private(set) var failureOrigin: FailureOrigin = .run
    /// Retryable failures in a row; the failure actions appear after 3.
    private(set) var consecutiveRetryableFailures = 0

    @ObservationIgnored let runner: MigrationRunner
    @ObservationIgnored private let hydration: any HydrationServices
    /// Reports the store's status to sync (`CloudSyncController`); off for
    /// test coordinators.
    @ObservationIgnored private let reportsToSync: Bool
    /// The active store's record, kept for sync's gate (`cloudFacts`).
    @ObservationIgnored private(set) var activeRecord: MigrationStateRecord?
    /// Holds location callbacks in the inbox while the store is swapped
    /// (`rehydrateEmptyStore`) or the acceptance floors are unknown.
    @ObservationIgnored var intake: LocationIntake?
    /// Serializes the swap with every bounded writer.
    @ObservationIgnored var gate: PipelineGate = .shared
    @ObservationIgnored private var rehydrating = false
    @ObservationIgnored private var rehydrationToken: Int?
    /// Attaching again after a look that left no store attached.
    @ObservationIgnored private var attachRecovery: Task<Void, Never>?
    /// DEBUG: a simulated crash stopped a look; nothing more runs for it.
    @ObservationIgnored private var simulatedCrash = false
    /// Reading the wipe receipt again for the acceptance floors.
    @ObservationIgnored private var floorRetry: Task<Void, Never>?
    /// Undetermined probe answers in a row (`HydrationProbe.backoff`).
    @ObservationIgnored private var probeAttempts = 0
    /// After the active store is attached, finishes the retirement a
    /// committed wipe receipt authorized (plan 1.11 step 5).
    @ObservationIgnored private let wipeRetirement: WipeRetirement
    /// Finishes the post-commit cleanup a committed wipe never ran through.
    @ObservationIgnored private let wipeReplay: WipeReplay
    /// The activation's retirement and cache clearing, for tests to await.
    @ObservationIgnored private var wipeLaunchTasks: [Task<Void, Never>] = []
    @ObservationIgnored private let execution: any MigrationBackgroundExecution
    @ObservationIgnored private let attachesDirectly: Bool
    @ObservationIgnored private var bootstrapped = false
    @ObservationIgnored private var activationHandlers: [@MainActor () -> Void] = []
    @ObservationIgnored private var activated = false
    @ObservationIgnored fileprivate(set) var runTask: Task<Void, Never>?
    @ObservationIgnored fileprivate(set) var retryTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundToken: Int?
    /// Bumped when a probe is abandoned, so its late answer is ignored.
    @ObservationIgnored private var probeGeneration = 0
    @ObservationIgnored private var processingCompletion: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let logger = Logger(subsystem: "com.travellog.app", category: "Migration")

    /// Delays between automatic retries of a retryable failure.
    @ObservationIgnored var retryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120), .seconds(300)]

    static let shared: LaunchCoordinator = {
        let container = AppDelegate.modelContainer
        let paths = MigrationPaths(
            root: MigrationStateStore.shared.directory,
            finalStore: container.configurations.first?.url ?? MigrationStateStore.shared.finalStoreURL)
        let environment = MigrationEnvironment(
            paths: paths,
            locator: .production,
            stateStore: MigrationStateStore(directory: paths.root, finalStoreURL: paths.finalStore),
            receipts: .shared,
            legacy: GatewayLegacyReader(),
            steps: WP4VerificationSteps(),
            activationGuard: HydrationActivationGuard(services: CloudKitHydrationServices()),
            faults: MigrationFaults(),
            deviceClass: .current,
            freeSpace: { MigrationEnvironment.freeSpace(at: $0) },
            stabilityInterval: .milliseconds(500),
            extras: { try await LaunchCoordinator.backupExtras() },
            prepareImporter: { _ in })
        let coordinator = LaunchCoordinator(
            runner: MigrationRunner(environment: environment, container: container),
            hydration: CloudKitHydrationServices(),
            wipeRetirement: .application,
            wipeReplay: .application,
            execution: ApplicationBackgroundExecution(),
            attachesDirectly: isTestHost,
            reportsToSync: !isTestHost)
        // Holds location callbacks in the inbox when the store is swapped or
        // the acceptance floors are unknown at activation; set before
        // `bootstrap` (TravelLogApp.init) can activate.
        coordinator.intake = .shared
        return coordinator
    }()

    /// What the pre-update backup carries besides the store, read as the
    /// Settings export reads it (the same device state).
    static func backupExtras() throws -> BackupExtras {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        return BackupExtras(
            favouriteTripIDs: PinnedTripsStorage.shared.pinnedIDs,
            rememberedCountryCodes: RememberedCountriesStorage.shared.codes,
            removedTrips: try DissolvedTripQueue.loadThrowing(),
            preferences: BackupPreferences.current(),
            appVersion: version)
    }

    /// A DEBUG test host never migrates: its container points at a private
    /// test path (`AppDelegate.modelContainer`) and is attached directly, so
    /// hosted tests never read the simulator's legacy store or create its
    /// real store. Coordinator tests build their own coordinators.
    nonisolated static var isTestHost: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
        false
        #endif
    }

    init(runner: MigrationRunner, hydration: any HydrationServices, wipeRetirement: WipeRetirement,
         wipeReplay: WipeReplay, execution: any MigrationBackgroundExecution, attachesDirectly: Bool = false,
         reportsToSync: Bool = false) {
        self.runner = runner
        self.hydration = hydration
        self.wipeRetirement = wipeRetirement
        self.wipeReplay = wipeReplay
        self.execution = execution
        self.attachesDirectly = attachesDirectly
        self.reportsToSync = reportsToSync
    }

    var environment: MigrationEnvironment { runner.environment }
    var isActive: Bool { state == .active }

    /// The failure screen's actions (Try Again, report, backup, continue):
    /// at once for a deterministic failure, after 3 retryable ones in a row.
    var showsFailureActions: Bool {
        guard case .failed(let kind, _) = state else { return false }
        return kind == .deterministic || consecutiveRetryableFailures >= 3
    }

    /// Continue Without Older Trips: only after a run failed. Never for an
    /// unsupported legacy schema (plan addendum: never start empty), an
    /// unreadable state record, or a launch failure (an activated store that
    /// doesn't open, a final store that can't be read): those keep what is
    /// there and offer Try Again and the report.
    var canContinueWithoutOlderTrips: Bool {
        guard showsFailureActions, failureOrigin == .run, case .failed(_, let code) = state else { return false }
        return code != .unsupportedLegacyVersion && code != .stateUnreadable
    }

    // MARK: Launch

    /// Resolves this launch. Idempotent: `TravelLogApp.init` and the first
    /// line of `didFinishLaunching` both call it. An active store is
    /// attached synchronously (as the store was opened before), so a
    /// background relaunch's location event is recorded live.
    func bootstrap() {
        guard !bootstrapped else { return }
        bootstrapped = true
        if attachesDirectly {
            do {
                try runner.container.attach(mustExist: false)
                becomeActive(record: nil)
            } catch {
                logger.critical("Test host store did not open: \(MigrationRunner.errorInfo(error, phase: nil).code, privacy: .public)")
                fail(.retryable, .io, origin: .launch)
            }
            return
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.protectedDataBecameAvailable() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
        // Before any run starts: abandoned hydration folders and the temp
        // files of writes a kill cut short go.
        runner.removeTemporaryFiles()
        runner.removeOrphanRuns()
        resolve()
        if reportsToSync, !isActive {
            // Holds sync and the photo scan gate until activation (WP6).
            CloudSyncController.reportMigrationStore(.pending)
        }
    }

    /// Runs `handler` once the store is active (at once if it already is).
    func onActivated(_ handler: @escaping @MainActor () -> Void) {
        if activated {
            handler()
        } else {
            activationHandlers.append(handler)
        }
    }

    private func protectedDataBecameAvailable() {
        if state == .waitingForFirstUnlock || failureOrigin == .launch && !isActive {
            resolve()
        }
        runIfPossible()
    }

    private func didBecomeActive() {
        if state == .waitingForFirstUnlock { resolve() }
        runIfPossible()
    }

    /// Gathers the launch facts and acts on the resolution table.
    func resolve() {
        guard !isActive, runTask == nil else { return }
        for _ in 0..<3 {
            let facts = gatherFacts()
            let resolution = LaunchResolver.resolve(facts)
            logger.info("Launch resolution: \(String(describing: resolution), privacy: .public)")
            switch resolution {
            case .waitingForFirstUnlock:
                state = .waitingForFirstUnlock
            case .openActive:
                guard case .record(let record) = facts.state else { return }
                open(record)
            case .rollForward:
                state = .pending(.activate)
            case .resume:
                // A pending run, or one a retryable failure stopped: the
                // run re-validates its inputs and goes on from its phase.
                guard case .record(let record) = facts.state else { return }
                state = .pending(record.phase ?? .preflight)
            case .showFailure:
                guard case .record(let record) = facts.state, let failure = record.failure else { return }
                failureOrigin = .run
                state = .failed(failure.kind, failure.code)
            case .adoptExisting(let legacyIgnored):
                switch runner.adoptExisting(legacyIgnored: legacyIgnored) {
                case .success(let record):
                    // The record it saved: sync gets its facts this launch.
                    becomeActive(record: record)
                case .failure(let failure):
                    handleOpenFailure(failure)
                }
            case .replaceEmptyFinal:
                do {
                    try runner.replaceEmptyFinal()
                    continue
                } catch {
                    logger.error("Could not move the empty store aside: \((error as NSError).code, privacy: .public)")
                    fail(.retryable, .io, origin: .launch)
                }
            case .migrate(let kind):
                do {
                    let record = try runner.startNewRun(kind: kind)
                    state = .pending(record.phase ?? .preflight)
                } catch {
                    handleStartFailure(error)
                }
            case .probeCloud:
                state = .probingCloud
            case .fail(.stateUnreadable):
                // Never started empty and never written over: a verified
                // store is kept, else the failure screen (with the report).
                switch runner.recoverUnreadableState() {
                case .adopted(let record):
                    becomeActive(record: record)
                case .notReady:
                    state = .waitingForFirstUnlock
                case .failed(let kind, let code):
                    fail(kind, code, origin: .launch)
                }
            case .fail(let code):
                fail(code.isRetryable ? .retryable : .deterministic, code, origin: .launch)
            }
            return
        }
    }

    private func gatherFacts() -> LaunchFacts {
        let stateFact: LaunchFacts.StateFact
        do {
            stateFact = try environment.stateStore.load().map { .record($0) } ?? .missing
        } catch .notReady {
            stateFact = .notReady
        } catch {
            stateFact = .unreadable
        }
        var finalFact = LaunchFacts.FinalStoreFact.missing
        if stateFact == .missing {
            finalFact = Self.finalStoreFact(environment.paths.finalStore)
        }
        let legacy = stateFact == .missing ? environment.locator.locate()?.kind : nil
        return LaunchFacts(state: stateFact, finalStore: finalFact, legacy: legacy)
    }

    /// The final store as launch sees it without a state record. A
    /// transient read failure is never "empty" or "corrupt".
    nonisolated static func finalStoreFact(_ url: URL) -> LaunchFacts.FinalStoreFact {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .missing }
        do {
            return try ModelContainer.isPopulated(storeAt: url) ? .populated : .empty
        } catch {
            switch MigrationRunner.openFailure(error) {
            case .notReady: return .notReady
            case .retryable: return .transientlyUnreadable
            case .deterministic: return .unreadable
            }
        }
    }

    private func open(_ record: MigrationStateRecord) {
        switch runner.openActive(record) {
        case .success:
            becomeActive(record: record)
        case .failure(let failure):
            handleOpenFailure(failure)
        }
    }

    private func handleOpenFailure(_ failure: MigrationRunner.OpenFailure) {
        switch failure {
        case .notReady:
            state = .waitingForFirstUnlock
        case .retryable(let code):
            fail(.retryable, Self.openFailureCode(code, freeBytes: environment.immediateFreeSpace(environment.paths.root)),
                 origin: .launch)
        case .deterministic(let code):
            fail(.deterministic, code, origin: .launch)
        }
    }

    /// Below this much free space an I/O failure opening the store is read
    /// as a full device: SQLite reports a volume with no room for its
    /// journal and shared-memory files as an I/O or open error, not as
    /// SQLITE_FULL.
    nonisolated static let lowSpaceBytes: Int64 = 200_000_000

    /// The code a retryable open failure shows: a full device's I/O error
    /// shows the space screen, which says what to do, instead of the
    /// generic failure screen.
    nonisolated static func openFailureCode(_ code: MigrationFailureCode, freeBytes: Int64?) -> MigrationFailureCode {
        guard code == .io, let freeBytes, freeBytes < lowSpaceBytes else { return code }
        return .diskSpace
    }

    /// A launch failure after the update finished: the state record is
    /// active, so it was opening the updated store that failed, not the
    /// update. The screens say so.
    var failedOpeningUpdatedStore: Bool {
        guard failureOrigin == .launch, case .failed = state else { return false }
        return ((try? environment.stateStore.load()) ?? nil)?.state == .active
    }

    private func handleStartFailure(_ error: Error) {
        if MigrationErrorClassifier.isProtectionDenied(error) {
            state = .waitingForFirstUnlock
        } else {
            fail(.retryable, MigrationErrorClassifier.isOutOfSpace(error) ? .diskSpace : .io, origin: .launch)
        }
    }

    private func fail(_ kind: MigrationStateRecord.FailureKind, _ code: MigrationFailureCode, origin: FailureOrigin) {
        failureOrigin = origin
        state = .failed(kind, code)
        if kind == .retryable {
            consecutiveRetryableFailures += 1
            scheduleRetry()
        }
    }

    private func becomeActive(record: MigrationStateRecord?) {
        guard !activated else { return }
        if runner.container === AppDelegate.modelContainer {
            AppDelegate.recordContainerMode(.persisted)
        }
        state = .active
        activated = true
        activeRecord = record
        consecutiveRetryableFailures = 0
        if reportsToSync {
            // The engine starts in configure (`startStoreConsumers`), which
            // then calls `migrationDidActivate` for a start that waited.
            CloudSyncController.reportMigrationStore(.active)
        }
        retryTask?.cancel()
        logger.info("Store active.")
        if let record {
            detectDowngrade(record)
            // Every path that ends active, a launch that finds it so included.
            runner.convergeReceipt(record)
            if record.continuedWithoutOlderTrips {
                _ = try? environment.receipts.update { $0.outcome = .continuedWithoutOlderTrips }
            } else if record.deferredProbe {
                _ = try? environment.receipts.update { $0.outcome = .deferredFailed }
            }
        }
        if !attachesDirectly {
            // Before any handler replays held location callbacks: the floors
            // a committed wipe set. When the receipt cannot be read, the
            // inbox stays held (never replayed below an unknown floor, never
            // a floor of "now" that would reject real post-wipe fixes) and
            // the read is retried.
            if !wipeRetirement.reassertAcceptanceFloors(container: runner.container) {
                holdInboxForAcceptanceFloors()
            }
            // A wipe the app ended in finishes its cleanup before anything
            // runs against the wiped store.
            wipeReplay.finishCleanup(runner.container)
            let container = runner.container
            let replay = wipeReplay
            wipeLaunchTasks.append(Task { await replay.finishCacheClearing(container) })
            let stateStore = environment.stateStore
            let retirement = wipeRetirement
            wipeLaunchTasks.append(Task.detached(priority: .utility) { [weak self] in
                let outcome = await retirement.finishPendingRetirement(container: container, stateStore: stateStore)
                guard case .retired(_, overrodeDivergence: true) = outcome else { return }
                await self?.wipeResolvedDivergence()
            })
        }
        let handlers = activationHandlers
        activationHandlers.removeAll()
        for handler in handlers { handler() }
    }

    /// Whether legacy files (the legacy store, the v15 backup) may be
    /// retired now by anything but an explicit Delete All Data
    /// (`WipeRetirement.mayRetire(_:explicitWipe: false)`): never while iCloud
    /// replaced migrated rows the person has not resolved (WP6 D3), nor while
    /// state.json cannot be read.
    var legacyRetirementAllowed: Bool {
        guard isActive, let record = try? environment.stateStore.load() else { return false }
        return WipeRetirement.mayRetire(record, explicitWipe: false)
    }

    /// The wipe receipt could not be read at activation: the location inbox
    /// stays held (it keeps capturing) and the floors are read again with
    /// backoff; once they are settled the inbox replays.
    private func holdInboxForAcceptanceFloors() {
        logger.error("The wipe receipt could not be read at activation; held location callbacks wait.")
        intake?.hold(.acceptanceFloors)
        guard floorRetry == nil else { return }
        let retirement = wipeRetirement
        let container = runner.container
        floorRetry = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let delays = self?.retryDelays, !delays.isEmpty else { return }
                try? await Task.sleep(for: delays[min(attempt, delays.count - 1)])
                attempt += 1
                guard container.isAttached, retirement.reassertAcceptanceFloors(container: container) else { continue }
                self?.floorRetry = nil
                self?.intake?.release(.acceptanceFloors)
                self?.logger.notice("Acceptance floors settled; held location callbacks replay.")
                return
            }
        }
    }

    /// The legacy family changed after activation: the old app ran here
    /// again (plan 1.12). Reported, never acted on.
    private func detectDowngrade(_ record: MigrationStateRecord) {
        // A record rebuilt after an unreadable state.json has no file list:
        // nothing to compare against.
        guard let source = record.source, source.kind == .appGroup || source.kind == .appContainer,
              !source.files.isEmpty, let family = environment.locator.family(source.kind),
              let now = try? MigrationRunner.stats(of: family) else { return }
        let relevant = { (files: [MigrationStateRecord.SourceFile]) in
            files.filter { !$0.name.hasSuffix("-shm") }.map { "\($0.name):\($0.size):\($0.modifiedNanoseconds)" }
        }
        let current = relevant(now)
        guard !current.isEmpty, current != relevant(source.files) else { return }
        logger.notice("The legacy store changed after the update (an older build ran).")
        _ = try? environment.receipts.update { $0.downgradeDetected = true }
        let newest = now.map(\.modifiedNanoseconds).max() ?? 0
        LegacyNoticeCenter.shared.raise(.oldAppActivity, occurrence: "legacy-\(newest)")
    }

    // MARK: Running

    /// Starts (or joins) the run the state calls for: a pending or retryable
    /// run, the cloud probe, or a re-open after a retryable launch failure.
    func runIfPossible() {
        guard runTask == nil, !isActive else { return }
        switch state {
        case .pending:
            startRun { runner, budget, progress in
                await runner.execute(budget: budget, progress: progress)
            }
        case .failed(.retryable, _):
            if failureOrigin == .launch {
                resolve()
                if case .pending = state { runIfPossible() }
                if state == .probingCloud { runIfPossible() }
            } else {
                state = .pending(currentPhase ?? .preflight)
                runIfPossible()
            }
        case .probingCloud:
            startProbe()
        case .resolving, .waitingForFirstUnlock, .failed(.deterministic, _), .deferredFailed, .active:
            break
        }
    }

    private var currentPhase: MigrationStateRecord.Phase? {
        (try? environment.stateStore.load())?.phase
    }

    private func startRun(
        _ work: @escaping @Sendable (MigrationRunner, @escaping MigrationRunner.Budget,
                                     @escaping @Sendable (MigrationStateRecord.Phase) async -> Void) async -> MigrationRunOutcome
    ) {
        let token = execution.begin { [weak self] in self?.backgroundTimeExpired() }
        backgroundToken = token
        let runner = self.runner
        let budget: MigrationRunner.Budget = { [weak self] phase, bytes in
            await self?.hasBudget(for: phase, familyBytes: bytes) ?? false
        }
        let progress: @Sendable (MigrationStateRecord.Phase) async -> Void = { [weak self] phase in
            await self?.entered(phase)
        }
        runTask = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = await work(runner, budget, progress)
            await self?.finish(outcome)
        }
    }

    private func hasBudget(for phase: MigrationStateRecord.Phase, familyBytes: Int64) -> Bool {
        let needed = MigrationPhaseBudget.estimate(phase, familyBytes: familyBytes)
        let remaining = execution.remainingTime
        if remaining < needed {
            logger.info("Deferring \(phase.rawValue, privacy: .public): \(Int(remaining), privacy: .public) s left, \(Int(needed), privacy: .public) s needed.")
            return false
        }
        return true
    }

    private func entered(_ phase: MigrationStateRecord.Phase) {
        state = .pending(phase)
    }

    private func startProbe() {
        let hydration = self.hydration
        backgroundToken = execution.begin { [weak self] in self?.backgroundTimeExpired() }
        probeGeneration += 1
        let generation = probeGeneration
        runTask = Task.detached(priority: .userInitiated) { [weak self] in
            let eligibility = await hydration.probe()
            await self?.probeAnswered(eligibility, generation: generation)
        }
    }

    /// Plan 1.10 with WP6's answers: hydrate an eligible account's old zone,
    /// start empty when there is nothing to hydrate, ask again when unsure.
    private func probeAnswered(_ eligibility: HydrationProbe.Eligibility, generation: Int) {
        guard generation == probeGeneration, state == .probingCloud else { return }
        runTask = nil
        switch eligibility {
        case .ineligible(let reason):
            endBackgroundTime()
            logger.info("No iCloud data to hydrate (\(String(describing: reason), privacy: .public)).")
            probeAttempts = 0
            startEmptyRun(reason: MigrationCloudFacts.EmptyReason(reason))
        case .undetermined(let code):
            endBackgroundTime()
            probeAttempts += 1
            logger.notice("The iCloud check could not tell (\(code, privacy: .public)); asking again.")
            scheduleProbe()
        case .eligible(let account):
            probeAttempts = 0
            startHydration(account: account, generation: generation)
        }
    }

    private func startHydration(account: String, generation: Int) {
        let runID = UUID()
        let directory = environment.paths.run(runID).directory
        let hydration = self.hydration
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            MigrationRunner.excludeFromBackup(environment.paths.runsDirectory)
        } catch {
            endBackgroundTime()
            handleStartFailure(error)
            return
        }
        runTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<HydrationDriver.Outcome, HydrationDriver.Failure>
            do throws(HydrationDriver.Failure) {
                result = .success(try await hydration.hydrate(runDirectory: directory, account: account))
            } catch {
                result = .failure(error)
            }
            await self?.hydrationFinished(result, runID: runID, account: account, generation: generation)
        }
    }

    private func hydrationFinished(_ result: Result<HydrationDriver.Outcome, HydrationDriver.Failure>, runID: UUID,
                                   account: String, generation: Int) {
        let directory = environment.paths.run(runID).directory
        guard generation == probeGeneration, state == .probingCloud else {
            // Abandoned (continued without iCloud data, background time
            // ended): no state.json names this run, so its folder goes.
            try? FileManager.default.removeItem(at: directory)
            return
        }
        runTask = nil
        endBackgroundTime()
        switch result {
        case .success(let outcome):
            do {
                let record = try runner.startNewRun(kind: .oldZoneMirror, runID: runID, hydrationAccount: account)
                _ = try? environment.receipts.update { $0.sync.hydrationRounds += outcome.rounds }
                state = .pending(record.phase ?? .preflight)
                runIfPossible()
            } catch {
                handleStartFailure(error)
            }
        case .failure(.unknownRecordType):
            // Fails closed (plan 1.10): recorded like a run's failure, so it
            // survives a relaunch; Try Again probes afresh.
            do {
                var record = try runner.startNewRun(kind: .oldZoneMirror, runID: runID, hydrationAccount: account)
                record.state = .failed
                record.failure = .init(kind: .deterministic, code: .unknownRecordType, phase: .preflight)
                try environment.stateStore.save(record)
                _ = try? environment.receipts.update {
                    $0.outcome = .failed
                    $0.recordError(HydrationDriver.Failure.unknownRecordType, phase: .hydrate,
                                   kind: .deterministic, reason: .unknownRecordType)
                }
                failureOrigin = .run
                state = .failed(.deterministic, .unknownRecordType)
            } catch {
                handleStartFailure(error)
            }
        case .failure(.accountChanged), .failure(.oldZoneEmpty):
            // The answer changed under the hydration: ask again now.
            try? FileManager.default.removeItem(at: directory)
            runIfPossible()
        case .failure(.retryable):
            try? FileManager.default.removeItem(at: directory)
            probeAttempts += 1
            scheduleProbe()
        }
    }

    /// The probe again after `HydrationProbe.backoff`; the state stays
    /// `probingCloud` (Continue Without iCloud Data is offered meanwhile).
    private func scheduleProbe() {
        retryTask?.cancel()
        let delay = HydrationProbe.backoff(attempt: probeAttempts)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            self?.runIfPossible()
        }
    }

    /// An empty store (nothing to migrate or hydrate): origin `freshEmpty`,
    /// with the probe's reason (WP6 D4 looks again for `.noAccount`).
    private func startEmptyRun(reason: MigrationCloudFacts.EmptyReason) {
        do {
            let record = try runner.startNewRun(kind: .none, emptyReason: reason)
            state = .pending(record.phase ?? .import)
            runIfPossible()
        } catch {
            handleStartFailure(error)
        }
    }

    private func finish(_ outcome: MigrationRunOutcome) {
        runTask = nil
        endBackgroundTime()
        switch outcome {
        case .activated:
            guard let record = try? environment.stateStore.load() else {
                fail(.retryable, .io, origin: .launch)
                completeProcessingTask(false)
                return
            }
            open(record)
        case .failed(let failure):
            failureOrigin = .run
            if failure.code == .notReady {
                state = .waitingForFirstUnlock
            } else {
                fail(failure.kind, failure.code, origin: .run)
            }
        case .paused(let phase), .interrupted(let phase):
            state = .pending(phase)
            execution.scheduleProcessingTask()
        case .discarded:
            // A hydration that may not activate (account changed, handoff
            // appeared): state.json is gone, so this probes again.
            state = .resolving
            resolve()
            runIfPossible()
        case .activationPending(let failure):
            // Staging may already sit in the final store's place: only a
            // fresh resolution (roll forward from `activating`) may go on,
            // never a new run, and never Continue Without Older Trips.
            fail(failure.kind, failure.code, origin: .launch)
        case .crashed(let point):
            logger.error("Simulated crash at \(point.rawValue, privacy: .public).")
        }
        if runTask == nil { completeProcessingTask(isActive) }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = retryDelays[min(max(consecutiveRetryableFailures - 1, 0), retryDelays.count - 1)]
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTask = nil
            self?.runIfPossible()
        }
    }

    private func backgroundTimeExpired() {
        logger.notice("Background time expired during the migration.")
        // Cancel first: a run that marks its next phase after this record
        // sees the cancellation (`beginRunningPhase`), so one expiry never
        // counts again as a death in that phase.
        runTask?.cancel()
        if case .pending(let phase) = state {
            runner.recordInterruption(phase)
        }
        if state == .probingCloud {
            // Retire the probe or hydration in flight: a late answer must not
            // start work after the time ended. The next foreground or
            // processing task probes afresh.
            probeGeneration += 1
            runTask = nil
            retryTask?.cancel()
            retryTask = nil
        }
        endBackgroundTime()
        execution.scheduleProcessingTask()
    }

    private func endBackgroundTime() {
        if let token = backgroundToken {
            backgroundToken = nil
            execution.end(token)
        }
    }

    // MARK: Background processing task

    /// The `legacyMigration` BGProcessingTask: continue the run under it.
    func handleProcessingTask(_ task: some BackgroundRefreshTaskHandle) {
        let completion = BackgroundTaskCompletion()
        processingCompletion = { success in
            if let claimed = completion.claim(ranToEnd: success) { task.setTaskCompleted(success: claimed) }
        }
        task.expirationHandler = { [weak self] in
            completion.markExpired()
            Task { @MainActor in
                self?.backgroundTimeExpired()
                self?.completeProcessingTask(false)
            }
        }
        if !bootstrapped { bootstrap() }
        runIfPossible()
        if runTask == nil { completeProcessingTask(isActive) }
    }

    private func completeProcessingTask(_ success: Bool) {
        guard let completion = processingCompletion else { return }
        processingCompletion = nil
        completion(success)
    }

    // MARK: User actions

    /// Try Again. A run's deterministic failure starts a new run from the
    /// legacy family; a launch failure resolves again (the active store is
    /// opened again, never migrated over); a retryable one runs now.
    func retry() {
        retryTask?.cancel()
        guard case .failed(let kind, _) = state, runTask == nil else { return }
        if failureOrigin == .launch {
            resolve()
            runIfPossible()
            return
        }
        if kind == .retryable {
            runIfPossible()
            return
        }
        let previous = (try? environment.stateStore.load()) ?? nil
        do {
            let record: MigrationStateRecord
            if previous?.source?.kind == MigrationStateRecord.SourceKind.none {
                record = try runner.startNewRun(
                    kind: .none, continuedWithoutOlderTrips: previous?.continuedWithoutOlderTrips ?? false,
                    deferredProbe: previous?.deferredProbe ?? false, emptyReason: previous?.emptyReason)
            } else if let family = environment.locator.locate() {
                record = try runner.startNewRun(kind: family.kind)
            } else {
                // The source is gone (or was the cloud mirror): decide afresh.
                try? FileManager.default.removeItem(at: environment.stateStore.fileURL)
                resolve()
                runIfPossible()
                return
            }
            consecutiveRetryableFailures = 0
            state = .pending(record.phase ?? .preflight)
            runIfPossible()
        } catch {
            handleStartFailure(error)
        }
    }

    /// Continue Without Older Trips (after the destructive confirmation): an
    /// empty store goes through the normal activation; the legacy family,
    /// the run folders and anything in the store's place are kept.
    func continueWithoutOlderTrips() {
        guard canContinueWithoutOlderTrips, runTask == nil else { return }
        retryTask?.cancel()
        do {
            let record = try runner.startNewRun(kind: .none, continuedWithoutOlderTrips: true)
            consecutiveRetryableFailures = 0
            state = .pending(record.phase ?? .import)
            runIfPossible()
        } catch {
            handleStartFailure(error)
        }
    }

    /// Continue Without iCloud Data while probing (after its confirmation):
    /// an empty store, recorded as a deferred probe for WP6.
    func continueWithoutCloudData() {
        guard state == .probingCloud else { return }
        probeGeneration += 1
        runTask?.cancel()
        runTask = nil
        retryTask?.cancel()
        endBackgroundTime()
        do {
            let record = try runner.startNewRun(kind: .none, deferredProbe: true, emptyReason: .userContinued)
            state = .pending(record.phase ?? .import)
            runIfPossible()
        } catch {
            handleStartFailure(error)
        }
    }
}

// MARK: - Sync's side (WP6)

/// The swap's answer out of its gate unit.
nonisolated private struct RehydrationUnit: Sendable {
    var answer: RehydrationAnswer
    var settled: MigrationStateRecord?
}

nonisolated private enum RehydrationAnswer: Sendable {
    case notProceeding
    /// Delete All Data committed during the look.
    case wiped
    case userRowsPresent
    case swapped
    case failed(String)
    case crashed
}

extension LaunchCoordinator: MigrationSyncGate {
    /// What the activated store tells sync about its origin; nil until the
    /// store is active and attached (and for the test host, which never syncs).
    var cloudFacts: MigrationCloudFacts? {
        guard isActive, runner.container.isAttached, let record = activeRecord else { return nil }
        return Self.cloudFacts(for: record, paths: environment.paths)
    }

    nonisolated static func cloudFacts(for record: MigrationStateRecord, paths: MigrationPaths) -> MigrationCloudFacts {
        cloudFacts(for: record, runsDirectory: paths.runsDirectory)
    }

    nonisolated static func cloudFacts(for record: MigrationStateRecord, runsDirectory: URL) -> MigrationCloudFacts {
        let origin: MigrationCloudFacts.Origin
        if record.adoptedExisting {
            origin = .adoptedExisting
        } else {
            switch record.source?.kind {
            case .appGroup?, .appContainer?: origin = .legacyStore
            case .oldZoneMirror?: origin = .hydration
            case .none?, nil:
                origin = record.continuedWithoutOlderTrips ? .continuedWithoutOlderTrips
                    : record.deferredProbe ? .continuedWithoutICloudData : .freshEmpty
            }
        }
        let runDirectory = record.runID.map { MigrationPaths.run($0, in: runsDirectory).directory }
        let emptyReason: MigrationCloudFacts.EmptyReason? = switch origin {
        case .freshEmpty: record.emptyReason
        case .continuedWithoutICloudData: record.emptyReason ?? .userContinued
        default: nil
        }
        return MigrationCloudFacts(
            origin: origin,
            emptyReason: emptyReason,
            runID: record.runID?.uuidString,
            runDirectory: runDirectory,
            evidence: origin == .legacyStore ? record.mirroringEvidence : nil,
            hydrationAccount: origin == .hydration ? record.hydrationAccount : nil)
    }

    /// The cloud part of state.json, from the active record (read once at
    /// activation, updated on every save).
    func loadCloudState() -> MigrationCloudState {
        activeRecord?.cloud ?? MigrationCloudState()
    }

    /// Durable before it returns; a throw leaves the previous state.
    func saveCloudState(_ cloud: MigrationCloudState) throws {
        guard isActive, activeRecord != nil else { throw StoreError.notActive }
        // Unknowable legacy deletes go into store_meta first: they must
        // outlive state.json (`MigrationRunner.rebuiltRecord` reads them back).
        try cloud.legacyDeletesUnknown?.persist(in: runner.container)
        // Only the cloud part changes; the rest stays as the file has it.
        // A wipe's retirement saves some of it straight into the file
        // (`WipeRetirement.keepRunCopies`): a state loaded before never drops it.
        activeRecord = try environment.stateStore.update { record in
            record.cloud = cloud.keepingRetirementCopies(of: record.cloud)
        }
    }

    /// `loadCloudState`, with what a wipe's retirement saved into the file
    /// since this record was read (before it removed the run's files).
    func reloadCloudState() throws -> MigrationCloudState {
        let cached = loadCloudState()
        // Read only when the run's files could not be: always from the file.
        guard isActive, activeRecord != nil else { return cached }
        guard let onDisk = try environment.stateStore.load() else { throw StoreError.notActive }
        activeRecord?.cloud = cached.keepingRetirementCopies(of: onDisk.cloud)
        return loadCloudState()
    }

    /// WP6 D4: the one look in iCloud for a store that activated empty
    /// because no account was signed in (`mayHoldUnseenICloudData`). The
    /// hydration runs through the same strict pipeline as a fresh install's,
    /// in its own run folder with its own state and receipt, while the empty
    /// store stays active; the swap (`MigrationRunner.swapInRehydration`)
    /// happens in one gate unit, only if the closed store still holds no
    /// user rows, and is undone by any failure or relaunch before publishing.
    func rehydrateEmptyStore(account: String) async -> EmptyStoreRehydration {
        guard isActive, !rehydrating, attachRecovery == nil, let previous = activeRecord,
              runner.container.isAttached else { return .retryLater }
        guard Self.cloudFacts(for: previous, paths: environment.paths).mayHoldUnseenICloudData else {
            return .notNeeded(.nothingToHydrate)
        }
        rehydrating = true
        if reportsToSync { CloudSyncController.reportMigrationStore(.pending) }
        // The inbox captures every callback (an ongoing replay pauses) until
        // a store is attached again.
        await intake?.holdForStoreSwap()
        let token = execution.begin { [weak self] in self?.rehydrationTimeExpired() }
        rehydrationToken = token
        let result = await rehydrate(account: account, replacing: previous)
        if let token = rehydrationToken {
            rehydrationToken = nil
            execution.end(token)
        }
        rehydrating = false
        if simulatedCrash {
            // DEBUG: the process "died" mid-swap; the test relaunches.
            return result
        }
        if runner.container.isAttached {
            releaseAfterRehydration()
        } else {
            // Neither store could be attached: callbacks stay in the inbox
            // and sync stays held until one is.
            logger.critical("No store attached after the empty-store look; recovering.")
            recoverAttachment()
        }
        logger.info("Empty-store look in iCloud: \(String(describing: result), privacy: .public).")
        return result
    }

    private func releaseAfterRehydration() {
        intake?.release(.storeSwap)
        if reportsToSync {
            // A sync start that found no facts meanwhile waits for this.
            CloudSyncController.shared.migrationDidActivate()
        }
    }

    /// Attaches whatever state.json names (rolling an `activating` record
    /// forward or back first), with backoff, then releases the inbox and sync.
    private func recoverAttachment() {
        guard attachRecovery == nil else { return }
        let runner = self.runner
        let delays = retryDelays
        let gate = self.gate
        attachRecovery = Task { [weak self] in
            guard let record = await Self.settleAttachmentGated(runner, gate: gate, delays: delays) else { return }
            guard let self else { return }
            self.activeRecord = record
            self.attachRecovery = nil
            self.releaseAfterRehydration()
            self.logger.notice("Store attached again after the empty-store look.")
        }
    }

    /// The same container now reads another file: every query runs again.
    static func invalidateQueries(_ container: ModelContainer) {
        container.generations.bump(Set(StoreModelTypes.all.map { $0.entityName }))
    }

    private func rehydrationTimeExpired() {
        // Every step is safe to stop anywhere: the process may be suspended.
        logger.notice("Background time expired while looking in iCloud for an empty store.")
        if let token = rehydrationToken {
            rehydrationToken = nil
            execution.end(token)
        }
    }

    private func rehydrate(account: String, replacing previous: MigrationStateRecord) async -> EmptyStoreRehydration {
        // 1. Still empty (sync's own check ran before; writers may have run since).
        do {
            if try MigrationStartCheck.holdsUserRows(StoreSyncAdapter(container: runner.container)) {
                return .notNeeded(.userRowsPresent)
            }
        } catch {
            return .retryLater
        }
        // Never after Delete All Data: a wiped store never takes the old
        // zone back (its retirement may not have marked the zone yet). A
        // wipe that commits during the look (the probe and the hydration
        // take minutes) is caught inside the swap's unit.
        do {
            if try WipeReceipt.committed(in: runner.container) != nil { return .notNeeded(.nothingToHydrate) }
        } catch {
            return .retryLater
        }
        // 2. The probe, for this account.
        switch await hydration.probe() {
        case .ineligible(.handoffExists): return .notNeeded(.handoffExists)
        case .ineligible: return .notNeeded(.nothingToHydrate)
        case .undetermined: return .retryLater
        case .eligible(let probed):
            guard probed == account else { return .retryLater }
        }
        // 3. The hydration into a run folder of its own.
        let runID = UUID()
        let files = environment.paths.run(runID)
        let removeRun = { [environment] in
            // Only a folder a readable state does not name.
            let record: MigrationStateRecord?
            do { record = try environment.stateStore.load() } catch { return }
            var pending = record.map { [$0] } ?? []
            while let next = pending.popLast() {
                if next.runID == runID { return }
                pending += next.superseded ?? []
            }
            try? FileManager.default.removeItem(at: files.directory)
        }
        do {
            try FileManager.default.createDirectory(
                at: files.directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            MigrationRunner.excludeFromBackup(environment.paths.runsDirectory)
        } catch {
            return .retryLater
        }
        let outcome: HydrationDriver.Outcome
        do throws(HydrationDriver.Failure) {
            outcome = try await hydration.hydrate(runDirectory: files.directory, account: account)
        } catch {
            removeRun()
            switch error {
            case .oldZoneEmpty: return .notNeeded(.nothingToHydrate)
            case .unknownRecordType:
                // Fails closed: sync stays off rather than miss old-zone data.
                logger.critical("The old zone holds a record type this build does not know; sync waits.")
                return .retryLater
            case .accountChanged, .retryable: return .retryLater
            }
        }
        // 4. The strict pipeline, stopped verified before activation.
        let subRunner = runner.rehydrationRunner(for: files)
        do {
            _ = try subRunner.startNewRun(kind: .oldZoneMirror, runID: runID, hydrationAccount: account)
        } catch {
            removeRun()
            return .retryLater
        }
        let ran = await subRunner.execute(budget: { _, _ in true }, progress: { _ in }, stopBefore: .activate)
        guard case .paused(.activate) = ran, let verified = (try? subRunner.environment.stateStore.load()) ?? nil else {
            logger.error("The rehydration's pipeline did not verify (\(String(describing: ran), privacy: .public)).")
            removeRun()
            return .retryLater
        }
        // 5. Still the same account with no handoff: CloudKit, so before
        // the gate unit (never a network wait with every writer held). An
        // account change from here to the unit is caught locally.
        let accountChanged = OSAllocatedUnfairLock(initialState: false)
        let accountObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged, object: nil, queue: nil
        ) { _ in accountChanged.withLock { $0 = true } }
        defer { NotificationCenter.default.removeObserver(accountObserver) }
        guard case .proceed = await environment.activationGuard.recheck(verified) else {
            removeRun()
            return .retryLater
        }
        // 6. One gate unit, every bounded writer behind it: local checks
        // only (the account, a wipe since the start, state.json as it is
        // now), the swap, and one attempt to attach what state.json names.
        // A failed attach ends the unit; recovery goes on outside the gate.
        let runner = self.runner
        let previousID = previous.activatedStoreID
        let previousRun = previous.runID
        let unit: RehydrationUnit = await gate.runReturning(touching: .all) {
            let answer: RehydrationAnswer
            let current = try? runner.environment.stateStore.load()
            let wipeNow: UUID??
            do { wipeNow = .some(try WipeReceipt.committed(in: runner.container)?.id) } catch { wipeNow = .none }
            if accountChanged.withLock({ $0 }) {
                answer = .notProceeding
            } else if wipeNow != .some(nil) {
                // Delete All Data committed meanwhile (or can't be told):
                // the wiped store and its record stay.
                answer = .wiped
            } else if let current, current.state == .active, current.activatedStoreID == previousID,
                      current.runID == previousRun {
                // state.json as it is now (sync and retirement save into it
                // during the look), never the record from before.
                do {
                    switch try runner.swapInRehydration(verified, files: files, replacing: current) {
                    case .userRowsPresent: answer = .userRowsPresent
                    case .swapped:
                        answer = .swapped
                    }
                } catch is MigrationSimulatedCrash {
                    return RehydrationUnit(answer: .crashed, settled: nil)
                } catch {
                    answer = .failed(MigrationRunner.errorInfo(error, phase: .activate).domain)
                }
            } else {
                answer = .notProceeding
            }
            // Still inside the unit: the attached store is the one state.json
            // names (rolled back or forward first), so no queued writer meets
            // a mismatched store; one attempt, recovery outside.
            let settled = await LaunchCoordinator.settleAttachmentOnce(runner)
            if settled != nil {
                await MainActor.run { LaunchCoordinator.invalidateQueries(runner.container) }
            }
            return RehydrationUnit(answer: answer, settled: settled)
        }
        if case .crashed = unit.answer {
            // DEBUG: the process "died" here; the test relaunches.
            simulatedCrash = true
            return .retryLater
        }
        var attached = unit.settled
        if attached == nil {
            // The one attempt in the unit failed and the unit ended (writers
            // meet a detached store, which throws the retryable `notActive`;
            // the inbox and sync stay held). Again, one gate unit per try.
            logger.error("No store attached after the empty-store swap; trying again.")
            attached = await Self.settleAttachmentGated(runner, gate: gate, delays: retryDelays)
        }
        guard let settled = attached else {
            // Cancelled: recovery goes on (`rehydrateEmptyStore` → `recoverAttachment`).
            return .retryLater
        }
        activeRecord = settled
        if settled.runID == runID, settled.source?.kind == .oldZoneMirror {
            _ = try? environment.receipts.update { $0.sync.hydrationRounds += outcome.rounds }
            return .hydrated
        }
        switch unit.answer {
        case .userRowsPresent:
            // The hydrated run stays aside (never deleted while it holds a backup).
            return .notNeeded(.userRowsPresent)
        case .failed(let domain):
            logger.error("The rehydration swap failed (\(domain, privacy: .public)); the empty store stays.")
            removeRun()
            return .retryLater
        case .wiped:
            logger.notice("Delete All Data committed during the empty-store look; the hydration is dropped.")
            removeRun()
            return .retryLater
        case .notProceeding, .swapped, .crashed:
            removeRun()
            return .retryLater
        }
    }

    /// Until the attached store is the one state.json names
    /// (`settleAttachmentOnce`), with backoff: each attempt in a gate unit of
    /// its own and the waits between them outside it, so no writer meets a
    /// store being closed or reopened and none waits through the backoff.
    /// Nil only when cancelled.
    nonisolated static func settleAttachmentGated(
        _ runner: MigrationRunner, gate: PipelineGate, delays: [Duration]
    ) async -> MigrationStateRecord? {
        var attempt = 0
        while !Task.isCancelled {
            let record: MigrationStateRecord? = await gate.runReturning(touching: .all) {
                let record = await settleAttachmentOnce(runner)
                if record != nil { await MainActor.run { invalidateQueries(runner.container) } }
                return record
            }
            if let record { return record }
            attempt += 1
            try? await Task.sleep(for: delays.isEmpty ? .seconds(1) : delays[min(attempt - 1, delays.count - 1)])
        }
        return nil
    }

    /// One attempt: an `activating` record is rolled back or forward first
    /// (`execute`), a mismatched attachment is closed, then the active
    /// record's store is opened. The record whose store is attached, or nil.
    nonisolated static func settleAttachmentOnce(_ runner: MigrationRunner) async -> MigrationStateRecord? {
        var record = try? runner.environment.stateStore.load()
        if record?.state == .activating {
            if runner.container.isAttached { try? runner.container.closeForActivation() }
            _ = await runner.execute(budget: { _, _ in true }, progress: { _ in })
            record = try? runner.environment.stateStore.load()
        }
        guard let record, record.state == .active, let storeID = record.activatedStoreID else { return nil }
        if runner.container.isAttached {
            if (try? runner.container.storeID()) == storeID { return record }
            try? runner.container.closeForActivation()
        }
        // DEBUG: tests make opens fail here.
        let opens = (try? runner.environment.faults.hit(.rehydrateReopen)) != nil
        if opens, !runner.container.isAttached, case .success = runner.openActive(record) { return record }
        return nil
    }

    /// A Delete All Data retirement overrode an unresolved divergence
    /// (`WipeRetirement`): it is recorded resolved through `saveCloudState`
    /// (on the main actor, like every sync save, so neither overwrites the
    /// other). A running engine then records its own counts: the wipe
    /// resolved the divergences from before it, never one recorded since.
    func wipeResolvedDivergence() {
        guard isActive, activeRecord != nil else { return }
        var cloud = loadCloudState()
        if let divergence = cloud.divergence, divergence.unresolved > 0 {
            cloud.divergence = MigrationCloudState.Divergence(
                total: divergence.total, unresolved: 0, resolvedAt: .now)
            do {
                try saveCloudState(cloud)
            } catch {
                logger.error("Recording the divergence a wipe resolved failed: \((error as NSError).code, privacy: .public)")
            }
        }
        if reportsToSync {
            Task { await CloudSyncController.shared.wipeOverrodeDivergence() }
        }
    }
}

#if DEBUG
extension LaunchCoordinator {
    /// Waits until no run or probe is in flight (tests).
    func settleForTesting() async {
        while let task = runTask {
            await task.value
            await Task.yield()
        }
    }

    var hasPendingRetryForTesting: Bool { retryTask != nil }

    /// Waits for the work activation started for a committed wipe (the
    /// retirement and the cache clearing), so a test's own wipe never races it.
    func settleWipeLaunchWorkForTesting() async {
        for task in wipeLaunchTasks { await task.value }
    }
}
#endif

nonisolated enum BGProcessingTaskRequestFactory {
    static func make(identifier: String) -> BGProcessingTaskRequest {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        return request
    }
}
