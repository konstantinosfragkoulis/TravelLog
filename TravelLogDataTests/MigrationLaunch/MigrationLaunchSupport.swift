//
//  MigrationLaunchSupport.swift
//  TravelLogDataTests
//
//  A scratch device for the launch coordinator and migration runner: an
//  App Group and an app container with a legacy family, the final store's
//  place, `LegacyMigration/`, fakes for the legacy reader and WP4's steps,
//  and fresh runners or coordinators over the same files (a relaunch).
//

import Foundation
import Testing
@testable import TravelLog

/// A legacy reader that never opens the file: version, manifest and
/// migration are recorded in plain files, so every phase runs without
/// Core Data. The migrated copy is changed in place (`migrated/` only).
nonisolated final class FakeLegacyReader: LegacyStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _version: Int
    private var _unknown: Bool
    private var _postManifestFailure: LegacyReadError?
    private(set) var migratedPaths: [String] = []

    /// Thrown by every post-migration manifest (the migrated copy never reads back).
    var postManifestFailure: LegacyReadError? {
        get { lock.withLock { _postManifestFailure } }
        set { lock.withLock { _postManifestFailure = newValue } }
    }

    init(version: Int = 21, unknown: Bool = false) {
        _version = version
        _unknown = unknown
    }

    var version: Int {
        get { lock.withLock { _version } }
        set { lock.withLock { _version = newValue } }
    }

    func detectVersion(storeAt url: URL) throws(LegacyReadError) -> Int {
        let (unknown, version) = lock.withLock { (_unknown, _version) }
        if unknown { throw .unknownSchema }
        return version
    }

    func writeManifest(storeAt url: URL, version: Int, to directory: URL) throws(LegacyReadError) -> [String: Int] {
        if directory.lastPathComponent == "manifest-post", let failure = postManifestFailure { throw failure }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{\"version\":\(version)}".utf8).write(to: directory.appending(path: "manifest.json"))
        } catch {
            throw .retryable(domain: NSCocoaErrorDomain, code: (error as NSError).code)
        }
        return ["Trip": 1]
    }

    func migrateWorkingCopy(at url: URL) throws(LegacyReadError) {
        do {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("+V21".utf8))
            try handle.close()
        } catch {
            throw .retryable(domain: NSCocoaErrorDomain, code: (error as NSError).code)
        }
        lock.withLock { migratedPaths.append(url.path(percentEncoded: false)) }
    }

    func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(LegacyReadError) -> OldZoneEvidenceSummary {
        .noMirroringTables
    }
}

/// WP4's steps: the builder writes a real v15 document (one trip), the
/// verifier checks the closed staging store holds it.
nonisolated final class FakeVerificationSteps: MigrationVerificationSteps, @unchecked Sendable {
    let document: Data
    private let lock = NSLock()
    private var _stagingFailure: MigrationStepError?
    private var _buildCalls = 0

    init(document: Data) {
        self.document = document
    }

    var stagingFailure: MigrationStepError? {
        get { lock.withLock { _stagingFailure } }
        set { lock.withLock { _stagingFailure = newValue } }
    }

    var buildCalls: Int { lock.withLock { _buildCalls } }

    func verifyStages(_ files: MigrationRunFiles, sourceVersion: Int) throws -> MigrationStepReport {
        MigrationStepReport(counts: ["Trip": 1])
    }

    func build(_ files: MigrationRunFiles, extras: BackupExtras) throws -> MigrationStepReport {
        lock.withLock { _buildCalls += 1 }
        try document.write(to: files.preUpdateBackup)
        try Data().write(to: files.buildArchive)
        return MigrationStepReport(counts: ["Trip": 1])
    }

    func verifyStaging(_ files: MigrationRunFiles) throws -> MigrationStepReport {
        if let failure = stagingFailure { throw failure }
        guard try ModelContainer.isPopulated(storeAt: files.stagingStore) else {
            throw MigrationStepError.verifyMismatch([.init(entity: "Trip", column: "_count")])
        }
        return MigrationStepReport(counts: ["Trip": 1])
    }
}

/// The process's background time, controlled by the test.
@MainActor
final class FakeBackgroundExecution: MigrationBackgroundExecution {
    var remainingTime: TimeInterval = .greatestFiniteMagnitude
    var begun = 0
    var ended = 0
    var scheduled = 0
    var expiration: (@MainActor () -> Void)?

    func begin(expiration: @escaping @MainActor () -> Void) -> Int {
        begun += 1
        self.expiration = expiration
        return begun
    }

    func end(_ token: Int) { ended += 1 }

    func scheduleProcessingTask() { scheduled += 1 }
}

final class FakeProcessingTask: BackgroundRefreshTaskHandle {
    var expirationHandler: (() -> Void)?
    var completions: [Bool] = []
    func setTaskCompleted(success: Bool) { completions.append(success) }
}

