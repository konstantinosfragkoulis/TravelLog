//
//  ReplicaSyncController.swift
//  TravelLogTestSupport
//
//  `CloudSyncController`'s update side for one simulated device: the start
//  gate (the real `MigrationStartCheck.evaluate` against the real launch
//  coordinator as `MigrationSyncGate`), the account policy, the legacy
//  deletes made tombstones before the engine first starts (the real
//  `LegacyDeleteIntent`), the engine's start, the handoff evaluation (the
//  real `MigrationHandoffEvaluator` with the replica engine's readiness,
//  legacy-delete tombstones and held keys), the marker saved again after a
//  zone reset, divergence recording and "Use iCloud Versions", and the one
//  look in iCloud for an empty store. The production controller is a
//  singleton over a real `CKContainer`; this keeps its decisions and order,
//  awaits what it runs in detached tasks (so a test sees every effect), and
//  drives the engine explicitly (`sync()`).
//

import Foundation
@testable import TravelLog

@MainActor
final class ReplicaSyncController {
    enum Phase: Equatable {
        case off, running, signedOut, accountChanged, waitingForUpdate, checkingAccount
    }

    let services: FakeCloudServices
    let defaults: UserDefaults
    let store: any SyncStore
    private(set) weak var gate: (any MigrationSyncGate)?
    private(set) var phase: Phase = .off
    private(set) var engine: ReplicaSyncEngine?
    private(set) var reports: [CloudSyncEngineReport] = []
    /// Every start decision, in order.
    private(set) var startDecisions: [MigrationStartCheck.Decision] = []
    private(set) var handoffOutcomes: [MigrationHandoffEvaluator.Outcome] = []
    private(set) var rehydrations: [EmptyStoreRehydration] = []
    /// Every legacy-delete step before an engine start (`LegacyDeleteIntent`).
    private(set) var legacyDeleteOutcomes: [LegacyDeleteIntent.Outcome] = []
    private var gapCheckedThisLaunch = false
    private var markerCheckedThisLaunch = false
    /// `CloudSyncController.engineHasFetched`.
    private var engineHasFetched = false
    /// This launch (`LegacyDeleteIntent.launchID`): each `CloudDevice.launch`
    /// makes a new controller, as a new process would.
    private(set) var launch = UUID()
    /// Runs once after the marker repair's awaits, before its checks: a test
    /// delivers the reports that race the repair there.
    var duringResaveAwait: (@MainActor () async -> Void)?
    /// The empty-store look in flight (`CloudSyncController.rehydration`).
    private(set) var isRehydrating = false
    /// Faults for the next engine started.
    var engineCrashes: [ReplicaFaultPoint: Int] = [:]

    init(gate: any MigrationSyncGate, store: any SyncStore, services: FakeCloudServices, defaults: UserDefaults) {
        self.gate = gate
        self.store = store
        self.services = services
        self.defaults = defaults
    }

