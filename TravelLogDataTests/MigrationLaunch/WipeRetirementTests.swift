//
//  WipeRetirementTests.swift
//  TravelLogDataTests
//
//  WP7 acceptance (plan 1.11, 1.7): Delete All Data commits its wipe receipt
//  with the deletions, and only a committed receipt retires the update's
//  files (legacy families, run folders with the pre-update backup, the
//  update receipt). A rollback, a refused commit or a crash before the
//  commit retires nothing; a crash after it is finished by the next launch;
//  a second wipe retires again. Also: intents answer `.updating`, Spotlight
//  reads nothing until the store is active and then reindexes once, and a
//  pre-wipe record left in the location inbox is rejected after the wipe.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

nonisolated(unsafe) private var refuseWipeCommit = false

/// What the wipe's retirement effect saw.
@MainActor
private final class RetirementLog {
    var outcomes: [WipeRetirement.Outcome] = []
    var resolvedDivergences = 0
    var floorAtActivation: Date?
}

@MainActor
@Suite("Delete All Data retires the update's files", .serialized)
struct WipeRetirementTests {

    // MARK: Helpers

    /// An active device migrated from its App Group family; the app
    /// container also holds an older family with a photo checkpoint.
    private func activeDevice() async throws -> (MigrationDevice, LaunchCoordinator) {
        let device = try await MigrationDevice.make()
        try device.writeLegacyFamily(.appGroup)
        try device.writeLegacyFamily(.appContainer, seed: 5)
        try Data("{}".utf8).write(to: device.appSupport.appending(path: "TravelLog.store.photo-import-checkpoint.json"))
        let coordinator = await device.launch()
        try #require(coordinator.state == .active)
        // The launch's own retirement check runs detached: settled before
        // the test wipes, or it could retire the test's receipt first.
        await coordinator.settleWipeLaunchWorkForTesting()
        try #require(device.receipts.artifacts()?.preUpdateBackupURL != nil)
        return (device, coordinator)
    }

