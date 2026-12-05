//
//  LocationIntake.swift
//  TravelLog
//
//  Routes Core Location callbacks (plan 1.8). While the store is not active
//  (the one-time move from the SwiftData store is under way, or waits) every
//  callback batch is appended durably to `LocationInbox` before the callback
//  returns. Once the store is active the inbox is drained in order, each
//  record in its OWN top-level `PipelineGate` unit that calls the recorder
//  directly (never the live handlers, which open their own unit: the gate is
//  non-reentrant), and only then do callbacks go live.
//

import Foundation
import UIKit
import os

@MainActor
final class LocationIntake {
    enum Mode: Equatable, Sendable {
        /// The store is not active: callbacks go to the inbox.
        case inbox
        /// The store is active and the inbox is being replayed: callbacks
        /// still go to the inbox, behind what it holds.
        case draining
        /// Callbacks go to the live handlers.
        case live
    }

    /// Today's live behaviour, unchanged (AppDelegate's gate units and
    /// in-memory retry buffers).
    struct LiveHandlers {
        var onLocations: @MainActor ([LiveLocationCandidate]) async -> Void
        var onVisit: @MainActor (VisitObservation) async -> Void
    }

    static let shared = LocationIntake(
        inbox: .shared,
        pingRecorder: AppDelegate.pingRecorder,
        visitRecorder: AppDelegate.visitRecorder,
        gate: .shared)