    var lastSyncedUser: String? { defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) }

    // MARK: Start (CloudSyncController.start)

    func start() async {
        guard engine == nil, !isRehydrating,
              defaults.bool(forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled) else { return }
        guard let user = services.account.current else {
            phase = .signedOut
            return
        }
        let store = self.store
        let decision = await MigrationStartCheck.evaluate(
            gate: gate, account: user, defaults: defaults, lookup: services, accounts: services.account,
            handoffs: services, userRows: { try MigrationStartCheck.holdsUserRows(store) })
        startDecisions.append(decision)
        switch decision {
        case .notActive:
            phase = .waitingForUpdate
            return
        case .rehydrate:
            phase = .waitingForUpdate
            await rehydrate(account: user)
            return
        case .notReady:
            phase = .checkingAccount
            return
        case .needsConfirmation:
            phase = .accountChanged
            return
        case .start:
            break
        }
        let established = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: user, accounts: services.account, deleteIDs: services, store: store, launch: launch)
        legacyDeleteOutcomes.append(established)
        if case .retryLater = established {
            phase = .checkingAccount
            return
        }
        guard engine == nil else { return }
        defaults.set(user, forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        let scope = SyncScope(userRecordName: user, zoneName: SyncRecordNaming.zoneName)
        let engine = ReplicaSyncEngine(store: store, services: services, scope: scope, tracksDivergence: handoffIsOpen)
        for (point, times) in engineCrashes { await engine.crash(at: point, times: times) }
        engineCrashes = [:]
        do {
            try await engine.start()
        } catch {
            return
        }
        self.engine = engine
        engineHasFetched = false
        phase = .running
        await syncDidStart()
    }

    /// The device relaunched: the engine (and this launch's state) is gone.
    func relaunch() {
        launch = UUID()
        engine = nil
        phase = .off
        gapCheckedThisLaunch = false
        markerCheckedThisLaunch = false
    }

    func stop() async {
        await engine?.stop()
        engine = nil
        phase = .off
    }

    /// `adoptCurrentAccount`: the user confirms the signed-in account.
    func adoptCurrentAccount() async {
        guard let user = services.account.current else { return }
        defaults.set(user, forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        await stop()
        await start()
    }

    /// `invalidateAccountBoundState`, on an account change.
    func accountChanged() async {
        if let engine, await !engine.isRunning { self.engine = nil }
        let account = services.account.current
        if let gate, gate.cloudFacts != nil {
            var state = gate.loadCloudState()
            let kept = AccountOwnership.invalidated(state.ownership, newAccount: account, lastSyncedUser: lastSyncedUser)
            if kept != state.ownership {
                state.ownership = kept
                try? gate.saveCloudState(state)
            }
        }
    }

    private var handoffIsOpen: Bool {
        guard let gate, let facts = gate.cloudFacts else { return false }
        return !(gate.loadCloudState().handoff ?? facts.initialHandoff).isFinal
    }

    private func syncDidStart() async {
        if let engine {
            let counts = await engine.divergenceCounts
            if counts.total > 0 { recordDivergence(total: counts.total, unresolved: counts.unresolved) }
            await queueStandingDeletes(engine: engine, account: engine.scope.userRecordName)
        }
        await evaluateHandoffIfDue()
    }

    /// `CloudSyncController.queueStandingDeletes`.
    private func queueStandingDeletes(engine: ReplicaSyncEngine, account: String) async {
        guard let gate, let facts = gate.cloudFacts else { return }
        let state = gate.loadCloudState()
        let standing = CloudSyncController.standing(state, account: account)
        guard !(state.handoff ?? facts.initialHandoff).isFinal, !standing.isEmpty else { return }
        _ = try? await engine.tombstoneLegacyDeletes(standing)
    }

    // MARK: Rehydration (CloudSyncController.rehydrate)

    private func rehydrate(account: String) async {
        guard !isRehydrating, let gate else { return }
        isRehydrating = true
        let result = await gate.rehydrateEmptyStore(account: account)
        rehydrations.append(result)
        let current = services.account.current
        isRehydrating = false
        switch result {
        case .hydrated:
            recordEmptyStoreRecheck(.hydrated)
            await start()
        case .notNeeded(let outcome):
            if current == account { recordEmptyStoreRecheck(outcome) }
            await start()
        case .retryLater:
            phase = .checkingAccount
        }
    }

    private func recordEmptyStoreRecheck(_ outcome: MigrationCloudState.EmptyStoreRecheck.Outcome) {
        guard let gate, gate.cloudFacts != nil else { return }
        var state = gate.loadCloudState()
        state.emptyStoreRecheck = .init(outcome: outcome, at: .now)
        try? gate.saveCloudState(state)
    }

    // MARK: Sync

    /// Fetch, then send, until a round changes nothing (or `rounds` ran).
    /// Reports are handled after each step, as the controller would.
    @discardableResult
    func sync(rounds: Int = 6) async throws -> Int {
        var ran = 0
        for _ in 0..<rounds {
            guard let engine, phase == .running else { break }
            let uploadsBefore = services.server.uploads.count
            try await engine.fetch()
            await drainReports()
            guard self.engine != nil else { break }
            try await engine.send()
            await drainReports()
            ran += 1
            let quiet = services.server.uploads.count == uploadsBefore
            if quiet, await engine.pendingCount == 0 { break }
        }
        return ran
    }

    /// One fetch on its own (CKSyncEngine schedules fetches and sends
    /// independently; a relaunch may send before it fetches).
    func fetchOnce() async throws {
        guard let engine, phase == .running else { return }
        try await engine.fetch()
        await drainReports()
    }

    /// One send on its own.
    func sendOnce() async throws {
        guard let engine, phase == .running else { return }
        try await engine.send()
        await drainReports()
    }

    private func drainReports() async {
        guard let engine else { return }
        for report in await engine.takeReports() {
            reports.append(report)
            await receive(report)
        }
    }

    /// A report as the engine would send it (a test stands in for events
    /// the replica engine does not produce, such as a zone reset).
    func receive(_ report: CloudSyncEngineReport) async {
        switch report {
        case .fetchFinished:
            engineHasFetched = true
            if let scope = engine?.scope { await checkMarkerOnce(scope: scope) }
            await evaluateHandoffIfDue()
        case .sent:
            await evaluateHandoffIfDue()
        case .zoneReset:
            engineHasFetched = false
            if let scope = engine?.scope { markerLost(in: scope) }
        case .divergence(let total, let unresolved):
            recordDivergence(total: total, unresolved: unresolved)
        case .signedOut:
            phase = .signedOut
            engine = nil
            await accountChanged()
        case .accountChanged:
            phase = .accountChanged
            engine = nil
            await accountChanged()
        default:
            break
        }
    }

    // MARK: Delete All Data

    /// `CloudSyncController.forgetWipedData` (DataWipe's post-commit effect
    /// and `migrationDidActivate`): through the engine, or the store-wide
    /// pass with sync off.
    func forgetWipedData() async {
        if let engine {
            await engine.forgetWipedData()
            await drainReports()
            return
        }
        try? CloudSyncEngine.forgetWipedData(in: store)
    }

    /// The store's local-change handler after a commit.
    func localChangesCommitted() async {
        guard let engine else { return }
        await engine.localChangesCommitted()
        await drainReports()
    }

    // MARK: Divergence

    private func recordDivergence(total: Int, unresolved: Int) {
        guard let gate, gate.cloudFacts != nil else { return }
        var state = gate.loadCloudState()
        let resolvedAt = unresolved == 0 ? (state.divergence?.resolvedAt ?? .now) : nil
        let divergence = MigrationCloudState.Divergence(total: total, unresolved: unresolved, resolvedAt: resolvedAt)
        if state.divergence != divergence {
            state.divergence = divergence
            try? gate.saveCloudState(state)
        }
    }

    /// `CloudSyncController.wipeOverrodeDivergence` (WP7's retirement callback).
    func wipeOverrodeDivergence() async {
        guard let engine else { return }
        await engine.forgetWipedData()
        await drainReports()
        let counts = await engine.divergenceCounts
        recordDivergence(total: counts.total, unresolved: counts.unresolved)
        gapCheckedThisLaunch = false
        await evaluateHandoffIfDue()
    }

    /// "Use iCloud Versions".
    func useICloudVersions() async {
        guard let engine else { return }
        await engine.acknowledgeDivergences()
        let counts = await engine.divergenceCounts
        recordDivergence(total: counts.total, unresolved: counts.unresolved)
        gapCheckedThisLaunch = false
        await evaluateHandoffIfDue()
    }

    // MARK: Handoff (CloudSyncController.evaluateHandoffIfDue, apply)

    /// `CloudSyncController.markerLost(in:)`.
    private func markerLost(in scope: SyncScope) {
        guard let gate, gate.cloudFacts != nil,
              let state = MigrationHandoff.markerLost(gate.loadCloudState(), account: scope.userRecordName)
        else { return }
        try? gate.saveCloudState(state)
    }

    /// `CloudSyncController.checkMarkerOnce`.
    private func checkMarkerOnce(scope: SyncScope) async {
        guard !markerCheckedThisLaunch, let gate, gate.cloudFacts != nil,
              gate.loadCloudState().doneHandoffAccount == scope.userRecordName else { return }
        markerCheckedThisLaunch = true
        guard await services.markerPresence() == .absent else { return }
        guard engine?.scope == scope else { return }
        markerLost(in: scope)
        await evaluateHandoffIfDue()
    }

    /// `CloudSyncController.resaveMarkerIfDue`.
    private func resaveMarkerIfDue(
        _ repair: MigrationCloudState.MarkerRepair, facts: MigrationCloudFacts, engine: ReplicaSyncEngine
    ) async {
        let evaluator = MigrationHandoffEvaluator(
            accounts: services.account, oldZone: services, store: services, deleteIDs: services)
        let account = engine.scope.userRecordName
        guard (try? await services.account.currentUserRecordName()) == account,
              let readiness = try? await engine.handoffReadiness(), readiness.isReady else { return }
        // Stands for reports the production controller receives while it awaits.
        if let duringResaveAwait { self.duringResaveAwait = nil; await duringResaveAwait() }
        guard self.engine === engine, engineHasFetched, let gate,
              gate.loadCloudState().markerRepair == repair else { return }
        guard await evaluator.resaveMarker(rowCount: readiness.rowCount, completedAt: .now, runID: facts.runID)
        else { return }
        guard self.engine === engine,
              let state = MigrationHandoff.markerRepaired(gate.loadCloudState(), repair) else { return }
        try? gate.saveCloudState(state)
    }

    func evaluateHandoffIfDue() async {
        guard let gate, let facts = gate.cloudFacts, let engine, phase == .running else { return }
        let scope = engine.scope
        let state = gate.loadCloudState()
        let handoff = state.handoff ?? facts.initialHandoff
        if let repair = state.markerRepair, repair.account == scope.userRecordName,
           state.doneHandoffAccount == repair.account {
            if engineHasFetched { await resaveMarkerIfDue(repair, facts: facts, engine: engine) }
            return
        }
        guard !handoff.isFinal else { return }
        if case .coverageGap = handoff, gapCheckedThisLaunch { return }
        if let blocked = MigrationHandoffEvaluator.precondition(
            facts: facts, ownership: state.ownership, account: scope.userRecordName) {
            if blocked == .notApplicable { apply(blocked, account: scope.userRecordName) }
            return
        }
        let evaluator = MigrationHandoffEvaluator(
            accounts: services.account, oldZone: services, store: services, deleteIDs: services)
        let outcome = await evaluator.evaluate(
            facts: facts, ownership: state.ownership, account: scope.userRecordName,
            keptProof: state.keptTableProof, standing: CloudSyncController.standing(state, account: scope.userRecordName),
            readiness: { try await engine.handoffReadiness() },
            tombstones: { keys in try await engine.tombstoneLegacyDeletes(keys) })
        handoffOutcomes.append(outcome)
        guard self.engine === engine else { return }
        apply(outcome, account: scope.userRecordName)
    }

    private func apply(_ outcome: MigrationHandoffEvaluator.Outcome, account: String) {
        guard let gate else { return }
        var state = gate.loadCloudState()
        switch outcome {
        case .wrote(let at):
            state.handoff = .done(at: at)
            state.handoffAccount = account
        case .gap(let gap):
            gapCheckedThisLaunch = true
            state.handoff = .coverageGap(gap.total)
        case .notApplicable:
            state.handoff = .notApplicable
        case .waiting, .failed:
            return
        }
        try? gate.saveCloudState(state)
    }
}