    private func defaults() throws -> (UserDefaults, String) {
        let suite = "WipeRetirementTests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func effects(_ device: MigrationDevice, _ log: RetirementLog) -> DataWipe.SideEffects {
        var effects = DataWipe.SideEffects.isolated
        let retirement = device.wipeRetirement
        let stateStore = device.stateStore
        effects.retireUpdateFiles = { receipt in
            let outcome = retirement.retire(receipt, stateStore: stateStore)
            log.outcomes.append(outcome)
            return outcome
        }
        effects.resolveDivergences = { log.resolvedDivergences += 1 }
        return effects
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    /// Every file the retirement owns, by name, with whether it exists.
    private func updateFiles(_ device: MigrationDevice) -> [String: Bool] {
        [
            "group store": exists(device.appGroup.appending(path: "TravelLog.store")),
            "group wal": exists(device.appGroup.appending(path: "TravelLog.store-wal")),
            "group support": exists(device.appGroup.appending(path: ".TravelLog_SUPPORT")),
            "container store": exists(device.appSupport.appending(path: "TravelLog.store")),
            "container shm": exists(device.appSupport.appending(path: "TravelLog.store-shm")),
            "container checkpoint": exists(device.appSupport.appending(path: "TravelLog.store.photo-import-checkpoint.json")),
            "runs": exists(device.migration.appending(path: "runs")),
            "receipt": exists(device.migration.appending(path: "receipt.json")),
        ]
    }

    private func expectAll(_ files: [String: Bool], _ present: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        for (name, exists) in files.sorted(by: { $0.key < $1.key }) {
            #expect(exists == present, "\(name)", sourceLocation: sourceLocation)
        }
    }

    /// Waits for the retirement the coordinator starts after activation.
    private func waitForRetirement(_ device: MigrationDevice, of id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if try device.state()?.retiredWipeID == id.uuidString { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("the launch did not finish the retirement")
    }

    // MARK: Committed wipe

    @Test func aCommittedWipeRetiresTheUpdateFilesAndHidesTheUpdateSection() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let storeID = try container.storeID()
        let log = RetirementLog()
        // Temp files killed writes left beside the receipt and state.json.
        let temps = [device.migration.appending(path: "receipt.json.sb-449fda71-xKgeo7"),
                     device.migration.appending(path: ".state.json.tmp-\(UUID().uuidString)")]
        for url in temps { try Data("partial".utf8).write(to: url) }

        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: effects(device, log)))
        for url in temps { #expect(!exists(url), "\(url.lastPathComponent)") }

        let receipt = try #require(try WipeReceipt.committed(in: container))
        #expect(log.outcomes == [.retired(receipt.id, overrodeDivergence: false)])
        #expect(log.resolvedDivergences == 0)
        expectAll(updateFiles(device), false)
        #expect(device.receipts.artifacts() == nil)
        #expect(device.removalPending && device.oldZoneRetired)
        // The store and its record stay; it is the wiped store.
        #expect(exists(device.finalStore))
        #expect(try device.tripCount(container) == 0)
        let record = try #require(try device.state())
        #expect(record.state == .active && record.retired)
        #expect(record.retiredWipeID == receipt.id.uuidString)

        // The next launch opens it by identity and owes nothing.
        let next = await device.launch()
        #expect(next.state == .active)
        #expect(try next.runner.container.storeID() == storeID)
        #expect(try device.tripCount(next.runner.container) == 0)
        #expect(device.wipeRetirement.retirePending(container: next.runner.container, stateStore: device.stateStore)
                == .alreadyRetired(receipt.id))
    }

    @Test func aSecondWipeGetsANewReceiptAndRetiresAgain() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let log = RetirementLog()
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: effects(device, log)))
        let first = try #require(try WipeReceipt.committed(in: container))

        // An older build ran again and left a family behind.
        try device.writeLegacyFamily(.appGroup, seed: 9)
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: effects(device, log)))
        let second = try #require(try WipeReceipt.committed(in: container))
        #expect(second.id != first.id)
        #expect(log.outcomes == [.retired(first.id, overrodeDivergence: false),
                                 .retired(second.id, overrodeDivergence: false)])
        expectAll(updateFiles(device), false)
        #expect(try device.state()?.retiredWipeID == second.id.uuidString)
    }

    // MARK: No commit, no retirement

    @Test func aWipeThatRollsBackLeavesNoReceiptAndRetiresNothing() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let log = RetirementLog()

        #expect(!DataWipe.execute(
            container: container, defaults: defaults, sideEffects: effects(device, log),
            beforeCommit: { throw CocoaError(.fileWriteUnknown) }))
        #expect(try WipeReceipt.committed(in: container) == nil)
        #expect(log.outcomes.isEmpty)
        expectAll(updateFiles(device), true)
        #expect(try device.tripCount(container) == 1)
        #expect(device.wipeRetirement.retirePending(container: container, stateStore: device.stateStore) == .noReceipt)
        #expect(try device.state()?.retiredWipeID == nil)
    }

    @Test func aCommitTheDatabaseRefusesLeavesNoReceipt() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let log = RetirementLog()
        try container.database.write { db in
            _ = sqlite3_commit_hook(db.handle, { _ in refuseWipeCommit ? 1 : 0 }, nil)
        }
        refuseWipeCommit = true
        defer { refuseWipeCommit = false }

        #expect(!DataWipe.execute(container: container, defaults: defaults, sideEffects: effects(device, log)))
        refuseWipeCommit = false
        #expect(try WipeReceipt.committed(in: container) == nil)
        #expect(log.outcomes.isEmpty)
        expectAll(updateFiles(device), true)
        #expect(try device.tripCount(container) == 1)
    }

    @Test func aCrashBeforeTheCommitRetiresNothingOnRelaunch() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let before = try device.familyHashes(.appGroup)
        // The wipe staged everything, then the process died before save().
        let context = coordinator.runner.container.mainContext
        for trip in try context.fetch(FetchDescriptor<Trip>()) { context.delete(trip) }
        context.stageMetaWrite(key: WipeReceipt.metaKey, value: WipeReceipt().sqlValue)

        let next = await device.launch()
        #expect(next.state == .active)
        #expect(try device.tripCount(next.runner.container) == 1)
        #expect(try WipeReceipt.committed(in: next.runner.container) == nil)
        #expect(device.wipeRetirement.retirePending(container: next.runner.container, stateStore: device.stateStore)
                == .noReceipt)
        expectAll(updateFiles(device), true)
        #expect(try device.familyHashes(.appGroup) == before)
        #expect(!device.removalPending && !device.oldZoneRetired)
        #expect(device.raisedFloor == nil)
        #expect(try device.state()?.retiredWipeID == nil)
    }

    @Test func aCrashAfterTheCommitFinishesTheRetirementOnRelaunch() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var crashing = DataWipe.SideEffects.isolated
        // The process dies right after the commit, before the retirement.
        crashing.retireUpdateFiles = { _ in .disabled }
        #expect(DataWipe.execute(container: coordinator.runner.container, defaults: defaults, sideEffects: crashing))
        let receipt = try #require(try WipeReceipt.committed(in: coordinator.runner.container))
        expectAll(updateFiles(device), true)

        // The launch's own check (the coordinator, after activation). The
        // acceptance floors are raised to the receipt before any activation
        // handler (the inbox drain) runs.
        let next = device.coordinator()
        let log = RetirementLog()
        next.onActivated { log.floorAtActivation = device.raisedFloor }
        next.bootstrap()
        next.runIfPossible()
        await next.settleForTesting()
        #expect(next.state == .active)
        #expect(log.floorAtActivation == receipt.committedAt)
        try await waitForRetirement(device, of: receipt.id)
        expectAll(updateFiles(device), false)
        #expect(device.removalPending && device.oldZoneRetired)
        #expect(try device.tripCount(next.runner.container) == 0)
        #expect(device.wipeRetirement.retirePending(container: next.runner.container, stateStore: device.stateStore)
                == .alreadyRetired(receipt.id))
    }

    @Test func aFileThatCannotBeRemovedLeavesTheRetirementOwed() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let log = RetirementLog()
        let path = device.appGroup.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }

        // Committed, but not everything could go: reported, and still owed.
        #expect(!DataWipe.execute(container: container, defaults: defaults, sideEffects: effects(device, log)))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        #expect(log.outcomes == [.incomplete(receipt.id)])
        #expect(exists(device.appGroup.appending(path: "TravelLog.store")))
        #expect(try device.state()?.retiredWipeID == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        #expect(device.wipeRetirement.retirePending(container: container, stateStore: device.stateStore)
                == .retired(receipt.id, overrodeDivergence: false))
        expectAll(updateFiles(device), false)
    }

    // MARK: Divergence and authority

    @Test func anExplicitWipeOverridesAnUnresolvedDivergence() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Recorded by sync through the coordinator, as in production.
        try coordinator.saveCloudState(MigrationCloudState(divergence: .init(total: 3, unresolved: 2, resolvedAt: nil)))
        let blocked = try #require(try device.state())
        // Anything but an explicit wipe keeps the files while it is unresolved.
        #expect(!WipeRetirement.mayRetire(blocked, explicitWipe: false))
        #expect(WipeRetirement.mayRetire(blocked, explicitWipe: true))

        let log = RetirementLog()
        let now = Date.now
        var wipeEffects = effects(device, log)
        wipeEffects.resolveDivergences = {
            log.resolvedDivergences += 1
            // The retirement wrote no cloud state, so a sync save from its
            // cache in between loses nothing.
            #expect((try? device.state())?.cloud?.divergence?.unresolved == 2)
            try? coordinator.saveCloudState(coordinator.loadCloudState())
            coordinator.wipeResolvedDivergence()
        }
        #expect(DataWipe.execute(container: coordinator.runner.container, defaults: defaults, sideEffects: wipeEffects))
        let receipt = try #require(try WipeReceipt.committed(in: coordinator.runner.container))
        #expect(log.outcomes == [.retired(receipt.id, overrodeDivergence: true)])
        #expect(log.resolvedDivergences == 1)
        expectAll(updateFiles(device), false)
        #expect(coordinator.loadCloudState().divergence?.unresolved == 0)
        let divergence = try #require(try device.state()?.cloud?.divergence)
        #expect(divergence.total == 3 && divergence.unresolved == 0)
        #expect((divergence.resolvedAt ?? .distantPast) >= now.addingTimeInterval(-1))
        #expect(try device.state()?.cloud?.blocksLegacyRetirement == false)
    }

    @Test func aRelaunchThatFinishesAWipeOverADivergenceResolvesItThroughSyncsState() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        try device.stateStore.update {
            $0.cloud = MigrationCloudState(divergence: .init(total: 1, unresolved: 1, resolvedAt: nil))
        }
        var crashing = DataWipe.SideEffects.isolated
        crashing.retireUpdateFiles = { _ in .disabled }
        #expect(DataWipe.execute(container: coordinator.runner.container, defaults: defaults, sideEffects: crashing))
        let receipt = try #require(try WipeReceipt.committed(in: coordinator.runner.container))

        let next = await device.launch()
        try await waitForRetirement(device, of: receipt.id)
        let deadline = ContinuousClock.now + .seconds(20)
        while next.loadCloudState().divergence?.unresolved != 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // Resolved through the coordinator: a later save keeps it resolved.
        #expect(next.loadCloudState().divergence?.unresolved == 0)
        try next.saveCloudState(next.loadCloudState())
        #expect(try device.state()?.cloud?.blocksLegacyRetirement == false)
        #expect(try device.state()?.retiredWipeID == receipt.id.uuidString)
    }

    @Test func retirementNeedsAnActiveStateRecord() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)
        let retirement = device.wipeRetirement

        #expect(retirement.retire(WipeReceipt(), stateStore: device.stateStore) == .refused(.noState))
        for state in [MigrationStateRecord.State.pending, .activating, .failed] {
            try device.stateStore.save(MigrationStateRecord(state: state))
            #expect(retirement.retire(WipeReceipt(), stateStore: device.stateStore) == .refused(.notActive))
        }
        try Data("not json".utf8).write(to: device.migration.appending(path: "state.json"))
        #expect(retirement.retire(WipeReceipt(), stateStore: device.stateStore) == .refused(.stateUnreadable))
        var off = retirement
        off.isEnabled = false
        #expect(off.retire(WipeReceipt(), stateStore: device.stateStore) == .disabled)
        #expect(try device.familyHashes(.appGroup) == before)
        #expect(!device.removalPending && !device.oldZoneRetired)
    }

    @Test func acceptanceFloorsOnlyRise() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let wipe = Date(timeIntervalSinceReferenceDate: 786_089_600)
        DataWipe.raiseAcceptanceFloors(to: wipe, defaults: defaults)
        #expect(defaults.object(forKey: VisitRecorder.acceptanceFloorKey) as? Date == wipe)
        #expect(defaults.object(forKey: PingRecorder.liveAcceptanceFloorKey) as? Date == wipe)
        let later = wipe.addingTimeInterval(60)
        defaults.set(later, forKey: PingRecorder.liveAcceptanceFloorKey)
        DataWipe.raiseAcceptanceFloors(to: wipe.addingTimeInterval(30), defaults: defaults)
        #expect(defaults.object(forKey: PingRecorder.liveAcceptanceFloorKey) as? Date == later)
        #expect(defaults.object(forKey: VisitRecorder.acceptanceFloorKey) as? Date == wipe.addingTimeInterval(30))
    }

    @Test func theReceiptRoundTripsAndANonReceiptAuthorizesNothing() {
        let receipt = WipeReceipt(id: UUID(), committedAt: Date(timeIntervalSinceReferenceDate: 786_089_600))
        #expect(WipeReceipt(sqlValue: receipt.sqlValue) == receipt)
        #expect(WipeReceipt(sqlValue: .text("{\"id\":\"nope\"}")) == nil)
        #expect(WipeReceipt(sqlValue: .integer(1)) == nil)
        #expect(WipeReceipt(sqlValue: .null) == nil)
    }

    // MARK: Inbox

    @Test func aPreWipeRecordLeftInTheInboxIsRejectedAfterTheWipe() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let inboxDirectory = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: inboxDirectory) }
        let intake = LocationIntake(
            inbox: LocationInbox(directory: inboxDirectory),
            pingRecorder: PingRecorder(modelContainer: container),
            visitRecorder: VisitRecorder(modelContainer: container), gate: .shared, defaults: defaults)
        intake.retryDelays = [.milliseconds(5)]
        // Held before the wipe (the drain had not reached them yet).
        await intake.handleLocations([InboxFixture.fix(0)])
        await intake.handleVisit(InboxFixture.visit(arrival: 600, departure: 1_800))
        #expect(!intake.inbox.isEmpty)

        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))

        let log = IntakeLog()
        intake.afterRecordBeforeCommitForTesting = { log.outcomes.append($0) }
        await intake.storeBecameActive()?.value
        #expect(log.outcomes == [.rejected(.beforeAcceptanceFloor), .rejected(.notRecorded)])
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<LocationPing>()) == 0)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<Visit>()) == 0)
        #expect(intake.mode == .live)
        #expect(intake.inbox.isEmpty)
    }

    // MARK: Intents

    @Test func intentsAnswerUpdatingWhileTheStoreIsNotActive() async throws {
        #expect(throws: IntentDataError.updating) {
            try IntentDataError.requirePersistentStore(false, mode: .migrationPending)
        }
        #expect(throws: IntentDataError.unavailable) {
            try IntentDataError.requirePersistentStore(false, mode: .inMemory(errorDescription: "test"))
        }
        try IntentDataError.requirePersistentStore(true, mode: .migrationPending)
        #expect(IntentDataError.mapped(StoreError.notActive, intent: "Test") as? IntentDataError == .updating)
        #expect(IntentDataError.mapped(StoreError.storeMissing, intent: "Test") as? IntentDataError == .unavailable)
        #expect(IntentDataError.updating.localizedStringResource.key == "app-intent.data-updating")
        #expect(IntentDataError.unavailable.localizedStringResource.key == "app-intent.data-unavailable")

        // A read of a detached store opens nothing and answers `.updating`.
        let url = TestSupport.temporaryStoreURL()
        let detached = ModelContainer(detachedFor: TestSupport.schema, configuration: ModelConfiguration(url: url))
        await #expect(throws: IntentDataError.updating) {
            _ = try await IntentDataError.detachedRead("Test", isPersistentStore: true) { _ in
                try TripEntityFetcher.allEntities(container: detached)
            }
        }
        #expect(!exists(url))
    }

    // MARK: Spotlight

    @Test func spotlightReadsNothingUntilActiveThenReindexesOnce() async throws {
        let suite = "WipeRetirementTests-spotlight-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let probe = SpotlightProbe()
        // The indexer gets its own handle on the suite, never the test's.
        let indexer = SpotlightIndexer(operations: probe.operations, defaults: UserDefaults(suiteName: suite)!)

        await indexer.refresh()
        #expect(probe.counts == SpotlightProbe.Counts())

        probe.activate()
        await indexer.refresh()
        #expect(probe.counts == SpotlightProbe.Counts(fetches: 1, deletes: 1, indexes: 1))
        await indexer.refresh()
        #expect(probe.counts == SpotlightProbe.Counts(fetches: 2, deletes: 1, indexes: 1))
    }
}