/// WP6's probe, hydration and recheck without CloudKit. A successful
/// hydration writes a `Mirror.store` family into `runs/<id>/source/`.
nonisolated final class FakeHydrationServices: HydrationServices, @unchecked Sendable {
    private let lock = NSLock()
    private var _eligibility: [HydrationProbe.Eligibility]
    private var _hydration: HydrationDriver.Failure?
    private var _rechecks: [HydrationProbe.Recheck] = []
    private(set) var probes = 0
    private(set) var hydrations = 0
    private(set) var rechecks = 0

    /// Answers in order; the last one repeats.
    init(_ eligibility: HydrationProbe.Eligibility...) {
        _eligibility = eligibility.isEmpty ? [.ineligible(.noAccount)] : eligibility
    }

    var hydrationFailure: HydrationDriver.Failure? {
        get { lock.withLock { _hydration } }
        set { lock.withLock { _hydration = newValue } }
    }

    /// Recheck answers in order; `.proceed` once they run out.
    func queueRechecks(_ answers: HydrationProbe.Recheck...) { lock.withLock { _rechecks += answers } }

    var counts: (probes: Int, hydrations: Int, rechecks: Int) { lock.withLock { (probes, hydrations, rechecks) } }

    /// How long each probe takes to answer.
    private var _probeDelay: Duration = .zero
    var probeDelay: Duration {
        get { lock.withLock { _probeDelay } }
        set { lock.withLock { _probeDelay = newValue } }
    }

    /// Runs while each probe is out (tests commit a wipe there).
    private var _onProbe: (@Sendable () async -> Void)?
    var onProbe: (@Sendable () async -> Void)? {
        get { lock.withLock { _onProbe } }
        set { lock.withLock { _onProbe = newValue } }
    }

    /// Runs while each hydration is out.
    private var _onHydrate: (@Sendable () async -> Void)?
    var onHydrate: (@Sendable () async -> Void)? {
        get { lock.withLock { _onHydrate } }
        set { lock.withLock { _onHydrate = newValue } }
    }

    func probe() async -> HydrationProbe.Eligibility {
        let delay = probeDelay
        if delay > .zero { try? await Task.sleep(for: delay) }
        await onProbe?()
        return lock.withLock {
            probes += 1
            return _eligibility.count > 1 ? _eligibility.removeFirst() : _eligibility[0]
        }
    }

    func hydrate(runDirectory: URL, account: String) async throws(HydrationDriver.Failure) -> HydrationDriver.Outcome {
        let failure = lock.withLock { () -> HydrationDriver.Failure? in
            hydrations += 1
            return _hydration
        }
        if let failure { throw failure }
        await onHydrate?()
        let source = runDirectory.appending(path: "source", directoryHint: .isDirectory)
        do {
            let support = source.appending(path: ".Mirror_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            var main = Data("SQLite format 3\0".utf8)
            main.append(Data(repeating: 9, count: 4_096))
            try main.write(to: source.appending(path: "Mirror.store"))
            try Data(repeating: 8, count: 2_048).write(to: source.appending(path: "Mirror.store-wal"))
            try Data(repeating: 7, count: 256).write(to: support.appending(path: "asset-1"))
        } catch {
            throw .retryable(reason: "write")
        }
        return HydrationDriver.Outcome(
            storeURL: source.appending(path: "Mirror.store"),
            capture: .empty(account: account, at: Date(timeIntervalSinceReferenceDate: 786_089_600)), rounds: 2)
    }

    /// Runs before each recheck answers (tests write to the store there).
    private var _onRecheck: (@Sendable () async -> Void)?
    var onRecheck: (@Sendable () async -> Void)? {
        get { lock.withLock { _onRecheck } }
        set { lock.withLock { _onRecheck = newValue } }
    }

    func recheckBeforeActivation(hydratedAccount: String) async -> HydrationProbe.Recheck {
        await onRecheck?()
        return lock.withLock {
            rechecks += 1
            return _rechecks.isEmpty ? .proceed : _rechecks.removeFirst()
        }
    }
}

/// One scratch device. `runner()` and `coordinator()` make a new container
/// each time: a relaunch over the same files.
final class MigrationDevice: @unchecked Sendable {
    let root: URL
    let appGroup: URL
    let appSupport: URL
    let migration: URL
    let finalStore: URL
    let faults = MigrationFaults()
    let legacy: FakeLegacyReader
    let steps: FakeVerificationSteps
    private let reconciliationSuite = "MigrationLaunch-queue-\(UUID().uuidString)"
    private let aliasSuite = "MigrationLaunch-alias-\(UUID().uuidString)"
    private let lock = NSLock()
    private var containers: [ModelContainer] = []
    var removalPending = false
    var freeSpace: Int64 = 100_000_000_000

    init(legacy: FakeLegacyReader = FakeLegacyReader(), document: Data) throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "MigrationLaunch-\(UUID().uuidString)", directoryHint: .isDirectory)
        appGroup = root.appending(path: "AppGroup/Library/Application Support", directoryHint: .isDirectory)
        appSupport = root.appending(path: "AppContainer/Library/Application Support", directoryHint: .isDirectory)
        migration = appSupport.appending(path: "LegacyMigration", directoryHint: .isDirectory)
        finalStore = appSupport.appending(path: "TravelLog.sqlite")
        for directory in [appGroup, appSupport] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        self.legacy = legacy
        steps = FakeVerificationSteps(document: document)
    }

    /// A one-trip v15 document, as WP4's builder would write it.
    static func oneTripDocument() async throws -> Data {
        let source = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(source)
        let trip = Trip(startDate: Date(timeIntervalSinceReferenceDate: 786_089_600))
        trip.customName = "Fixtureville"
        context.insert(trip)
        try context.save()
        return try await ExportSnapshotter(modelContainer: source).exportData(BackupExtras())
    }

    static func make(legacy: FakeLegacyReader = FakeLegacyReader()) async throws -> MigrationDevice {
        try MigrationDevice(legacy: legacy, document: try await oneTripDocument())
    }

    var locator: LegacySourceLocator {
        let flag = removalPending
        return LegacySourceLocator(appGroupSupportDirectory: appGroup, appSupportDirectory: appSupport,
                                   removalPending: { flag })
    }

    var stateStore: MigrationStateStore {
        MigrationStateStore(directory: migration, finalStoreURL: finalStore)
    }

    var receipts: MigrationReceiptStore { MigrationReceiptStore(directory: migration) }

    /// Set by a wipe retirement (KVS `legacyMigration.oldZoneRetired_v1`).
    var oldZoneRetired = false
    /// The acceptance floor a launch raised from a committed wipe receipt.
    var raisedFloor: Date?
    /// What a launch replays for a wipe the app ended in (nothing by default).
    nonisolated(unsafe) var wipeReplay: WipeReplay?

    /// Delete All Data's retirement over this device's files; it marks
    /// `removalPending`, `oldZoneRetired` and `raisedFloor` here.
    /// While true, reading the committed wipe receipt fails.
    let wipeReceiptUnreadable = LocationLockBox(false)

    var wipeRetirement: WipeRetirement {
        let unreadable = wipeReceiptUnreadable
        return WipeRetirement(
            locator: locator, receipts: receipts,
            markLegacyStoreRemovalPending: { [weak self] in self?.removalPending = true },
            markOldZoneRetired: { [weak self] in self?.oldZoneRetired = true },
            raiseAcceptanceFloors: { [weak self] in self?.raisedFloor = $0 },
            readCommittedReceipt: { container in
                if unreadable.value { throw POSIXError(.EIO) }
                return try WipeReceipt.committedAtActivation(in: container)
            })
    }

    func environment(legacyReader: (any LegacyStoreReading)? = nil,
                     steps: (any MigrationVerificationSteps)? = nil,
                     activationGuard: any ActivationGuarding = AllowActivation()) -> MigrationEnvironment {
        let reconciliationSuite = reconciliationSuite
        let aliasSuite = aliasSuite
        let queue = root.appending(path: "RemovedTrips", directoryHint: .isDirectory)
        let space = freeSpace
        return MigrationEnvironment(
            paths: MigrationPaths(root: migration, finalStore: finalStore),
            locator: locator,
            stateStore: stateStore,
            receipts: receipts,
            legacy: legacyReader ?? legacy,
            steps: steps ?? self.steps,
            activationGuard: activationGuard,
            faults: faults,
            deviceClass: .phone,
            freeSpace: { _ in space },
            stabilityInterval: .zero,
            extras: { BackupExtras() },
            prepareImporter: { importer in
                await importer.setReconciliationDefaultsSuiteForTesting(reconciliationSuite)
                await importer.setHomeAliasDefaultsSuiteForTesting(aliasSuite)
                await importer.setRemovedTripsDirectoryForTesting(queue)
            })
    }

    func container() -> ModelContainer {
        let container = ModelContainer(detachedFor: TestSupport.schema, configuration: ModelConfiguration(url: finalStore))
        lock.withLock { containers.append(container) }
        return container
    }

    func runner(_ environment: MigrationEnvironment? = nil) -> MigrationRunner {
        MigrationRunner(environment: environment ?? self.environment(), container: container())
    }

    /// The previous "process" is gone: its connections close.
    func closeAll() {
        for container in lock.withLock({ containers }) where container.isAttached {
            try? container.closeForActivation()
        }
    }

    @MainActor
    func coordinator(execution: FakeBackgroundExecution = FakeBackgroundExecution(),
                     environment: MigrationEnvironment? = nil,
                     hydration: any HydrationServices = FakeHydrationServices()) -> LaunchCoordinator {
        closeAll()
        // As in production: hydrated runs are rechecked through the same services.
        let environment = environment ?? self.environment(activationGuard: HydrationActivationGuard(services: hydration))
        let coordinator = LaunchCoordinator(
            runner: runner(environment), hydration: hydration, wipeRetirement: wipeRetirement,
            wipeReplay: wipeReplay ?? .none, execution: execution)
        coordinator.retryDelays = [.seconds(3_600)]
        return coordinator
    }

    /// Bootstraps a coordinator, runs whatever it starts, and waits.
    @MainActor
    @discardableResult
    func launch(execution: FakeBackgroundExecution = FakeBackgroundExecution(),
                environment: MigrationEnvironment? = nil,
                hydration: any HydrationServices = FakeHydrationServices()) async -> LaunchCoordinator {
        let coordinator = coordinator(execution: execution, environment: environment, hydration: hydration)
        coordinator.bootstrap()
        coordinator.runIfPossible()
        await coordinator.settleForTesting()
        return coordinator
    }

    // MARK: Legacy family

    func familyDirectory(_ kind: MigrationStateRecord.SourceKind) -> URL {
        kind == .appGroup ? appGroup : appSupport
    }

    /// A family with a WAL, an SHM and one external-storage file.
    func writeLegacyFamily(_ kind: MigrationStateRecord.SourceKind = .appGroup, seed: UInt8 = 1) throws {
        let directory = familyDirectory(kind)
        var main = Data("SQLite format 3\0".utf8)
        main.append(Data(repeating: seed, count: 8_192))
        try main.write(to: directory.appending(path: "TravelLog.store"))
        try Data(repeating: seed &+ 1, count: 4_096).write(to: directory.appending(path: "TravelLog.store-wal"))
        try Data(repeating: 0, count: 1_024).write(to: directory.appending(path: "TravelLog.store-shm"))
        let external = directory.appending(path: ".TravelLog_SUPPORT/_EXTERNAL_DATA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try Data(repeating: seed &+ 2, count: 512).write(to: external.appending(path: "blob-1"))
    }

    /// Copies a real fixture's family (unzipped) into place.
    func installFixture(_ fixture: URL) throws -> MigrationStateRecord.SourceKind {
        let fm = FileManager.default
        for (sub, kind) in [("AppGroup", MigrationStateRecord.SourceKind.appGroup), ("AppContainer", .appContainer)] {
            let from = fixture.appending(path: "\(sub)/Library/Application Support", directoryHint: .isDirectory)
            guard fm.fileExists(atPath: from.appending(path: "TravelLog.store").path(percentEncoded: false)) else { continue }
            for name in try fm.contentsOfDirectory(atPath: from.path(percentEncoded: false)) {
                try fm.copyItem(at: from.appending(path: name), to: familyDirectory(kind).appending(path: name))
            }
            return kind
        }
        throw CocoaError(.fileNoSuchFile)
    }

    /// Name -> sha256 of every family member (the legacy family must never change).
    func familyHashes(_ kind: MigrationStateRecord.SourceKind = .appGroup) throws -> [String: String] {
        let family = LegacyFamily(kind: kind, directory: familyDirectory(kind))
        var hashes: [String: String] = [:]
        for name in family.existingMembers() {
            hashes[name] = try MigrationRunner.hash(family.directory.appending(path: name)).sha256
        }
        return hashes
    }

    func tripCount(_ container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Trip>())
    }

    func state() throws -> MigrationStateRecord? {
        try stateStore.load()
    }

    var finalStoreExists: Bool {
        FileManager.default.fileExists(atPath: finalStore.path(percentEncoded: false))
    }

    /// Makes a store at the final place: empty (store_meta only) or with a trip.
    /// A user row written through the app's live container.
    static func insertTrip(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        context.insert(Trip(startDate: Date(timeIntervalSinceReferenceDate: 786_100_000)))
        try context.save()
    }

    func writeFinalStore(populated: Bool) throws {
        let container = try ModelContainer(for: TestSupport.schema, configurations: [ModelConfiguration(url: finalStore)])
        if populated {
            let context = ModelContext(container)
            context.insert(Trip(startDate: Date(timeIntervalSinceReferenceDate: 786_000_000)))
            try context.save()
        }
        try container.closeForActivation()
    }

    func cleanUp() {
        closeAll()
        UserDefaults(suiteName: reconciliationSuite)?.removePersistentDomain(forName: reconciliationSuite)
        UserDefaults(suiteName: aliasSuite)?.removePersistentDomain(forName: aliasSuite)
        try? FileManager.default.removeItem(at: root)
    }
}
