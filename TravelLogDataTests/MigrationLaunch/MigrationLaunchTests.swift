//
//  MigrationLaunchTests.swift
//  TravelLogDataTests
//
//  WP5 acceptance: the resolution table on real files (identity mismatch,
//  a store holding only `store_meta`), restart convergence at every fault
//  point, readiness, phase budgets, the continue path and the processing
//  task. The legacy family must be byte-identical afterwards in every test.
//

import Foundation
import Testing
import UIKit
@testable import TravelLog

@MainActor
@Suite("Launch coordinator and migration run", .serialized)
struct MigrationLaunchTests {

    // MARK: Happy path

    @Test func aLegacyFamilyMigratesActivatesAndOpens() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)

        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        #expect(try device.tripCount(coordinator.runner.container) == 1)
        let record = try #require(try device.state())
        #expect(record.state == .active)
        #expect(record.source?.kind == .appGroup)
        #expect(record.source?.schemaVersion == 21)
        // Every member was recorded with a hash, the SHM included.
        #expect(Set(record.source?.files.map(\.name) ?? []) == Set(before.keys))
        #expect(try device.familyHashes(.appGroup) == before)
        // The copy and the migrated copy are separate: source/ still holds the original bytes.
        let run = try #require(record.runID)
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(run)
        #expect(try MigrationRunner.hash(files.sourceStore).sha256 == before["TravelLog.store"])
        #expect(try MigrationRunner.hash(files.migratedStore).sha256 != before["TravelLog.store"])
        // The store carries its run's receipt; the receipt file says active.
        let meta = try MigrationRunner.inspectMeta(device.finalStore)
        #expect(MigrationStoreReceipt(meta: meta)?.runID == run)
        #expect(meta.storeID == record.activatedStoreID)
        let receipt = try #require(device.receipts.load())
        #expect(receipt.outcome == .active && receipt.verified)

        // The next launch opens it directly (no run).
        let builds = device.steps.buildCalls
        let next = await device.launch()
        #expect(next.state == .active)
        #expect(device.steps.buildCalls == builds)
        #expect(try device.tripCount(next.runner.container) == 1)
    }

    @Test func theAppContainerFamilyIsUsedOnlyWithoutAGroupFamilyOrAPendingRemoval() throws {
        let device = try MigrationDevice(document: Data())
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appContainer)
        #expect(device.locator.locate()?.kind == .appContainer)
        try device.writeLegacyFamily(.appGroup)
        #expect(device.locator.locate()?.kind == .appGroup)
        try FileManager.default.removeItem(at: device.appGroup.appending(path: "TravelLog.store"))
        device.removalPending = true
        #expect(device.locator.locate() == nil)
    }

    // MARK: Restart convergence

    nonisolated static let runFaultPoints: [MigrationFaultPoint] = MigrationFaultPoint.allCases.filter {
        // Not run points (the rehydration's are in EmptyStoreRehydrationTests).
        ![.adoptAfterAttach, .replaceAfterMove, .rehydrateAfterClose, .rehydrateAfterActivatingState,
          .rehydrateReopen, .rehydrateRestoreState].contains($0)
    }

    @Test(arguments: runFaultPoints)
    func aCrashAtEveryPointConvergesOnTheNextLaunch(_ point: MigrationFaultPoint) async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)
        device.faults.arm(point, .crash)

        let first = await device.launch()
        #expect(device.faults.hitCount(point) >= 1, "the run never reached \(point.rawValue)")
        if point != .activateAfterActiveState {
            #expect(first.state != .active)
        }

        let second = await device.launch()
        #expect(second.state == .active, "\(point.rawValue): \(String(describing: second.state))")
        #expect(try device.tripCount(second.runner.container) == 1)
        #expect(try device.state()?.state == .active)
        #expect(try device.familyHashes(.appGroup) == before)
        // Nothing was left in the store's place but the store.
        let replaced = try FileManager.default.subpathsOfDirectory(atPath: device.migration.path(percentEncoded: false))
            .filter { $0.contains("/replaced/") }
        #expect(replaced.isEmpty)
    }

    @Test func aTransientFailureIsRetriedFromItsPhase() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.buildAfterBuild, .fail(POSIXError(.EIO)))

        let first = await device.launch()
        #expect(first.state == .failed(.retryable, .io))
        #expect(!first.showsFailureActions)
        #expect(try device.state()?.failure?.phase == .build)
        #expect(device.steps.buildCalls == 1)

        first.runIfPossible()
        await first.settleForTesting()
        #expect(first.state == .active)
        #expect(device.steps.buildCalls == 2)
    }

    @Test func aSourceChangedBeforeActivationStartsOverFromIt() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup, seed: 1)
        device.faults.arm(.verifyAfterVerify, .crash)
        await device.launch()
        // An older build wrote to the store before the update finished.
        try device.writeLegacyFamily(.appGroup, seed: 7)
        let changed = try device.familyHashes(.appGroup)

        let second = await device.launch()
        #expect(second.state == .active)
        let record = try #require(try device.state())
        let walHash = record.source?.files.first { $0.name == "TravelLog.store-wal" }?.sha256
        #expect(walHash == changed["TravelLog.store-wal"])
        #expect(try device.familyHashes(.appGroup) == changed)
    }

    @Test func aDamagedCopyIsMadeAgainOnResume() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.postManifestAfterManifest, .crash)
        await device.launch()
        let record = try #require(try device.state())
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(try #require(record.runID))
        // Power loss truncated the copied WAL.
        try Data(repeating: 2, count: 100).write(to: files.source.appending(path: "TravelLog.store-wal"))
        let runner = device.runner()
        #expect(runner.validatedResumePhase(record, files: files) == .preflight)

        let second = await device.launch()
        #expect(second.state == .active)
    }

    @Test(arguments: [MigrationFaultPoint.activateAfterActivatingState, .activateAfterAside, .activateAfterRename,
                      .activateAfterActiveState])
    func theReceiptSaysActiveWhenACrashedActivationFinishes(_ point: MigrationFaultPoint) async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(point, .crash)
        await device.launch()
        #expect(device.receipts.load()?.outcome == .inProgress)
        let next = await device.launch()
        #expect(next.state == .active)
        let receipt = try #require(device.receipts.load())
        #expect(receipt.outcome == .active && receipt.verified && receipt.lastError == nil, "\(point.rawValue)")
    }

    @Test func aLaunchThatFindsTheStoreActiveFixesAStaleReceipt() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        await device.launch()
        _ = try device.receipts.update {
            $0.outcome = .inProgress
            $0.verified = false
            $0.recordError(CocoaError(.fileWriteUnknown), phase: .activate, kind: .retryable, reason: .io)
        }
        #expect(await device.launch().state == .active)
        let fixed = try #require(device.receipts.load())
        #expect(fixed.outcome == .active && fixed.verified && fixed.lastError == nil)

        // Another run's receipt is never rewritten.
        let record = try #require(try device.state())
        var other = try #require(device.receipts.load())
        other = MigrationReceipt(runID: UUID(), deviceClass: other.deviceClass)
        try device.receipts.save(other)
        #expect(await device.launch().state == .active)
        #expect(device.receipts.load()?.runID != record.runID)
        #expect(device.receipts.load()?.outcome == other.outcome)
    }

    @Test func anActivationErrorAfterTheRenameKeepsTheActivatingRecord() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.activateAfterRename, .fail(POSIXError(.EIO)))
        let first = await device.launch()
        // The store is published but `active` was never written: the record
        // stays `activating` and only a roll forward may go on from it.
        #expect(first.state == .failed(.retryable, .io))
        #expect(!first.canContinueWithoutOlderTrips)
        let record = try #require(try device.state())
        #expect(record.state == .activating && record.activatedStoreID != nil)
        #expect(device.finalStoreExists)
        let published = try MigrationRunner.inspectMeta(device.finalStore).storeID

        first.runIfPossible()
        await first.settleForTesting()
        #expect(first.state == .active)
        #expect(device.steps.buildCalls == 1)
        // The same store, never moved aside for a new run.
        #expect(try MigrationRunner.inspectMeta(device.finalStore).storeID == published)
        let replaced = try FileManager.default.subpathsOfDirectory(atPath: device.migration.path(percentEncoded: false))
            .filter { $0.contains("/replaced/") }
        #expect(replaced.isEmpty)
        #expect(try device.tripCount(first.runner.container) == 1)
    }

    @Test func aNewRunIsRefusedOverAnActivatingRecord() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.activateAfterActivatingState, .crash)
        await device.launch()
        #expect(try device.state()?.state == .activating)
        #expect(throws: (any Error).self) { try device.runner().startNewRun(kind: .appGroup) }
        #expect(try device.state()?.state == .activating)
    }

    @Test func aSourceChangedBeforeARollForwardPublishesStartsOver() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup, seed: 1)
        device.faults.arm(.activateAfterActivatingState, .crash)
        await device.launch()
        #expect(try device.state()?.state == .activating)
        #expect(!device.finalStoreExists)
        // An older build wrote to the store before the rename.
        try device.writeLegacyFamily(.appGroup, seed: 7)
        let changed = try device.familyHashes(.appGroup)

        let second = await device.launch()
        #expect(second.state == .active)
        let record = try #require(try device.state())
        let walHash = record.source?.files.first { $0.name == "TravelLog.store-wal" }?.sha256
        #expect(walHash == changed["TravelLog.store-wal"])
        #expect(device.steps.buildCalls == 2)
    }

    @Test func aMigratedCopyThatNeverReadsBackFailsInsteadOfLooping() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.legacy.postManifestFailure = .deterministic(domain: "LegacyStoreGateway", code: 3)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .corrupt))
        // Made again once, then reported.
        #expect(device.legacy.migratedPaths.count == 2)
        #expect(!device.finalStoreExists)
    }

    // MARK: Resolution table on files

    @Test func noStateNoStoreNoFamilyProbesThenActivatesAnEmptyStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        #expect(try device.tripCount(coordinator.runner.container) == 0)
        let record = try #require(try device.state())
        #expect(record.source?.kind == MigrationStateRecord.SourceKind.none)
        #expect(MigrationStoreReceipt(meta: try MigrationRunner.inspectMeta(device.finalStore))?.kind == "empty")
    }

    @Test func aProbeWithoutAnAnswerWaitsAndCanContinueWithoutCloudData() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let coordinator = await device.launch(hydration: FakeHydrationServices(.undetermined(code: 3)))
        #expect(coordinator.state == .probingCloud)
        #expect(!device.finalStoreExists)
        coordinator.continueWithoutCloudData()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(try device.state()?.deferredProbe == true)
    }

    @Test func aPopulatedStoreWithoutStateIsAdoptedAndTheFamilyIgnored() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)
        try device.writeFinalStore(populated: true)

        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        #expect(device.steps.buildCalls == 0)
        let record = try #require(try device.state())
        #expect(record.adoptedExisting)
        #expect(device.receipts.load()?.legacyIgnored == true)
        #expect(try device.familyHashes(.appGroup) == before)
        // The adopted store is opened by identity from now on.
        let next = await device.launch()
        #expect(next.state == .active)
    }

    @Test func aStoreHoldingOnlyStoreMetaIsMovedAsideAndTheFamilyMigrated() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        try device.writeFinalStore(populated: false)
        let emptyMeta = try MigrationRunner.inspectMeta(device.finalStore)
        #expect(!(try ModelContainer.isPopulated(storeAt: device.finalStore)))

        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        #expect(try device.tripCount(coordinator.runner.container) == 1)
        // The empty store was kept in a run's replaced/ folder, not deleted.
        let kept = try FileManager.default.subpathsOfDirectory(atPath: device.migration.path(percentEncoded: false))
            .filter { $0.hasSuffix("replaced/TravelLog.sqlite") }
        #expect(kept.count == 1)
        let keptURL = device.migration.appending(path: try #require(kept.first))
        #expect(try MigrationRunner.inspectMeta(keptURL).storeID == emptyMeta.storeID)
    }

    @Test func aStoreWithAnotherIdentityIsNeverOpenedNorMigratedOver() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        await device.launch()
        let active = try #require(try device.state())
        let stateBytes = try Data(contentsOf: device.stateStore.fileURL)

        // Something else put a different store in the final place.
        TestSupport.removeStoreFamily(at: device.finalStore)
        try device.writeFinalStore(populated: true)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .storeMissingOrMismatched))
        #expect(coordinator.failureOrigin == .launch)
        // Never offered over an activated store's identity.
        #expect(coordinator.showsFailureActions)
        #expect(!coordinator.canContinueWithoutOlderTrips)
        // state.json is untouched; Try Again only opens again.
        #expect(try Data(contentsOf: device.stateStore.fileURL) == stateBytes)
        let builds = device.steps.buildCalls
        coordinator.retry()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .failed(.deterministic, .storeMissingOrMismatched))
        #expect(device.steps.buildCalls == builds)
        #expect(try device.state() == active)
    }

    @Test func aMissingActiveStoreIsAFailureNotAFreshStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        await device.launch()
        TestSupport.removeStoreFamily(at: device.finalStore)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .storeMissingOrMismatched))
        #expect(!device.finalStoreExists)
    }

    @Test func anUnreadableStateRecordFailsClosed() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        try FileManager.default.createDirectory(at: device.migration, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .stateUnreadable))
        #expect(coordinator.showsFailureActions)
        #expect(!coordinator.canContinueWithoutOlderTrips)
        #expect(!device.finalStoreExists)
    }

    // MARK: Unreadable state with a verified store (final review H)

    private func unreadableAside(_ device: MigrationDevice) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: device.migration.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasPrefix("state.unreadable-") }.sorted().map { device.migration.appending(path: $0) }
    }

    @Test func anUnreadableStateKeepsAStoreAVerifiedRunPublished() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let first = await device.launch()
        #expect(first.state == .active)
        let original = try #require(first.cloudFacts)
        try first.saveCloudState(MigrationCloudState(handoff: .done(at: .now)))
        let storeID = try #require(try MigrationRunner.inspectMeta(device.finalStore).storeID)
        let runID = try #require(try device.state()?.runID)
        let receipt = device.receipts.load()
        let garbage = Data("{not json".utf8)
        try garbage.write(to: device.stateStore.fileURL)

        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        #expect(try coordinator.runner.container.storeID() == storeID)
        #expect(try device.tripCount(coordinator.runner.container) == 1)
        // The run's provenance, not a generic adoption: sync knows it is a
        // migrated store and, with its cloud state gone, checks again
        // (first-contact preservation on) rather than assume the handoff.
        let facts = try #require(coordinator.cloudFacts)
        #expect(facts.origin == .legacyStore && facts.runID == original.runID && facts.runDirectory == original.runDirectory)
        // Only that its legacy deletes can't be known any more (no evidence
        // file in this run, and no copies): recorded, in store_meta too.
        var cloud = coordinator.loadCloudState()
        #expect(cloud.legacyDeletesUnknown?.reason == .stateRebuilt)
        #expect(MigrationCloudState.LegacyDeletesUnknown.stored(
            in: try coordinator.runner.container.database.read { try StoreMetaSnapshot(reading: $0) })
            == cloud.legacyDeletesUnknown)
        cloud.legacyDeletesUnknown = nil
        #expect(cloud == MigrationCloudState())
        #expect(!facts.initialHandoff.isFinal)
        let record = try #require(try device.state())
        #expect(record.state == .active && !record.adoptedExisting && record.activatedStoreID == storeID)
        #expect(record.runID == runID && record.receiptRunID == runID && record.source?.kind == .appGroup)
        // No file list to compare against: no false "the old app ran" notice.
        #expect(device.receipts.load()?.downgradeDetected == receipt?.downgradeDetected)
        // The old record is kept aside, byte for byte; the update's receipt stays.
        let aside = unreadableAside(device)
        #expect(aside.count == 1)
        #expect(try aside.first.map { try Data(contentsOf: $0) } == garbage)
        #expect(device.receipts.load()?.runID == receipt?.runID)

        #expect(await device.launch().state == .active)
    }

    @Test func aLaterBuildsStateIsNeverReplaced() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        #expect(await device.launch().state == .active)
        let url = device.stateStore.fileURL
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["version"] = MigrationStateRecord.currentVersion + 1
        let newer = try JSONSerialization.data(withJSONObject: object)
        try newer.write(to: url)

        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .stateUnreadable))
        #expect(coordinator.showsFailureActions && !coordinator.canContinueWithoutOlderTrips)
        #expect(try Data(contentsOf: url) == newer)
        #expect(unreadableAside(device).isEmpty)
        #expect(device.finalStoreExists)
    }

    @Test func anUnreadableStateAfterAWipeKeepsTheWipedStore() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let first = await device.launch()
        #expect(first.state == .active)
        await first.settleWipeLaunchWorkForTesting()
        let container = first.runner.container
        let storeID = try container.storeID()
        let suite = "MigrationLaunch-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Delete All Data, committed and retired: the update receipt, the
        // run folders and the legacy family are gone.
        var effects = DataWipe.SideEffects.isolated
        let retirement = device.wipeRetirement
        let stateStore = device.stateStore
        effects.retireUpdateFiles = { retirement.retire($0, stateStore: stateStore) }
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: effects))
        let wipe = try #require(try WipeReceipt.committed(in: container))
        #expect(device.receipts.load() == nil)
        #expect(try device.state()?.retiredWipeID == wipe.id.uuidString)
        // The user's trips since the wipe.
        try MigrationDevice.insertTrip(container)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)

        let next = await device.launch()
        #expect(next.state == .active)
        #expect(try next.runner.container.storeID() == storeID)
        #expect(try device.tripCount(next.runner.container) == 1)
        let record = try #require(try device.state())
        #expect(record.retired && record.retiredWipeID == wipe.id.uuidString)
        #expect(record.source?.files.isEmpty == true && !record.adoptedExisting)
        // Ownership unproven (sync asks), the handoff open and its proofs
        // (the retirement's copies went with the old file) still wanted.
        let facts = try #require(next.cloudFacts)
        // The evidence is looked for again at each start (it may be recovered).
        #expect(facts.origin == .legacyStore && facts.evidence == .records(count: 0))
        #expect(!facts.initialHandoff.isFinal)
        // The legacy deletes went with the old file: recorded unknowable.
        var cloud = next.loadCloudState()
        #expect(cloud.legacyDeletesUnknown?.reason == .stateRebuilt)
        cloud.legacyDeletesUnknown = nil
        #expect(cloud == MigrationCloudState())
        // The retirement is not run again.
        #expect(device.wipeRetirement.retirePending(container: next.runner.container, stateStore: device.stateStore)
                == .alreadyRetired(wipe.id))
    }

    @Test func anUnreadableStateAfterAnUnfinishedRetirementKeepsItOwed() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let first = await device.launch()
        #expect(first.state == .active)
        await first.settleWipeLaunchWorkForTesting()
        let container = first.runner.container
        let suite = "MigrationLaunch-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // The legacy family can't be removed; the run folders and the
        // receipt go (retirement goes on past a failure).
        let group = device.appGroup.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: group)
        var effects = DataWipe.SideEffects.isolated
        let retirement = device.wipeRetirement
        let stateStore = device.stateStore
        effects.retireUpdateFiles = { retirement.retire($0, stateStore: stateStore) }
        // Committed, retirement incomplete (reported).
        #expect(!DataWipe.execute(container: container, defaults: defaults, sideEffects: effects))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: group)
        let wipe = try #require(try WipeReceipt.committed(in: container))
        let store = device.appGroup.appending(path: "TravelLog.store").path(percentEncoded: false)
        #expect(device.receipts.load() == nil)
        #expect(FileManager.default.fileExists(atPath: store))
        #expect(!device.runner().retirementLeftNothing())
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)

        // The family is unknown but needn't be: the wiped store opens, and
        // the retirement (of both families) stays owed.
        let next = await device.launch()
        #expect(next.state == .active)
        await next.settleWipeLaunchWorkForTesting()
        // Never recorded retired while a file its retirement removes is
        // left: the retirement stays owed (and runs again at launch).
        let record = try #require(try device.state())
        #expect(!record.adoptedExisting)
        #expect(record.retired == !FileManager.default.fileExists(atPath: store))
        #expect(record.retired == (record.retiredWipeID == wipe.id.uuidString))
    }

    @Test func anUnreadableStateNeverCountsAFolderItCantSearchAsRetired() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let first = await device.launch()
        #expect(first.state == .active)
        await first.settleWipeLaunchWorkForTesting()
        let container = first.runner.container
        let suite = "MigrationLaunch-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let group = device.appGroup.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: group)
        var effects = DataWipe.SideEffects.isolated
        let retirement = device.wipeRetirement
        let stateStore = device.stateStore
        effects.retireUpdateFiles = { retirement.retire($0, stateStore: stateStore) }
        #expect(!DataWipe.execute(container: container, defaults: defaults, sideEffects: effects))
        let wipe = try #require(try WipeReceipt.committed(in: container))
        let store = device.appGroup.appending(path: "TravelLog.store")
        #expect(device.receipts.load() == nil)
        try Data("{not json".utf8).write(to: device.stateStore.fileURL)
        // The family's folder can't be searched: its files look absent to
        // `fileExists`, but nothing says they're gone.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: group)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: group) }
        #expect(!FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
        #expect(!MigrationRunner.confirmedAbsent(store))
        #expect(!device.runner().retirementLeftNothing())

        let next = await device.launch()
        #expect(next.state == .active)
        await next.settleWipeLaunchWorkForTesting()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: group)
        #expect(FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
        let record = try #require(try device.state())
        #expect(!record.retired)
        #expect(record.retiredWipeID == nil)
        // Owed, so it runs again once the folder is back.
        _ = device.wipeRetirement.retirePending(container: next.runner.container, stateStore: device.stateStore)
        let after = try #require(try device.state())
        #expect(after.retired == !FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
        #expect(after.retired == (after.retiredWipeID == wipe.id.uuidString))
    }

    @Test func anUnreadableStateWhoseRunCannotBeToldChangesNothing() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        #expect(await device.launch().state == .active)
        // The update receipt is gone (another run's): the family is unknown.
        try device.receipts.save(MigrationReceipt(runID: UUID(), deviceClass: .phone))
        let garbage = Data("{not json".utf8)
        try garbage.write(to: device.stateStore.fileURL)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .stateUnreadable))
        #expect(try Data(contentsOf: device.stateStore.fileURL) == garbage)
        #expect(unreadableAside(device).isEmpty)
    }

    @Test func anUnreadableStateWithoutAVerifiedStoreChangesNothing() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        // A populated store no verified run published.
        try device.writeFinalStore(populated: true)
        try FileManager.default.createDirectory(at: device.migration, withIntermediateDirectories: true)
        let garbage = Data("{not json".utf8)
        try garbage.write(to: device.stateStore.fileURL)
        let before = try MigrationRunner.inspectMeta(device.finalStore).storeID

        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .stateUnreadable))
        #expect(try Data(contentsOf: device.stateStore.fileURL) == garbage)
        #expect(unreadableAside(device).isEmpty)
        #expect(try MigrationRunner.inspectMeta(device.finalStore).storeID == before)
    }

    @Test func anAdoptedStoreHasItsFactsAtOnce() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeFinalStore(populated: true)
        let coordinator = await device.launch()
        #expect(coordinator.state == .active)
        // The record adoption saved, not a reload that could fail (final review I).
        #expect(coordinator.cloudFacts != nil)
        #expect(try device.state()?.adoptedExisting == true)
    }

    // MARK: The run's own backup (final review F)

    @Test func theRunsOwnBackupInflatesPastTheImportLimits() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MigrationOwnBackup-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "TravelLog-pre-update.travellogbackup")
        // 80 MiB of one byte: past the 64 MiB floor at far over 100x.
        let sink = try BackupGzipFileSink(path: url.path(percentEncoded: false))
        let block = Data(repeating: 0x20, count: 1 << 20)
        for _ in 0..<80 { try sink.write(block) }
        try sink.close()
        #expect(throws: TripDataImportError.tooLarge) { try BackupFile.stagedContents(of: url) }
        #expect(try MigrationRunner.readDocument(url).count == 80 << 20)
        // A damaged stream is still an error.
        let compressed = try Data(contentsOf: url)
        let truncated = directory.appending(path: "truncated.travellogbackup")
        try compressed.prefix(compressed.count / 2).write(to: truncated)
        #expect(throws: TripDataImportError.notJSON) { try MigrationRunner.readDocument(truncated) }
    }

    // MARK: Unsupported sources

    @Test(arguments: [13, 9, 3])
    func anOlderSchemaIsRefusedAndNeverStartsEmpty(_ version: Int) async throws {
        let device = try await MigrationDevice.make(legacy: FakeLegacyReader(version: version))
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(coordinator.showsFailureActions)
        #expect(!coordinator.canContinueWithoutOlderTrips)
        coordinator.continueWithoutOlderTrips()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(!device.finalStoreExists)
        #expect(try device.familyHashes(.appGroup) == before)
        // A relaunch shows the same failure; nothing starts.
        let next = await device.launch()
        #expect(next.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(!device.finalStoreExists)
    }

    @Test func anUnknownSchemaIsRefused() async throws {
        let device = try await MigrationDevice.make(legacy: FakeLegacyReader(unknown: true))
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(!device.finalStoreExists)
    }

    // MARK: Continue path

    @Test func continueWithoutOlderTripsActivatesAnEmptyStoreAndKeepsEverything() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let before = try device.familyHashes(.appGroup)
        device.steps.stagingFailure = .verifyMismatch([.init(entity: "Trip", column: "name")])

        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .verifyMismatch))
        #expect(coordinator.canContinueWithoutOlderTrips)
        #expect(device.receipts.load()?.mismatchedColumns.isEmpty == false)
        let failedRun = try #require(try device.state()?.runID)

        coordinator.continueWithoutOlderTrips()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(try device.tripCount(coordinator.runner.container) == 0)
        let record = try #require(try device.state())
        #expect(record.continuedWithoutOlderTrips)
        #expect(device.receipts.load()?.outcome == .continuedWithoutOlderTrips)
        #expect(try device.familyHashes(.appGroup) == before)
        // The failed run's folder (with its pre-update backup) is kept.
        let backup = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(failedRun).preUpdateBackup
        #expect(FileManager.default.fileExists(atPath: backup.path(percentEncoded: false)))
    }

    @Test func tryAgainAfterADeterministicFailureStartsANewRun() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.steps.stagingFailure = .unknownRecordType
        let coordinator = await device.launch()
        #expect(coordinator.state == .failed(.deterministic, .unknownRecordType))
        let firstRun = try device.state()?.runID
        device.steps.stagingFailure = nil
        coordinator.retry()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(try device.state()?.runID != firstRun)
        #expect(try device.state()?.attempts == 2)
    }

    // MARK: Readiness

    @Test func aStateFileThatCannotBeReadYetWaitsForUnlock() async throws {
        let device = try await MigrationDevice.make()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: device.stateStore.fileURL.path)
            device.cleanUp()
        }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.preManifestAfterManifest, .crash)
        await device.launch()
        // Before the first unlock the class C file is EPERM; model it with permissions.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: device.stateStore.fileURL.path)
        let coordinator = await device.launch()
        #expect(coordinator.state == .waitingForFirstUnlock)
        #expect(!device.finalStoreExists)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: device.stateStore.fileURL.path)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        for _ in 0..<100 where coordinator.state == .waitingForFirstUnlock {
            try await Task.sleep(for: .milliseconds(20))
        }
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
    }

    @Test func protectionErrorsWaitButAnOrdinaryLockRetries() {
        #expect(MigrationRunner.openFailure(POSIXError(.EPERM)) == .notReady)
        #expect(MigrationRunner.openFailure(CocoaError(.fileReadNoPermission)) == .notReady)
        #expect(MigrationRunner.openFailure(SQLiteError(code: 23, message: "auth", sql: nil)) == .notReady)
        // A store another connection holds is busy, not "before first unlock".
        #expect(MigrationRunner.openFailure(SQLiteError(code: 5, message: "busy", sql: nil)) == .retryable(.busy))
        #expect(MigrationRunner.openFailure(SQLiteError(code: 6, message: "locked", sql: nil)) == .retryable(.busy))
        #expect(MigrationRunner.openFailure(SQLiteError(code: 10, message: "ioerr", sql: nil)) == .retryable(.io))
        #expect(MigrationRunner.openFailure(SQLiteError(code: 26, message: "notadb", sql: nil)) == .deterministic(.corrupt))
        #expect(MigrationRunner.openFailure(StoreIdentityMismatch()) == .deterministic(.storeMissingOrMismatched))
    }

    @Test func theFinalStoreFactTellsMissingEmptyAndNotAStoreApart() throws {
        let device = try MigrationDevice(document: Data())
        defer { device.cleanUp() }
        #expect(LaunchCoordinator.finalStoreFact(device.finalStore) == .missing)
        try device.writeFinalStore(populated: false)
        #expect(LaunchCoordinator.finalStoreFact(device.finalStore) == .empty)
        try Data("not a database at all, just text".utf8).write(to: device.finalStore)
        #expect(LaunchCoordinator.finalStoreFact(device.finalStore) == .unreadable)
    }

    // MARK: Budgets and background time

    @Test func aPhaseThatDoesNotFitTheBackgroundTimeWaitsForAProcessingTask() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let execution = FakeBackgroundExecution()
        execution.remainingTime = 2
        let coordinator = await device.launch(execution: execution)
        #expect(coordinator.state == .pending(.preflight))
        #expect(execution.scheduled == 1)
        #expect(execution.begun == execution.ended)
        #expect(try device.state()?.source?.files.isEmpty == true)

        // The processing task runs it to the end.
        execution.remainingTime = .greatestFiniteMagnitude
        let task = FakeProcessingTask()
        coordinator.handleProcessingTask(task)
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(task.completions == [true])
        // Waiting for the budget is no interruption.
        let receipt = try #require(device.receipts.load())
        #expect(receipt.interruptions.isEmpty && receipt.runningPhase == nil)
    }

    @Test func expirationStopsBetweenPhasesAndRecordsTheInterruption() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let execution = FakeBackgroundExecution()
        let coordinator = device.coordinator(execution: execution)
        coordinator.bootstrap()
        coordinator.runIfPossible()
        // The system takes the background time back before the first phase.
        execution.expiration?()
        await coordinator.settleForTesting()
        // Stopped between phases (the run may have finished one already).
        guard case .pending = coordinator.state else {
            Issue.record("expected a pending run, got \(coordinator.state)")
            return
        }
        #expect(execution.scheduled >= 1)
        #expect(execution.begun == 1 && execution.ended == 1)
        #expect(!device.finalStoreExists)
        let interruptions = try #require(device.receipts.load()).reportData()
        #expect(String(decoding: interruptions, as: UTF8.self).contains("interruptions"))

        let next = await device.launch()
        #expect(next.state == .active)
        // The expiry counts once, the relaunch after it not again.
        let receipt = try #require(device.receipts.load())
        #expect(receipt.interruptions.values.reduce(0, +) == 1 && receipt.runningPhase == nil)
    }

    // MARK: Process deaths

    nonisolated static let deathPhases: [(MigrationFaultPoint, MigrationReceipt.Phase)] = [
        (.preflightAfterStats, .preflight), (.copyBeforeRename, .copy), (.preManifestAfterManifest, .preManifest),
        (.migrateCopyAfterMigration, .migrateCopy), (.postManifestAfterManifest, .postManifest),
        (.buildAfterBuild, .build), (.importBeforeClose, .import), (.verifyAfterVerify, .verify),
        (.activateAfterClose, .activate), (.activateAfterRename, .activate), (.activateAfterActiveState, .activate),
    ]

    @Test(arguments: deathPhases)
    func aRunThatDiesInAPhaseCountsTheInterruptionThere(_ point: MigrationFaultPoint, _ phase: MigrationReceipt.Phase) async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(point, .crash)
        await device.launch()
        #expect(device.receipts.load()?.runningPhase == phase, "\(point.rawValue)")
        #expect(await device.launch().state == .active)
        let receipt = try #require(device.receipts.load())
        #expect(receipt.interruptions == [phase: 1], "\(point.rawValue)")
        #expect(receipt.runningPhase == nil && receipt.outcome == .active)
        // An orderly launch after it counts nothing more.
        #expect(await device.launch().state == .active)
        #expect(device.receipts.load()?.interruptions == [phase: 1])
    }

    @Test func anExpiryAsAPhaseBeginsIsNotCountedAgainAsADeath() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let runner = device.runner()
        _ = try runner.startNewRun(kind: .appGroup)
        // The expiry lands after the loop's cancellation check, as the
        // coordinator does it: cancel, then record.
        let task = Task { () -> MigrationRunOutcome in
            await runner.execute(budget: { _, _ in true }, progress: { phase in
                withUnsafeCurrentTask { $0?.cancel() }
                runner.recordInterruption(phase)
            })
        }
        let outcome = await task.value
        #expect(outcome == .interrupted(.preflight))
        let receipt = try #require(device.receipts.load())
        #expect(receipt.runningPhase == nil)
        #expect(receipt.interruptions == [.preflight: 1])
        // A relaunch (the system ending the process) adds nothing.
        #expect(await device.launch().state == .active)
        #expect(device.receipts.load()?.interruptions == [.preflight: 1])
    }

    // MARK: Temporary files

    @Test func temporaryNamesAreOnlyTheWritersOwn() {
        let id = UUID().uuidString
        for name in [".TravelLog-pre-update.travellogbackup.partial-\(id)", ".manifest-pre.partial-\(id)",
                     ".mirror-evidence.ndjson.partial-\(id)", ".archive.ndjson.tmp-\(id)", ".state.json.tmp-\(id)",
                     "receipt.json.sb-449fda71-xKgeo7", "capture.json.sb-0a1b2c3d-AbC123"] {
            #expect(MigrationFiles.isTemporaryName(name), "\(name)")
        }
        for name in ["TravelLog-pre-update.travellogbackup", "manifest-pre", "archive.ndjson", "state.json",
                     "receipt.json", ".partial-\(id)", "x.partial-\(id)", ".x.partial-not-a-uuid", ".x.tmp-\(id)z",
                     "receipt.json.sb-xyz-abc", "receipt.json.sb-449fda71", ".sb-449fda71-xKgeo7", "TravelLog.store-wal"] {
            #expect(!MigrationFiles.isTemporaryName(name), "\(name)")
        }
        #expect(MigrationFiles.isAtomicWriteName("receipt.json.sb-449fda71-xKgeo7", of: "receipt.json"))
        #expect(!MigrationFiles.isAtomicWriteName("other.json.sb-449fda71-xKgeo7", of: "receipt.json"))
    }

    @Test func aLaunchSweepsTheTemporaryFilesAKilledWriteLeft() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        device.faults.arm(.buildAfterBuild, .crash)
        await device.launch()
        let record = try #require(try device.state())
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(try #require(record.runID))
        let fm = FileManager.default
        func touch(_ url: URL) throws { try Data("partial".utf8).write(to: url) }
        let id = { UUID().uuidString }
        let swept = [
            files.directory.appending(path: ".TravelLog-pre-update.travellogbackup.partial-\(id())"),
            files.directory.appending(path: ".mirror-evidence.ndjson.partial-\(id())"),
            files.directory.appending(path: ".archive.ndjson.tmp-\(id())"),
            device.migration.appending(path: ".state.json.tmp-\(id())"),
            device.migration.appending(path: "receipt.json.sb-449fda71-xKgeo7"),
        ]
        for url in swept { try touch(url) }
        let manifest = files.directory.appending(path: ".manifest-pre.partial-\(id())", directoryHint: .isDirectory)
        try fm.createDirectory(at: manifest, withIntermediateDirectories: true)
        try touch(manifest.appending(path: "Trip.ndjson"))
        // Not the sweep's: run subfolders, other names, the inbox.
        let inbox = device.migration.appending(path: "inbox", directoryHint: .isDirectory)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let kept = [
            files.source.appending(path: ".TravelLog.store.partial-\(id())"),
            files.directory.appending(path: "notes.partial-\(id())"),
            device.migration.appending(path: ".other.json.tmp-\(id())"),
            inbox.appending(path: ".cursor.json.tmp-\(id())"),
        ]
        for url in kept { try touch(url) }

        let next = await device.launch()
        #expect(next.state == .active)
        for url in swept + [manifest] {
            #expect(!fm.fileExists(atPath: url.path(percentEncoded: false)), "\(url.lastPathComponent)")
        }
        for url in kept {
            #expect(fm.fileExists(atPath: url.path(percentEncoded: false)), "\(url.lastPathComponent)")
        }
        #expect(try device.tripCount(next.runner.container) == 1)
    }

    @Test func budgetsGrowWithTheFamilyAndCoverEveryPhase() {
        for phase in MigrationStateRecord.Phase.allCases {
            let small = MigrationPhaseBudget.estimate(phase, familyBytes: 1_000_000)
            let large = MigrationPhaseBudget.estimate(phase, familyBytes: 500_000_000)
            #expect(small > 0 && large > small, "\(phase.rawValue)")
        }
        // A 1 MB family's manifests fit a normal 30 s launch window.
        #expect(MigrationPhaseBudget.estimate(.preManifest, familyBytes: 1_000_000) < 30)
    }

    @Test func aProcessingTaskWithNothingToDoCompletesAtOnce() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let coordinator = await device.launch()
        #expect(coordinator.isActive)
        let task = FakeProcessingTask()
        coordinator.handleProcessingTask(task)
        #expect(task.completions == [true])
    }

    // MARK: Activation guard (WP6 seam)

    @Test func aHydrationRollForwardIsRecheckedBeforeItPublishes() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"), .ineligible(.handoffExists))
        device.faults.arm(.activateAfterActivatingState, .crash)
        await device.launch(hydration: cloud)
        #expect(try device.state()?.state == .activating)
        // A handoff appeared while the app was away.
        cloud.queueRechecks(.discard(.handoffAppeared))
        let next = await device.launch(hydration: cloud)
        #expect(next.state == .active)
        #expect(next.cloudFacts?.origin == .freshEmpty)
        #expect(try device.tripCount(next.runner.container) == 0)
    }

    @Test func aRefusedActivationDiscardsTheRunAndResolvesAgain() async throws {
        struct RefuseOnce: ActivationGuarding {
            let box = LocationLockBox(0)
            func recheck(_ record: MigrationStateRecord) async -> HydrationProbe.Recheck {
                box.value += 1
                return box.value > 1 ? .proceed : .discard(.handoffAppeared)
            }
        }
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let guardOnce = RefuseOnce()
        let coordinator = await device.launch(environment: device.environment(activationGuard: guardOnce))
        #expect(coordinator.state == .active)
        #expect(guardOnce.box.value == 2)
        #expect(try device.state()?.attempts == 1)
    }
}