/// A Spotlight index that counts what the indexer did, with a switch for
/// whether the store is active.
private final class SpotlightProbe: @unchecked Sendable {
    struct Counts: Equatable {
        var fetches = 0
        var deletes = 0
        var indexes = 0
    }

    private let lock = NSLock()
    private var active = false
    private var _counts = Counts()

    var counts: Counts { lock.withLock { _counts } }
    func activate() { lock.withLock { active = true } }

    var operations: SpotlightIndexer.Operations {
        SpotlightIndexer.Operations(
            fetchEntities: {
                self.lock.withLock { self._counts.fetches += 1 }
                return [TripEntity(
                    id: TripEntityID(tripID: UUID(uuidString: "6F1C2A3B-0000-4000-8000-000000000001")!),
                    title: "Fixtureville", titleAliases: [], destinationSummary: "Fixtureville",
                    startDate: Date(timeIntervalSinceReferenceDate: 800_000_000), endDate: nil,
                    isOngoing: false, countryCodes: ["PT"], countryNames: ["Portugal"],
                    localities: ["Fixtureville"])]
            },
            deleteAllEntities: { self.lock.withLock { self._counts.deletes += 1 } },
            indexEntities: { _ in self.lock.withLock { self._counts.indexes += 1 } },
            isStoreActive: { self.lock.withLock { self.active } })
    }
}