    private(set) var mode: Mode = .inbox
    let inbox: LocationInbox
    private let pingRecorder: PingRecorder
    private let visitRecorder: VisitRecorder
    private let gate: PipelineGate
    private let defaults: UserDefaults
    private var live: LiveHandlers?
    private var drainTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var holds: Set<Hold> = []
    private var protectedDataObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "com.travellog.app", category: "LocationIntake")

    /// Outcome counts of this process's drains (for the receipt).
    private(set) var drainCounts = MigrationReceipt.InboxCounts()

    /// Backoff after `.retryRequired` (or an inbox read failure).
    var retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)]

    #if DEBUG
    /// Test seam: awaited after a record's gate unit and before its cursor
    /// moves (a crash there must replay the record, absorbed as redelivery).
    var afterRecordBeforeCommitForTesting: (@MainActor (IngestOutcome) async throws -> Void)?
    #endif

    init(inbox: LocationInbox, pingRecorder: PingRecorder, visitRecorder: VisitRecorder,
         gate: PipelineGate, defaults: UserDefaults = .standard) {
        self.inbox = inbox
        self.pingRecorder = pingRecorder
        self.visitRecorder = visitRecorder
        self.gate = gate
        self.defaults = defaults
    }

    /// Installs the routing on `LocationService` synchronously (the pending
    /// SLC event of a background relaunch arrives right after launch).
    func connect(to service: LocationService, live: LiveHandlers) {
        install(live: live)
        service.onLocationUpdate = { [weak self] candidates in
            await self?.handleLocations(candidates)
        }
        service.onVisitObservation = { [weak self] observation in
            await self?.handleVisit(observation)
        }
        if protectedDataObserver == nil {
            protectedDataObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.protectedDataBecameAvailable() }
            }
        }
    }

    /// The live handlers callbacks go to once the inbox is drained.
    func install(live: LiveHandlers) {
        self.live = live
    }

    // MARK: Routing

    func handleLocations(_ candidates: [LiveLocationCandidate]) async {
        guard !candidates.isEmpty else { return }
        switch mode {
        case .live:
            await live?.onLocations(candidates)
        case .inbox, .draining:
            let result = inbox.append(.init(receivedAt: .now, payload: .locations(candidates)))
            if result == .memoryOnly { keepFlushing() }
            logger.info("Held \(candidates.count) fix(es) in the inbox (\(result == .durable ? "durable" : "memory", privacy: .public)).")
        }
    }

    func handleVisit(_ observation: VisitObservation) async {
        switch mode {
        case .live:
            await live?.onVisit(observation)
        case .inbox, .draining:
            let result = inbox.append(.init(receivedAt: .now, payload: .visit(observation)))
            if result == .memoryOnly { keepFlushing() }
            logger.info("Held a visit callback in the inbox (\(result == .durable ? "durable" : "memory", privacy: .public)).")
        }
    }

    private func protectedDataBecameAvailable() {
        inbox.flushBacklog()
    }

    /// The active store is about to be replaced (an empty store's
    /// rehydration, WP6 D4): callbacks go to the inbox again until
    /// `storeBecameActive`, which replays them into the new store.
    /// Why callbacks must stay in the inbox although the store is active.
    enum Hold: Hashable, Sendable {
        /// The store is being replaced (an empty store's rehydration).
        case storeSwap
        /// The wipe receipt could not be read: the acceptance floors are
        /// unknown, so nothing may replay yet.
        case acceptanceFloors
    }

    /// Nothing replays and nothing goes live while any hold is set.
    var swapHold: Bool { !holds.isEmpty }

    /// Holds callbacks in the inbox: a live intake goes back to the inbox,
    /// a replay in progress stops after its current record.
    func hold(_ reason: Hold) {
        holds.insert(reason)
        if mode == .live { mode = .inbox }
    }

    /// `hold(.storeSwap)`, then waits for a replay in progress to stop.
    func holdForStoreSwap() async {
        hold(.storeSwap)
        if let drainTask { await drainTask.value }
    }

    /// When the last hold goes: replay into the store, then go live.
    func release(_ reason: Hold) {
        guard holds.remove(reason) != nil, holds.isEmpty else { return }
        storeBecameActive()
    }

    /// Records held only in memory are written as soon as the disk takes
    /// them, without waiting for another callback, the unlock or activation
    /// (all of which may never come before the process ends).
    private func keepFlushing() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let delays = self?.retryDelays, !delays.isEmpty else { return }
                try? await Task.sleep(for: delays[min(attempt, delays.count - 1)])
                guard let self else { return }
                if self.inbox.flushBacklog() {
                    self.flushTask = nil
                    return
                }
                attempt += 1
            }
        }
    }

    // MARK: Store activation

    /// The store is active: replay what the inbox holds, then go live.
    /// Idempotent; returns the drain task (tests await it).
    @discardableResult
    func storeBecameActive() -> Task<Void, Never>? {
        guard mode != .live, !swapHold else { return nil }
        if let drainTask { return drainTask }
        inbox.flushBacklog()
        if inbox.isEmpty {
            // The usual launch: nothing waits, go live at once.
            mode = .live
            _ = try? inbox.resetIfDrained()
            return nil
        }
        mode = .draining
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.drain()
        }
        drainTask = task
        return task
    }

    /// Replays every record in order. Each record is one top-level gate unit;
    /// the cursor moves only past a committed or rejected record; a record
    /// that needs a retry stops the drain until its backoff ends. The
    /// emptiness check and the switch to live run on the main actor with no
    /// suspension between them, so no callback lands between the two.
    private func drain() async {
        var failures = 0
        var counts = MigrationReceipt.InboxCounts()
        defer {
            drainCounts.committed += counts.committed
            drainCounts.rejected += counts.rejected
            drainCounts.retryRequired += counts.retryRequired
            drainTask = nil
            if counts != MigrationReceipt.InboxCounts() {
                let recorded = counts
                Task.detached(priority: .utility) {
                    _ = try? MigrationReceiptStore.shared.update {
                        $0.inbox.committed += recorded.committed
                        $0.inbox.rejected += recorded.rejected
                        $0.inbox.retryRequired += recorded.retryRequired
                    }
                }
            }
        }
        inbox.flushBacklog()
        while !Task.isCancelled {
            if swapHold {
                // Paused for a store swap; `releaseStoreSwapHold` resumes.
                mode = .inbox
                return
            }
            let entry: LocationInbox.Entry?
            do {
                entry = try inbox.next()
            } catch {
                logger.error("Inbox read failed (\(LocationInbox.describe(error), privacy: .public)); retrying.")
                await backoff(&failures)
                continue
            }
            guard let entry else {
                // Drained: go live before anything else can append.
                mode = .live
                do {
                    try inbox.resetIfDrained()
                } catch {
                    logger.error("Inbox reset failed (\(LocationInbox.describe(error), privacy: .public)); the next launch replays committed records again.")
                }
                logger.info("Inbox drained (\(counts.committed) committed, \(counts.rejected) rejected); location callbacks are live.")
                return
            }
            let outcome = await ingest(entry.content)
            #if DEBUG
            if let hook = afterRecordBeforeCommitForTesting {
                do { try await hook(outcome) } catch { return }
            }
            #endif
            switch outcome {
            case .committed, .rejected:
                if case .committed = outcome { counts.committed += 1 } else { counts.rejected += 1 }
                do {
                    try inbox.commit(entry)
                    failures = 0
                } catch {
                    // The record stays first: replaying it is absorbed as a
                    // redelivery by both recorders.
                    logger.error("Inbox cursor write failed (\(LocationInbox.describe(error), privacy: .public)); retrying.")
                    await backoff(&failures)
                }
            case .retryRequired:
                counts.retryRequired += 1
                await backoff(&failures)
            }
        }
    }

    /// One record through the recorder, in its own top-level gate unit.
    private func ingest(_ content: LocationInbox.Content) async -> IngestOutcome {
        switch content {
        case .undecodable:
            return .rejected(.undecodable)
        case .record(let record):
            // UserDefaults is thread-safe; the SDK just doesn't mark it Sendable.
            let defaults = DefaultsReference(defaults)
            switch record.payload {
            case .locations(let candidates):
                return await gate.runReturning(touching: []) {
                    [recorder = pingRecorder, defaults] () async -> IngestOutcome in
                    let result = await recorder.ingest(
                        candidates, defaults: defaults.value, jumpStateDefaults: defaults.value)
                    // Publish what the save wrote before the gate releases.
                    await StoreChangeTracker.shared.bump(result.changes)
                    return result.outcome
                }
            case .visit(let observation):
                return await gate.runReturning(touching: [.visit]) {
                    [recorder = visitRecorder, defaults] () async -> IngestOutcome in
                    await recorder.ingest(observation, defaults: defaults.value)
                }
            }
        }
    }

    private func backoff(_ failures: inout Int) async {
        let delay = retryDelays[min(failures, retryDelays.count - 1)]
        failures += 1
        try? await Task.sleep(for: delay)
    }
}

/// UserDefaults is documented thread-safe but not marked Sendable.
private nonisolated struct DefaultsReference: @unchecked Sendable {
    let value: UserDefaults
    init(_ value: UserDefaults) { self.value = value }
}
