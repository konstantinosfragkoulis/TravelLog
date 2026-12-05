//
//  EmptyStoreRehydrationTests.swift
//  TravelLogDataTests
//
//  WP6 D4 on the coordinator's side: why a store activated empty
//  (`emptyReason`), the one look in iCloud for a store that activated empty
//  without an account (`rehydrateEmptyStore`), its swap and its restart
//  convergence, abandoned hydration folders, and the activation boundary
//  under unreadable or unwritable state.
//

import CloudKit
import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Launch coordinator: empty-store rehydration", .serialized)
struct EmptyStoreRehydrationTests {

    /// A store that activated empty because no account was signed in; the
    /// next probe finds `_owner`'s old zone.
    private func emptyWithoutAccount(
        _ device: MigrationDevice, _ cloud: FakeHydrationServices
    ) async throws -> LaunchCoordinator {
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .active)
        let facts = try #require(coordinator.cloudFacts)
        #expect(facts.origin == .freshEmpty && facts.emptyReason == .noAccount && facts.mayHoldUnseenICloudData)
        return coordinator
    }

    private func storeID(_ device: MigrationDevice) throws -> UUID? {
        try MigrationRunner.inspectMeta(device.finalStore).storeID
    }

    private func runFolders(_ device: MigrationDevice) -> Set<String> {
        let runs = MigrationPaths(root: device.migration, finalStore: device.finalStore).runsDirectory
        return Set((try? FileManager.default.contentsOfDirectory(atPath: runs.path(percentEncoded: false))) ?? [])
    }

    // MARK: Why a store activated empty

    @Test func emptyActivationsRecordWhy() async throws {
        let none = try await MigrationDevice.make()
        defer { none.cleanUp() }
        let empty = await none.launch(hydration: FakeHydrationServices(.ineligible(.oldZoneEmpty)))
        #expect(empty.cloudFacts?.emptyReason == .oldZoneEmpty)
        #expect(empty.cloudFacts?.mayHoldUnseenICloudData == false)
        #expect(try none.state()?.emptyReason == .oldZoneEmpty)

        let continued = try await MigrationDevice.make()
        defer { continued.cleanUp() }
        let coordinator = await continued.launch(hydration: FakeHydrationServices(.undetermined(code: 3)))
        coordinator.continueWithoutCloudData()
        await coordinator.settleForTesting()
        #expect(coordinator.cloudFacts?.origin == .continuedWithoutICloudData)
        #expect(coordinator.cloudFacts?.emptyReason == .userContinued)

        // Never for a store with data.
        let legacy = try await MigrationDevice.make()
        defer { legacy.cleanUp() }
        try legacy.writeLegacyFamily(.appGroup)
        #expect(await legacy.launch().cloudFacts?.emptyReason == nil)
    }

    // MARK: The look

    @Test func anEmptyStoreIsReplacedByTheHydratedOne() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let previous = try #require(try device.state())
        let receiptRun = device.receipts.load()?.runID
        try coordinator.saveCloudState(MigrationCloudState(handoff: .notApplicable))

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        #expect(coordinator.state == .active)
        #expect(coordinator.runner.container.isAttached)
        #expect(try device.tripCount(coordinator.runner.container) == 1)
        let facts = try #require(coordinator.cloudFacts)
        #expect(facts.origin == .hydration && facts.hydrationAccount == "_owner" && facts.emptyReason == nil)

        let record = try #require(try device.state())
        #expect(record.state == .active && record.source?.kind == .oldZoneMirror)
        #expect(record.superseded == [previous.withCloud(MigrationCloudState(handoff: .notApplicable))])
        #expect(record.cloud == MigrationCloudState(handoff: .notApplicable))
        #expect(MigrationStoreReceipt(meta: try MigrationRunner.inspectMeta(device.finalStore))?.runID == record.runID)
        // The update's receipt is still the update's; the rounds are added.
        #expect(device.receipts.load()?.runID == receiptRun)
        #expect(device.receipts.load()?.sync.hydrationRounds == 2)
        // The empty store is kept aside in the run folder.
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(try #require(record.runID))
        #expect(FileManager.default.fileExists(
            atPath: files.replaced.appending(path: device.finalStore.lastPathComponent).path(percentEncoded: false)))

        let next = await device.launch(hydration: cloud)
        #expect(next.state == .active)
        #expect(next.cloudFacts?.origin == .hydration)
        #expect(try device.tripCount(next.runner.container) == 1)
    }

    @Test func onlyAStoreThatNeverLookedIsLookedAt() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.oldZoneEmpty), .eligible(account: "_owner"))
        let coordinator = await device.launch(hydration: cloud)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .notNeeded(.nothingToHydrate))
        #expect(cloud.counts.probes == 1 && cloud.counts.hydrations == 0)
    }

    @Test func aStoreWithUserRowsIsNeverReplaced() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        try MigrationDevice.insertTrip(coordinator.runner.container)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .notNeeded(.userRowsPresent))
        #expect(cloud.counts.hydrations == 0)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
    }

    @Test func aUserRowWrittenDuringTheLookKeepsTheEmptyStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let before = try storeID(device)
        let container = coordinator.runner.container
        // The person adds a trip while the hydration runs.
        cloud.onRecheck = { await MainActor.run { try? MigrationDevice.insertTrip(container) } }

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .notNeeded(.userRowsPresent))
        #expect(coordinator.runner.container.isAttached)
        #expect(try storeID(device) == before)
        #expect(try device.tripCount(coordinator.runner.container) == 1)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
        #expect(try device.state()?.superseded == nil)
    }

    @Test func probeAndHydrationAnswersSettleOrWait() async throws {
        let answers: [(HydrationProbe.Eligibility, HydrationDriver.Failure?, EmptyStoreRehydration)] = [
            (.ineligible(.handoffExists), nil, .notNeeded(.handoffExists)),
            (.ineligible(.oldZoneRetired), nil, .notNeeded(.nothingToHydrate)),
            (.undetermined(code: 4), nil, .retryLater),
            (.eligible(account: "_someoneElse"), nil, .retryLater),
            (.eligible(account: "_owner"), .oldZoneEmpty, .notNeeded(.nothingToHydrate)),
            (.eligible(account: "_owner"), .unknownRecordType, .retryLater),
            (.eligible(account: "_owner"), .retryable(reason: "network"), .retryLater),
        ]
        for (eligibility, failure, expected) in answers {
            let device = try await MigrationDevice.make()
            defer { device.cleanUp() }
            let cloud = FakeHydrationServices(.ineligible(.noAccount), eligibility)
            let coordinator = try await emptyWithoutAccount(device, cloud)
            let before = try storeID(device)
            let folders = runFolders(device)
            cloud.hydrationFailure = failure
            #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == expected, "\(eligibility)")
            #expect(try storeID(device) == before)
            #expect(coordinator.cloudFacts?.origin == .freshEmpty)
            #expect(runFolders(device) == folders, "a failed look leaves no run folder")
        }
    }

    @Test func aRecheckThatDoesNotProceedKeepsTheEmptyStore() async throws {
        for answer in [HydrationProbe.Recheck.discard(.handoffAppeared), .retry(code: 4)] {
            let device = try await MigrationDevice.make()
            defer { device.cleanUp() }
            let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
            let coordinator = try await emptyWithoutAccount(device, cloud)
            let before = try storeID(device)
            cloud.queueRechecks(answer)
            #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .retryLater)
            #expect(try storeID(device) == before)
            #expect(coordinator.cloudFacts?.origin == .freshEmpty)
        }
    }

    @Test func aPublishErrorPutsTheEmptyStoreBackAtOnce() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let previous = try #require(try device.state())
        let before = try storeID(device)
        device.faults.arm(.activateAfterAside, .fail(POSIXError(.EIO)))

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .retryLater)
        #expect(coordinator.runner.container.isAttached)
        #expect(try storeID(device) == before)
        #expect(try device.state() == previous)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
        // And the look can be made again.
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
    }

    @Test func aWriterQueuedBehindTheSwapLandsInTheHydratedStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let container = coordinator.runner.container
        let gate = coordinator.gate
        let queued = LocationLockBox<Task<Bool, Never>?>(nil)
        // Submitted while the swap holds the gate (the empty store is
        // closed): it runs after it.
        device.faults.arm(.rehydrateAfterClose, .call {
            queued.value = Task {
                await gate.runReturning(touching: .all) {
                    await MainActor.run { (try? MigrationDevice.insertTrip(container)) != nil }
                }
            }
        })
        let generation = container.generations.value(for: Trip.entityName)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        #expect(await queued.value?.value == true)
        #expect(try device.tripCount(container) == 2)
        // Queries over the same container run again.
        #expect(container.generations.value(for: Trip.entityName) > generation)
    }

    @Test func theRecheckNeverHoldsTheGate() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let gate = coordinator.gate
        let ranDuringRecheck = LocationLockBox(false)
        // A gated writer started during the (network) recheck runs at once.
        cloud.onRecheck = {
            let writer = Task { await gate.run { ranDuringRecheck.value = true } }
            let deadline = ContinuousClock.now + .seconds(5)
            while !ranDuringRecheck.value, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
            _ = writer
        }
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        #expect(ranDuringRecheck.value)
    }

    @Test func anAccountChangeWhileTheSwapWaitsForTheGateKeepsTheEmptyStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let before = try storeID(device)
        let previous = try #require(try device.state())
        let release = LocationLockBox(false)
        let blocker = Task { await coordinator.gate.run { while !release.value { try? await Task.sleep(for: .milliseconds(5)) } } }
        let look = Task { await coordinator.rehydrateEmptyStore(account: "_owner") }
        let deadline = ContinuousClock.now + .seconds(10)
        while cloud.counts.rechecks == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        // The recheck passed; the account changes while the swap waits.
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        release.value = true
        await blocker.value
        #expect(await look.value == .retryLater)
        #expect(try storeID(device) == before)
        #expect(try device.state() == previous)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
    }

    @Test func theSwapCarriesTheStateAsItIsAtTheSwap() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        // Sync saves into state.json while the look runs (final review J).
        let saved = MigrationCloudState(handoff: .notApplicable)
        cloud.onHydrate = { await MainActor.run { try? coordinator.saveCloudState(saved) } }
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        let record = try #require(try device.state())
        #expect(record.cloud == saved)
        #expect(record.superseded?.first?.cloud == saved)
    }

    @Test func anUnreadableStateKeepsAHydratedStoreAsAHydration() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        let runID = try #require(try device.state()?.runID)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)

        let next = await device.launch(hydration: cloud)
        #expect(next.state == .active)
        #expect(try device.tripCount(next.runner.container) == 1)
        let facts = try #require(next.cloudFacts)
        #expect(facts.origin == .hydration && facts.runID == runID.uuidString)
        #expect(!facts.initialHandoff.isFinal)
    }

    @Test func anUnreadableStateBeforeTheLookStillLooksOnce() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        _ = try await emptyWithoutAccount(device, cloud)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)

        let next = await device.launch(hydration: cloud)
        #expect(next.state == .active)
        let facts = try #require(next.cloudFacts)
        #expect(facts.origin == .freshEmpty && facts.mayHoldUnseenICloudData)
        #expect(await next.rehydrateEmptyStore(account: "_owner") == .hydrated)
    }

    @Test func anUnreadableStateAfterContinuingWithoutKeepsThatChoice() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let coordinator = await device.launch(hydration: FakeHydrationServices(.undetermined(code: 3)))
        coordinator.continueWithoutCloudData()
        await coordinator.settleForTesting()
        let original = try #require(coordinator.cloudFacts)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)

        let next = await device.launch()
        #expect(next.state == .active)
        let facts = try #require(next.cloudFacts)
        #expect(facts.origin == original.origin && facts.emptyReason == original.emptyReason)
    }

    @Test func aStoreWithADeletionIsNeverReplaced() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        // No entity rows, but a deletion not yet sent (final review, Sol round 3).
        try coordinator.runner.container.database.write {
            _ = try $0.run(
                "INSERT INTO \"sync_tombstone\" (\"entity\", \"id\", \"deleted_at\", \"generation\") VALUES (?, ?, ?, ?)",
                [.text("Trip"), UUID().sqlValue, .real(Date.now.timeIntervalSince1970), .integer(1)])
        }
        let before = try storeID(device)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .notNeeded(.userRowsPresent))
        #expect(try storeID(device) == before)
        #expect(try coordinator.runner.container.database.read { try $0.scalarInt("SELECT COUNT(*) FROM \"sync_tombstone\"") } == 1)
    }

    @Test func aWipeBeforeTheLookMeansNoLook() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let suite = "EmptyStoreRehydration-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Committed, its retirement not yet run (the old zone not marked).
        #expect(DataWipe.execute(container: coordinator.runner.container, defaults: defaults, sideEffects: .isolated))
        let before = try storeID(device)
        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .notNeeded(.nothingToHydrate))
        #expect(cloud.counts.probes == 1 && cloud.counts.hydrations == 0)
        #expect(try storeID(device) == before)
    }

    // MARK: Delete All Data during the look (final review E)

    @Test(arguments: [false, true])
    func aWipeDuringTheLookIsNeverUndoneByTheSwap(duringHydration: Bool) async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let container = coordinator.runner.container
        let before = try storeID(device)
        let previous = try #require(try device.state())
        let folders = runFolders(device)
        let suite = "EmptyStoreRehydration-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = coordinator.gate
        let wiped = LocationLockBox(false)
        let wipe: @Sendable () async -> Void = {
            guard !wiped.value else { return }
            wiped.value = await gate.runReturning(touching: .all) {
                await MainActor.run {
                    guard let defaults = UserDefaults(suiteName: suite) else { return false }
                    return DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated)
                }
            }
        }
        if duringHydration { cloud.onHydrate = wipe } else { cloud.onProbe = wipe }

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .retryLater)
        #expect(wiped.value)
        #expect(cloud.counts.hydrations == 1)
        // The wiped store and its record stay, with the wipe's receipt.
        #expect(try storeID(device) == before)
        #expect(try device.state() == previous)
        #expect(try WipeReceipt.committed(in: container) != nil)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
        #expect(container.isAttached)
        // The hydration's folder went.
        #expect(runFolders(device) == folders)
    }

    @Test func aStoreThatDoesNotReopenAtOnceIsAttachedOutsideTheSwapsUnit() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        coordinator.retryDelays = [.milliseconds(20)]
        let suite = "EmptyStoreRehydration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let intake = LocationIntake(
            inbox: LocationInbox(directory: device.root.appending(path: "inbox", directoryHint: .isDirectory)),
            pingRecorder: PingRecorder(modelContainer: container), visitRecorder: VisitRecorder(modelContainer: container),
            gate: coordinator.gate, defaults: defaults)
        intake.install(live: .init(onLocations: { _ in }, onVisit: { _ in }))
        intake.storeBecameActive()
        #expect(intake.mode == .live)
        coordinator.intake = intake
        for _ in 0..<4 { device.faults.arm(.rehydrateReopen, .fail(POSIXError(.EIO))) }
        let gate = coordinator.gate
        let held = LocationLockBox(false)
        cloud.onRecheck = {
            await MainActor.run { held.value = intake.swapHold && intake.mode == .inbox }
        }
        let queued = LocationLockBox<Task<Bool, Never>?>(nil)
        device.faults.arm(.rehydrateAfterClose, .call {
            queued.value = Task {
                await gate.runReturning(touching: .all) {
                    await MainActor.run { (try? MigrationDevice.insertTrip(container)) != nil }
                }
            }
        })

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .hydrated)
        // One attempt in the swap's unit, the rest each in a unit of its own.
        #expect(device.faults.hitCount(.rehydrateReopen) >= 5)
        #expect(container.isAttached && intake.mode == .live && !intake.swapHold)
        #expect(held.value)
        // The writer behind the swap met the detached store (a retryable
        // error), never the wrong one: only the hydrated trip is there.
        #expect(await queued.value?.value == false)
        #expect(try device.tripCount(container) == 1)
        #expect(coordinator.cloudFacts?.origin == .hydration)
    }

    @Test func aRestoreWhoseStateCannotBeSavedNeverReleasesAMismatchedStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        coordinator.retryDelays = [.milliseconds(20)]
        let previous = try #require(try device.state())
        let before = try storeID(device)
        // Publishing fails before the rename, and putting the empty store's
        // record back fails once too.
        device.faults.arm(.activateAfterAside, .fail(POSIXError(.EIO)))
        device.faults.arm(.rehydrateRestoreState, .fail(POSIXError(.EIO)))

        #expect(await coordinator.rehydrateEmptyStore(account: "_owner") == .retryLater)
        // Only after state.json named the empty store again was it attached.
        #expect(try device.state() == previous)
        #expect(coordinator.runner.container.isAttached)
        #expect(try coordinator.runner.container.storeID() == before)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
        #expect(coordinator.loadCloudState() == (previous.cloud ?? MigrationCloudState()))
        #expect(device.faults.hitCount(.rehydrateRestoreState) >= 2)
    }

    // MARK: Acceptance floors (WP7, Sol second pass)

    @Test func anUnreadableWipeReceiptHoldsTheInboxUntilTheFloorsAreKnown() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let first = await device.launch()
        // A wipe committed, then the process died before its floor writes.
        let committedAt = Date(timeIntervalSinceReferenceDate: 786_050_000)
        let context = ModelContext(first.runner.container)
        context.stageMetaWrite(key: WipeReceipt.metaKey, value: WipeReceipt(committedAt: committedAt).sqlValue)
        try context.save()

        device.wipeReceiptUnreadable.value = true
        let coordinator = device.coordinator()
        coordinator.retryDelays = [.milliseconds(20)]
        let suite = "EmptyStoreRehydration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let intake = LocationIntake(
            inbox: LocationInbox(directory: device.root.appending(path: "inbox", directoryHint: .isDirectory)),
            pingRecorder: PingRecorder(modelContainer: container), visitRecorder: VisitRecorder(modelContainer: container),
            gate: coordinator.gate, defaults: defaults)
        intake.install(live: .init(onLocations: { _ in }, onVisit: { _ in }))
        // A fix held from before this launch, after the wipe.
        await intake.handleLocations([InboxFixture.fix(3_600, latitude: 44.5)])
        coordinator.intake = intake
        coordinator.onActivated { intake.storeBecameActive() }
        coordinator.bootstrap()
        coordinator.runIfPossible()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)

        // Held, not replayed, and no floor guessed.
        try await Task.sleep(for: .milliseconds(100))
        #expect(intake.mode == .inbox && intake.swapHold)
        #expect(!intake.inbox.isEmpty)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<LocationPing>()) == 0)
        #expect(device.raisedFloor == nil)

        device.wipeReceiptUnreadable.value = false
        let deadline = ContinuousClock.now + .seconds(10)
        while intake.mode != .live, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(intake.mode == .live)
        #expect(device.raisedFloor == committedAt)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<LocationPing>()) == 1)
    }

    // MARK: Restart convergence

    @Test(arguments: [
        (MigrationFaultPoint.rehydrateAfterClose, false),
        (.rehydrateAfterActivatingState, false),
        (.activateAfterAside, false),
        (.activateAfterRename, true),
        (.activateAfterActiveState, true),
    ])
    func aCrashDuringTheSwapConverges(_ point: MigrationFaultPoint, published: Bool) async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.ineligible(.noAccount), .eligible(account: "_owner"))
        let coordinator = try await emptyWithoutAccount(device, cloud)
        let previous = try #require(try device.state())
        let before = try storeID(device)
        device.faults.arm(point, .crash)
        _ = await coordinator.rehydrateEmptyStore(account: "_owner")
        #expect(device.faults.hitCount(point) >= 1)

        let next = await device.launch(hydration: cloud)
        #expect(next.state == .active, "\(point.rawValue): \(String(describing: next.state))")
        if published {
            #expect(next.cloudFacts?.origin == .hydration)
            #expect(try device.tripCount(next.runner.container) == 1)
        } else {
            // Nothing was published: the empty store and its record are back,
            // and the next sync start looks again.
            #expect(try device.state() == previous, "\(point.rawValue)")
            #expect(try storeID(device) == before)
            #expect(next.cloudFacts?.mayHoldUnseenICloudData == true)
            #expect(try device.tripCount(next.runner.container) == 0)
            #expect(await next.rehydrateEmptyStore(account: "_owner") == .hydrated)
        }
    }

    // MARK: Abandoned hydration folders

    @Test func onlyAbandonedHydrationFoldersAreRemovedAtLaunch() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        await device.launch()
        let record = try #require(try device.state())
        let paths = MigrationPaths(root: device.migration, finalStore: device.finalStore)
        func folder(_ make: (MigrationRunFiles) throws -> Void) throws -> String {
            let files = paths.run(UUID())
            try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
            try make(files)
            return files.directory.lastPathComponent
        }
        let mirror: (MigrationRunFiles) throws -> Void = { files in
            try FileManager.default.createDirectory(at: files.hydrationMirror, withIntermediateDirectories: true)
            try Data("m".utf8).write(to: files.hydrationMirror.appending(path: "Mirror.store"))
        }
        let abandoned = try folder(mirror)
        let captureOnly = try folder { try Data("{}".utf8).write(to: $0.directory.appending(path: HydrationDriver.captureFileName)) }
        let withBackup = try folder { try mirror($0); try Data("b".utf8).write(to: $0.preUpdateBackup) }
        let withAside = try folder { files in
            try mirror(files)
            try FileManager.default.createDirectory(at: files.replaced, withIntermediateDirectories: true)
            try Data("s".utf8).write(to: files.replaced.appending(path: "TravelLog.sqlite"))
        }
        let notHydration = try folder { try Data("x".utf8).write(to: $0.directory.appending(path: "notes")) }
        let notARun = "scratch"
        try FileManager.default.createDirectory(
            at: paths.runsDirectory.appending(path: notARun), withIntermediateDirectories: true)

        // An unreadable state names nothing for sure: nothing goes.
        let stateData = try Data(contentsOf: device.stateStore.fileURL)
        try Data("{".utf8).write(to: device.stateStore.fileURL)
        device.runner().removeOrphanRuns()
        #expect(runFolders(device).contains(abandoned))
        try stateData.write(to: device.stateStore.fileURL)

        await device.launch()
        let left = runFolders(device)
        #expect(!left.contains(abandoned) && !left.contains(captureOnly))
        #expect(left.isSuperset(of: [withBackup, withAside, notHydration, notARun, record.runID!.uuidString]))
    }

    // MARK: The activation boundary under failing state I/O (Sol)

    @Test func anUnreadableStateIsNeverOverwrittenByAFailure() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let url = device.stateStore.fileURL
        let garbage = Data("not a state".utf8)
        // The state becomes unreadable just as the build fails.
        device.faults.arm(.buildAfterBuild, .call {
            try garbage.write(to: url)
            throw POSIXError(.EIO)
        })
        let coordinator = await device.launch()
        #expect(try Data(contentsOf: url) == garbage)
        guard case .failed = coordinator.state else {
            Issue.record("expected a failure, got \(coordinator.state)")
            return
        }
        #expect(!coordinator.canContinueWithoutOlderTrips)
        #expect(!device.finalStoreExists)
    }

    @Test func aRestartIsSavedBeforeTheStagedStoreGoes() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup, seed: 1)
        device.faults.arm(.activateAfterActivatingState, .crash)
        await device.launch()
        let record = try #require(try device.state())
        #expect(record.state == .activating)
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(try #require(record.runID))
        // An older build changed the family; the state cannot be written now.
        try device.writeLegacyFamily(.appGroup, seed: 7)
        try await lockDirectory(device.migration) {
            let next = await device.launch()
            #expect(next.state != .active)
        }
        // The `activating` record still has its staged store.
        #expect(try device.state()?.state == .activating)
        #expect(FileManager.default.fileExists(atPath: files.stagingStore.path(percentEncoded: false)))
        let last = await device.launch()
        #expect(last.state == .active)
    }

    @Test func aDiscardIsSavedBeforeTheStagedStoreGoes() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"), .ineligible(.handoffExists))
        device.faults.arm(.activateAfterActivatingState, .crash)
        await device.launch(hydration: cloud)
        let record = try #require(try device.state())
        #expect(record.state == .activating)
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(try #require(record.runID))
        cloud.queueRechecks(.discard(.handoffAppeared))
        try await lockDirectory(device.migration) {
            let next = await device.launch(hydration: cloud)
            #expect(next.state != .active)
        }
        #expect(try device.state()?.state == .activating)
        #expect(FileManager.default.fileExists(atPath: files.stagingStore.path(percentEncoded: false)))
        cloud.queueRechecks(.discard(.handoffAppeared))
        let last = await device.launch(hydration: cloud)
        #expect(last.state == .active)
        #expect(last.cloudFacts?.origin == .freshEmpty && last.cloudFacts?.emptyReason == .handoffExists)
    }

    /// Runs `body` with `directory` read-only (no file can be created,
    /// renamed or removed in it).
    private func lockDirectory(_ directory: URL, _ body: () async throws -> Void) async throws {
        let path = directory.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
        do {
            try await body()
        } catch {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            throw error
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }
}

private extension MigrationStateRecord {
    func withCloud(_ cloud: MigrationCloudState) -> MigrationStateRecord {
        var copy = self
        copy.cloud = cloud
        return copy
    }
}
