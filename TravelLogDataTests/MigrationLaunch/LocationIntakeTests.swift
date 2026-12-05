//
//  LocationIntakeTests.swift
//  TravelLogDataTests
//
//  The inbox drain through the production recorders and the real
//  `PipelineGate.shared` (plan 1.8, WP5 acceptance): outcome semantics, the
//  cursor, ordering, the switch to live, and a watchdog that fails the test if
//  a replay ever nests a gate unit (the gate is non-reentrant: nesting hangs).
//

import Foundation
import Testing
@testable import TravelLog

/// Main-actor log for what the seams saw (closures can't mutate captured vars).
@MainActor
final class IntakeLog {
    var outcomes: [IngestOutcome] = []
    var liveBatches = 0
    var injected = false
}

@MainActor
@Suite("Location intake drain", .serialized)
struct LocationIntakeTests {

    private struct Harness {
        let container: ModelContainer
        let pings: PingRecorder
        let visits: VisitRecorder
        let inboxDirectory: URL
        let defaults: UserDefaults
        let suite: String

        @MainActor
        func intake(_ inbox: LocationInbox? = nil) -> LocationIntake {
            let intake = LocationIntake(
                inbox: inbox ?? LocationInbox(directory: inboxDirectory),
                pingRecorder: pings, visitRecorder: visits, gate: .shared, defaults: defaults)
            intake.retryDelays = [.milliseconds(5)]
            return intake
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: inboxDirectory)
        }
    }

    private func makeHarness() throws -> Harness {
        let container = try TestSupport.makeInMemoryContainer()
        let suite = "LocationIntakeTests-\(UUID().uuidString)"
        return Harness(
            container: container,
            pings: PingRecorder(modelContainer: container),
            visits: VisitRecorder(modelContainer: container),
            inboxDirectory: InboxFixture.directory(),
            defaults: try #require(UserDefaults(suiteName: suite)),
            suite: suite)
    }

    /// Fails (instead of hanging the suite) if `work` does not finish: a
    /// replay that nested a `PipelineGate` unit would wait on itself forever.
    private func withWatchdog(seconds: Double = 30, _ work: @escaping @MainActor () async -> Void) async {
        let done = LocationLockBox(false)
        let task = Task { @MainActor in
            await work()
            done.value = true
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !done.value, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(done.value, "the drain did not finish: a nested gate unit deadlocks")
        if !done.value { task.cancel() }
    }

    private func pingCount(_ container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<LocationPing>())
    }

    private func visitCount(_ container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<Visit>())
    }

    @Test func heldCallbacksReplayInOrderThroughTheRealGateThenGoLive() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let intake = h.intake()
        let log = IntakeLog()
        intake.install(live: .init(
            onLocations: { _ in log.liveBatches += 1 },
            onVisit: { _ in }))
        #expect(intake.mode == .inbox)

        // A, B, A an hour apart: the hex re-entry count is 2 for A only when
        // the replay keeps arrival order (A, A, B would count A once).
        await intake.handleLocations([InboxFixture.fix(0, latitude: 44.3)])
        await intake.handleVisit(InboxFixture.visit(arrival: 600, departure: 1_800))
        await intake.handleLocations([InboxFixture.fix(3_600, latitude: 44.8)])
        await intake.handleLocations([InboxFixture.fix(7_200, latitude: 44.3)])
        #expect(try pingCount(h.container) == 0)
        #expect(log.liveBatches == 0)

        await withWatchdog {
            await intake.storeBecameActive()?.value
        }
        #expect(intake.mode == .live)
        #expect(intake.drainCounts.committed == 4)
        #expect(try pingCount(h.container) == 3)
        #expect(try visitCount(h.container) == 1)
        let hexes = try ModelContext(h.container).fetch(FetchDescriptor<HexVisit>())
        #expect(hexes.map(\.visitCount).sorted() == [1, 2])
        #expect(intake.inbox.isEmpty)

        // Live now: no inbox, the live handlers.
        await intake.handleLocations([InboxFixture.fix(9_000)])
        #expect(log.liveBatches == 1)
        #expect(intake.inbox.isEmpty)
    }

    @Test func retryRequiredKeepsTheCursorUntilTheRecordCommits() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let intake = h.intake()
        await intake.handleLocations([InboxFixture.fix(0)])
        await intake.handleVisit(InboxFixture.visit(arrival: 600, departure: 1_800))
        await h.pings.setFailNextLiveSaveForTesting(true)
        await h.visits.setFaultsForTesting([.save])

        let log = IntakeLog()
        intake.afterRecordBeforeCommitForTesting = { log.outcomes.append($0) }
        await withWatchdog {
            await intake.storeBecameActive()?.value
        }
        #expect(log.outcomes == [.retryRequired, .committed, .retryRequired, .committed])
        #expect(intake.drainCounts.retryRequired == 2)
        #expect(intake.drainCounts.committed == 2)
        #expect(try pingCount(h.container) == 1)
        #expect(try visitCount(h.container) == 1)
        // The replay path never fills the live retry buffer.
        #expect(await h.visits.failedObservationCountForTesting == 0)
    }

    @Test func fixesBeforeTheAcceptanceFloorAreRejectedAndPassed() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        h.defaults.set(InboxFixture.base.addingTimeInterval(1_000), forKey: PingRecorder.liveAcceptanceFloorKey)
        let intake = h.intake()
        await intake.handleLocations([InboxFixture.fix(0)])
        await intake.handleLocations([InboxFixture.fix(2_000)])
        let log = IntakeLog()
        intake.afterRecordBeforeCommitForTesting = { log.outcomes.append($0) }
        await withWatchdog {
            await intake.storeBecameActive()?.value
        }
        #expect(log.outcomes == [.rejected(.beforeAcceptanceFloor), .committed])
        #expect(try pingCount(h.container) == 1)
    }

    @Test func callbacksDuringTheDrainQueueBehindIt() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let intake = h.intake()
        let log = IntakeLog()
        intake.install(live: .init(onLocations: { _ in log.liveBatches += 1 }, onVisit: { _ in }))
        await intake.handleLocations([InboxFixture.fix(0, latitude: 44.3)])
        intake.afterRecordBeforeCommitForTesting = { _ in
            guard !log.injected else { return }
            log.injected = true
            // Arrives while draining: must go to the inbox, not live.
            #expect(intake.mode == .draining)
            await intake.handleLocations([InboxFixture.fix(3_600, latitude: 44.8)])
        }
        await withWatchdog {
            await intake.storeBecameActive()?.value
        }
        #expect(log.liveBatches == 0)
        #expect(intake.drainCounts.committed == 2)
        #expect(try pingCount(h.container) == 2)
        #expect(intake.mode == .live)
    }

    @Test func aCrashAfterCommitBeforeTheCursorReplaysAsARedelivery() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let first = h.intake()
        await first.handleLocations([InboxFixture.fix(0)])
        await first.handleVisit(InboxFixture.visit(arrival: 600, departure: 1_800))
        struct Crash: Error {}
        first.afterRecordBeforeCommitForTesting = { _ in throw Crash() }
        await withWatchdog {
            await first.storeBecameActive()?.value
        }
        #expect(try pingCount(h.container) == 1)

        // Next launch: a new intake over the same files and store.
        let second = h.intake()
        await withWatchdog {
            await second.storeBecameActive()?.value
        }
        #expect(second.mode == .live)
        #expect(try pingCount(h.container) == 1)
        #expect(try visitCount(h.container) == 1)
    }

    @Test func anUndecodableRecordIsRejectedNotRetried() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let inbox = LocationInbox(directory: h.inboxDirectory)
        inbox.append(InboxFixture.record(0))
        let handle = try FileHandle(forWritingTo: inbox.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{}\n".utf8))
        try handle.close()
        let intake = h.intake(LocationInbox(directory: h.inboxDirectory))
        let log = IntakeLog()
        intake.afterRecordBeforeCommitForTesting = { log.outcomes.append($0) }
        await withWatchdog {
            await intake.storeBecameActive()?.value
        }
        #expect(log.outcomes == [.committed, .rejected(.undecodable)])
    }

    @Test func aRecordHeldInMemoryIsWrittenOnceTheDiskTakesItWithoutAnotherCallback() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let inbox = LocationInbox(directory: h.inboxDirectory)
        let refused = LocationLockBox(true)
        inbox.appendFaultForTesting = { refused.value ? POSIXError(.ENOSPC) : nil }
        let intake = h.intake(inbox)
        await intake.handleVisit(InboxFixture.visit(arrival: 600, departure: 1_800))
        #expect(inbox.backlogCount == 1)
        // Space is freed; nothing else arrives.
        refused.value = false
        let deadline = ContinuousClock.now + .seconds(10)
        while inbox.backlogCount > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(inbox.backlogCount == 0)
        // On disk: a new process (fresh inbox) reads it.
        #expect(try InboxFixture.drainAll(LocationInbox(directory: h.inboxDirectory)).count == 1)
    }

    @Test func aStoreSwapHoldPausesAReplayAndCapturesUntilReleased() async throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let intake = h.intake()
        intake.install(live: .init(onLocations: { _ in }, onVisit: { _ in }))
        for hour in 0..<3 {
            await intake.handleLocations([InboxFixture.fix(Double(hour) * 3_600, latitude: 44 + Double(hour) / 10)])
        }
        // The first replayed record asks for the hold (as a swap would).
        let holding = LockedTask()
        intake.afterRecordBeforeCommitForTesting = { _ in
            guard holding.task == nil else { return }
            holding.task = Task { @MainActor in await intake.holdForStoreSwap() }
            try await Task.sleep(for: .milliseconds(20))
        }
        await withWatchdog {
            await intake.storeBecameActive()?.value
            await holding.task?.value
        }
        // Paused after the record in flight; callbacks go to the inbox.
        #expect(intake.mode == .inbox && intake.swapHold)
        #expect(try pingCount(h.container) == 1)
        await intake.handleLocations([InboxFixture.fix(4 * 3_600, latitude: 44.9)])
        #expect(try pingCount(h.container) == 1)
        #expect(intake.storeBecameActive() == nil)

        intake.afterRecordBeforeCommitForTesting = nil
        intake.release(.storeSwap)
        await withWatchdog {
            while intake.mode != .live { try? await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(try pingCount(h.container) == 4)
        #expect(intake.inbox.isEmpty)
    }

    @Test func anEmptyInboxGoesLiveAtOnce() throws {
        let h = try makeHarness()
        defer { h.cleanUp() }
        let intake = h.intake()
        #expect(intake.storeBecameActive() == nil)
        #expect(intake.mode == .live)
    }
}

/// A task one closure sets and another awaits (main actor only).
@MainActor
private final class LockedTask {
    var task: Task<Void, Never>?
}
