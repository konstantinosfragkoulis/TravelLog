//
//  MigrationCloudGateTests.swift
//  TravelLogDataTests
//
//  The coordinator's side of WP6: the probe and hydration on a fresh
//  install (a mirror family under `runs/<id>/source/` run through the same
//  strict pipeline), the recheck right before activation, and the sync gate
//  (`cloudFacts` per origin, the cloud state in state.json).
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Launch coordinator: hydration and sync gate", .serialized)
struct MigrationCloudGateTests {

    // MARK: Hydration

    @Test func anEligibleAccountHydratesMigratesTheMirrorAndActivates() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"))
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .active)
        #expect(cloud.counts.hydrations == 1 && cloud.counts.rechecks == 1)
        #expect(try device.tripCount(coordinator.runner.container) == 1)

        let record = try #require(try device.state())
        #expect(record.source?.kind == .oldZoneMirror)
        #expect(record.hydrationAccount == "_owner")
        let run = try #require(record.runID)
        let files = MigrationPaths(root: device.migration, finalStore: device.finalStore).run(run)
        // The copy carries the family renamed to TravelLog.store; the mirror stays.
        #expect(FileManager.default.fileExists(atPath: files.sourceStore.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(
            atPath: files.source.appending(path: ".TravelLog_SUPPORT/_EXTERNAL_DATA/asset-1").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(
            atPath: files.hydrationMirror.appending(path: "Mirror.store").path(percentEncoded: false)))
        #expect(Set(record.source?.files.map(\.name) ?? [])
            == ["Mirror.store", "Mirror.store-wal", ".Mirror_SUPPORT/_EXTERNAL_DATA/asset-1"])
        #expect(device.receipts.load()?.sync.hydrationRounds == 2)
        #expect(MigrationStoreReceipt(meta: try MigrationRunner.inspectMeta(device.finalStore))?.kind == "mirror")

        let facts = try #require(coordinator.cloudFacts)
        #expect(facts.origin == .hydration)
        #expect(facts.hydrationAccount == "_owner")
        #expect(facts.runID == run.uuidString)
        #expect(facts.runDirectory == files.directory)
        #expect(facts.evidence == nil)
    }

    @Test func anUnsureRecheckDoesNotActivateYet() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"))
        cloud.queueRechecks(.retry(code: 4))
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .failed(.retryable, .probeNetwork))
        #expect(!device.finalStoreExists)
        #expect(coordinator.cloudFacts == nil)
        coordinator.runIfPossible()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(cloud.counts.hydrations == 1 && cloud.counts.rechecks == 2)
    }

    @Test func aDiscardedHydrationIsProbedAgain() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"), .ineligible(.handoffExists))
        cloud.queueRechecks(.discard(.handoffAppeared))
        let coordinator = await device.launch(hydration: cloud)
        // The handoff appeared: the hydrated run never activated, the new
        // probe found nothing to hydrate, and an empty store went live.
        #expect(coordinator.state == .active)
        #expect(cloud.counts.probes == 2 && cloud.counts.hydrations == 1)
        #expect(try device.tripCount(coordinator.runner.container) == 0)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
    }

    @Test func anUnknownRecordTypeFailsClosedAcrossRelaunches() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"))
        cloud.hydrationFailure = .unknownRecordType
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .failed(.deterministic, .unknownRecordType))
        #expect(!device.finalStoreExists)
        #expect(device.receipts.load()?.lastError?.reason == .unknownRecordType)
        let next = await device.launch(hydration: cloud)
        #expect(next.state == .failed(.deterministic, .unknownRecordType))
        #expect(!device.finalStoreExists)
    }

    @Test func aHydrationWhoseAnswerChangedProbesAgain() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"), .ineligible(.noAccount))
        cloud.hydrationFailure = .accountChanged
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .active)
        #expect(cloud.counts.probes == 2)
        #expect(coordinator.cloudFacts?.origin == .freshEmpty)
    }

    @Test func aRetryableHydrationFailureKeepsProbing() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"))
        cloud.hydrationFailure = .retryable(reason: "network")
        let coordinator = await device.launch(hydration: cloud)
        #expect(coordinator.state == .probingCloud)
        #expect(coordinator.hasPendingRetryForTesting)
        #expect(!device.finalStoreExists)
        // Continue Without iCloud Data ends it with an empty store.
        coordinator.continueWithoutCloudData()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(coordinator.cloudFacts?.origin == .continuedWithoutICloudData)
    }

    @Test func aProbeAnswerAfterTheBackgroundTimeEndedStartsNothing() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let cloud = FakeHydrationServices(.eligible(account: "_owner"))
        cloud.probeDelay = .milliseconds(200)
        let execution = FakeBackgroundExecution()
        let coordinator = device.coordinator(execution: execution, environment: nil, hydration: cloud)
        coordinator.bootstrap()
        coordinator.runIfPossible()
        #expect(coordinator.state == .probingCloud)
        execution.expiration?()
        try await Task.sleep(for: .milliseconds(500))
        // The late answer was dropped: no hydration, nothing in flight.
        #expect(cloud.counts.hydrations == 0)
        #expect(coordinator.state == .probingCloud)
        #expect(!device.finalStoreExists)
        // The next window probes afresh and goes on.
        cloud.probeDelay = .zero
        coordinator.runIfPossible()
        await coordinator.settleForTesting()
        #expect(coordinator.state == .active)
        #expect(cloud.counts.hydrations == 1)
    }

    // MARK: Sync gate

    @Test func cloudFactsAreNilUntilTheStoreIsActive() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        let coordinator = await device.launch(hydration: FakeHydrationServices(.undetermined(code: 1)))
        #expect(coordinator.state == .probingCloud)
        #expect(coordinator.cloudFacts == nil)
        #expect(throws: (any Error).self) { try coordinator.saveCloudState(MigrationCloudState()) }
        #expect(coordinator.loadCloudState() == MigrationCloudState())
    }

    @Test func aMigratedLegacyStoreReportsItsEvidenceAndRun() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let coordinator = await device.launch()
        let facts = try #require(coordinator.cloudFacts)
        let record = try #require(try device.state())
        #expect(facts.origin == .legacyStore)
        #expect(facts.evidence == .noMirroringTables)
        #expect(facts.runID == record.runID?.uuidString)
        #expect(facts.hydrationAccount == nil)
    }

    @Test func adoptedAndContinuedStoresReportTheirOrigins() async throws {
        let adopted = try await MigrationDevice.make()
        defer { adopted.cleanUp() }
        try adopted.writeFinalStore(populated: true)
        #expect(await adopted.launch().cloudFacts?.origin == .adoptedExisting)

        let continued = try await MigrationDevice.make()
        defer { continued.cleanUp() }
        try continued.writeLegacyFamily(.appGroup)
        continued.steps.stagingFailure = .unknownRecordType
        let coordinator = await continued.launch()
        coordinator.continueWithoutOlderTrips()
        await coordinator.settleForTesting()
        #expect(coordinator.cloudFacts?.origin == .continuedWithoutOlderTrips)
        #expect(coordinator.cloudFacts?.evidence == nil)
    }

    @Test func theCloudStateIsDurableAndSurvivesARelaunch() async throws {
        let device = try await MigrationDevice.make()
        defer { device.cleanUp() }
        try device.writeLegacyFamily(.appGroup)
        let coordinator = await device.launch()
        #expect(coordinator.loadCloudState() == MigrationCloudState())
        let decided = MigrationCloudState(ownership: nil, handoff: .coverageGap(3))
        try coordinator.saveCloudState(decided)
        #expect(try device.state()?.cloud == decided)
        // Nothing else in the record changed.
        #expect(try device.state()?.state == .active)

        let next = await device.launch()
        #expect(next.loadCloudState() == decided)
        #expect(try device.state()?.cloud == decided)
    }
}
