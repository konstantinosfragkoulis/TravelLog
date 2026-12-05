//
//  WipeCleanupReplayTests.swift
//  TravelLogDataTests
//
//  Delete All Data's post-commit cleanup is keyed on the committed wipe
//  receipt: an app that ends after the commit and before the cleanup ran
//  through finishes it at the next launch, before any activation handler,
//  once per receipt. A rolled-back wipe owes nothing, and state built after
//  a cleanup that ran through is never cleared by a later launch.
//

import Foundation
import Testing
@testable import TravelLog

/// What the replayed cleanup touched.
@MainActor
private final class ReplayLog {
    var replays: [DataWipe.CleanupReplay] = []
    var notifications = 0
    var privateFiles = 0
    var dissolvedQueue = 0
    var acknowledgements = 0
    var retirements = 0
    var cacheClears = 0
    var inboxFiles: [Set<Int>?] = []
    var fingerprintAtActivation: String??
}

@MainActor
@Suite("Delete All Data replays its cleanup after a crash", .serialized)
struct WipeCleanupReplayTests {

    private func activeDevice() async throws -> (MigrationDevice, LaunchCoordinator) {
        let device = try await MigrationDevice.make()
        try device.writeLegacyFamily(.appGroup)
        let coordinator = await device.launch()
        try #require(coordinator.state == .active)
        // The launch's own retirement check runs detached: settled before
        // the test wipes, or it could retire the test's receipt first.
        await coordinator.settleWipeLaunchWorkForTesting()
        return (device, coordinator)
    }

    private func defaults() throws -> (UserDefaults, String) {
        let suite = "WipeCleanupReplayTests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func recording(_ log: ReplayLog) -> DataWipe.SideEffects {
        var effects = DataWipe.SideEffects.isolated
        effects.removeAllNotifications = { log.notifications += 1 }
        effects.removePrivateFiles = { files in
            log.privateFiles += 1
            log.inboxFiles.append(files)
            return true
        }
        effects.clearDissolvedQueue = { log.dissolvedQueue += 1 }
        effects.clearTemporaryHomeAcknowledgements = { log.acknowledgements += 1 }
        effects.retireUpdateFiles = { _ in log.retirements += 1; return .disabled }
        return effects
    }

    /// Pre-wipe device state the cleanup clears.
    private func seed(_ defaults: UserDefaults) {
        defaults.set(Date.distantPast, forKey: VisitRecorder.acceptanceFloorKey)
        defaults.set(Date.distantPast, forKey: PingRecorder.liveAcceptanceFloorKey)
        defaults.set("pre-wipe", forKey: HomeAreaHealing.fingerprintKey)
        defaults.set(Data("pre-wipe".utf8), forKey: FlightTimeOverrides.defaultsKey)
    }

    private func replay(_ defaults: UserDefaults, _ log: ReplayLog) -> WipeReplay {
        let effects = recording(log)
        return WipeReplay(
            finishCleanup: { container in
                log.replays.append(DataWipe.finishInterruptedCleanup(
                    container: container, defaults: defaults, sideEffects: effects))
            },
            finishCacheClearing: { container in
                await DataWipe.finishInterruptedCacheClearing(
                    container: container, defaults: defaults, clear: { log.cacheClears += 1 })
            })
    }

    private func relaunch(_ device: MigrationDevice, _ defaults: UserDefaults, _ log: ReplayLog) async -> LaunchCoordinator {
        device.wipeReplay = replay(defaults, log)
        let next = device.coordinator()
        next.onActivated {
            log.fingerprintAtActivation = .some(defaults.string(forKey: HomeAreaHealing.fingerprintKey))
        }
        next.bootstrap()
        next.runIfPossible()
        await next.settleForTesting()
        return next
    }

    /// The app ended right after the commit: the cleanup never recorded
    /// itself (its defaults are restored by the caller).
    private func forgetCleanup(_ container: ModelContainer) throws {
        try container.database.write { db in
            _ = try db.run("DELETE FROM \"store_meta\" WHERE \"key\" = ?", [.text(DataWipe.cleanupFinishedMetaKey)])
        }
    }

    private func waitForCacheClearing(_ defaults: UserDefaults, of id: UUID) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while defaults.string(forKey: DataWipe.cachesClearedKey) != id.uuidString, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(defaults.string(forKey: DataWipe.cachesClearedKey) == id.uuidString)
    }

    // MARK: Crash after the commit

    @Test func aCrashAfterTheCommitFinishesTheCleanupOnceOnRelaunch() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        seed(defaults)
        // The app ends right after the commit: the cleanup only ever wrote
        // this suite, so restoring it is the state the commit left.
        let beforeWipe = try #require(defaults.persistentDomain(forName: suite))
        var wiping = DataWipe.SideEffects.isolated
        wiping.inboxFileNumbers = { [7, 9] }
        #expect(DataWipe.execute(container: coordinator.runner.container, defaults: defaults, sideEffects: wiping))
        let receipt = try #require(try WipeReceipt.committed(in: coordinator.runner.container))
        #expect(receipt.inboxFiles == [7, 9])
        defaults.setPersistentDomain(beforeWipe, forName: suite)
        try forgetCleanup(coordinator.runner.container)
        #expect(defaults.string(forKey: DataWipe.cleanupFinishedKey) == nil)

        let log = ReplayLog()
        let next = await relaunch(device, defaults, log)
        #expect(next.state == .active)
        #expect(log.replays == [.replayed(receipt.id, succeeded: true)])
        // Finished before any activation handler ran.
        #expect(log.fingerprintAtActivation == .some(nil))
        #expect(defaults.object(forKey: FlightTimeOverrides.defaultsKey) == nil)
        // The floors rise to the receipt, the commit's time.
        #expect(defaults.object(forKey: VisitRecorder.acceptanceFloorKey) as? Date == receipt.committedAt)
        #expect(defaults.object(forKey: PingRecorder.liveAcceptanceFloorKey) as? Date == receipt.committedAt)
        #expect(log.notifications == 1 && log.privateFiles == 1 && log.dissolvedQueue == 1 && log.acknowledgements == 1)
        // Only the Inbox copies the wipe saw: one delivered since (the app may
        // have been launched to open it) stays.
        #expect(log.inboxFiles == [[7, 9]])
        // The launch retires on its own; the replay doesn't.
        #expect(log.retirements == 0)
        #expect(defaults.string(forKey: DataWipe.cleanupFinishedKey) == receipt.id.uuidString)
        await waitForCacheClearing(defaults, of: receipt.id)
        #expect(log.cacheClears == 1)

        // State built after the cleanup ran through stays on later launches.
        defaults.set(Data("post-wipe".utf8), forKey: FlightTimeOverrides.defaultsKey)
        defaults.set("post-wipe", forKey: HomeAreaHealing.fingerprintKey)
        _ = await relaunch(device, defaults, log)
        #expect(log.replays == [.replayed(receipt.id, succeeded: true), .notOwed])
        #expect(defaults.data(forKey: FlightTimeOverrides.defaultsKey) == Data("post-wipe".utf8))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "post-wipe")
        #expect(log.notifications == 1 && log.cacheClears == 1)
    }

    @Test func aSecondWipeTheAppEndsInIsReplayedForItsOwnReceipt() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let first = try #require(try WipeReceipt.committed(in: container))
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .notOwed)

        seed(defaults)
        let beforeSecond = try #require(defaults.persistentDomain(forName: suite))
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let second = try #require(try WipeReceipt.committed(in: container))
        #expect(second.id != first.id)
        defaults.setPersistentDomain(beforeSecond, forName: suite)
        try forgetCleanup(container)
        #expect(defaults.string(forKey: DataWipe.cleanupFinishedKey) == first.id.uuidString)

        let log = ReplayLog()
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: recording(log))
                == .replayed(second.id, succeeded: true))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == nil)
        #expect(defaults.string(forKey: DataWipe.cleanupFinishedKey) == second.id.uuidString)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .notOwed)
    }

    @Test func aFailedStepIsReportedButNotReplayedAgain() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        defaults.removeObject(forKey: DataWipe.cleanupFinishedKey)
        try forgetCleanup(container)

        let log = ReplayLog()
        var failing = recording(log)
        failing.removePrivateFiles = { _ in log.privateFiles += 1; return false }
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: failing)
                == .replayed(receipt.id, succeeded: false))
        // It ran through: a later launch would erase what the user built since.
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: failing)
                == .notOwed)
        #expect(log.privateFiles == 1)
    }

    // MARK: Nothing owed

    @Test func aRolledBackWipeOwesNoReplay() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        seed(defaults)
        #expect(!DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated,
                                  beforeCommit: { throw CocoaError(.fileWriteUnknown) }))
        let log = ReplayLog()
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: recording(log))
                == .notOwed)
        #expect(await !DataWipe.finishInterruptedCacheClearing(container: container, defaults: defaults,
                                                               clear: { log.cacheClears += 1 }))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "pre-wipe")
        #expect(log.notifications == 0 && log.cacheClears == 0)
    }

    /// The app ended right after committing `receipt`'s wipe.
    private func crashedWipe(_ container: ModelContainer, _ defaults: UserDefaults, _ suite: String) throws -> WipeReceipt {
        seed(defaults)
        let beforeWipe = try #require(defaults.persistentDomain(forName: suite))
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        defaults.setPersistentDomain(beforeWipe, forName: suite)
        try forgetCleanup(container)
        return receipt
    }

    @Test func aLaunchThatCouldNotCheckMeansTheWipeIsNeverReplayedLater() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        let receipt = try crashedWipe(container, defaults, suite)
        #expect(receipt.uncheckedLaunches == 0)

        // A launch that can't read the receipt activates anyway (the user may
        // build state from then on); it is counted. The clock plays no part.
        try container.closeForActivation()
        let log = ReplayLog()
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: recording(log))
                == .unreadable)
        #expect(defaults.integer(forKey: DataWipe.uncheckedLaunchesKey) == 1)
        defaults.set("post-wipe", forKey: HomeAreaHealing.fingerprintKey)

        // The next launch reads it, but must not erase what was built since.
        let reopened = device.container()
        try reopened.attach(mustExist: true)
        #expect(DataWipe.finishInterruptedCleanup(container: reopened, defaults: defaults, sideEffects: recording(log))
                == .abandoned(receipt.id))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "post-wipe")
        #expect(log.notifications == 0 && log.privateFiles == 0)
        #expect(DataWipe.finishInterruptedCleanup(container: reopened, defaults: defaults) == .notOwed)
    }

    @Test func aWipeCommittedAfterAnUncheckedLaunchIsStillReplayed() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        defaults.set(2, forKey: DataWipe.uncheckedLaunchesKey)
        let receipt = try crashedWipe(container, defaults, suite)
        #expect(receipt.uncheckedLaunches == 2)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: recording(ReplayLog()))
                == .replayed(receipt.id, succeeded: true))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == nil)
    }

    @Test func aRanThroughCleanupWhoseStoreRecordFailedGetsItAtTheNextLaunch() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        try forgetCleanup(container)
        defaults.set("post-wipe", forKey: HomeAreaHealing.fingerprintKey)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .notOwed)
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "post-wipe")
        // The durable record is written now: losing defaults later replays nothing.
        defaults.removeObject(forKey: DataWipe.cleanupFinishedKey)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .notOwed)
        let recorded = try container.database.read { db in
            try db.query("SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = ?",
                         [.text(DataWipe.cleanupFinishedMetaKey)]).first?.first
        }
        #expect(recorded == .text(receipt.id.uuidString))
    }

    @Test func anUncheckedLaunchCountedOnlyInTheStoreStillAbandonsTheReplay() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        defaults.set(1, forKey: DataWipe.uncheckedLaunchesKey)
        let receipt = try crashedWipe(container, defaults, suite)
        #expect(receipt.uncheckedLaunches == 1)
        // A later unchecked launch: its defaults count was lost, the store kept its own.
        try container.database.write { db in
            _ = try db.run("INSERT INTO \"store_meta\" (\"key\", \"value\") VALUES (?, ?)",
                           [.text(DataWipe.uncheckedLaunchesMetaKey), .integer(2)])
        }
        #expect(try DataWipe.uncheckedLaunches(container: container, defaults: defaults) == 2)
        // The defaults copy is raised to it.
        #expect(defaults.integer(forKey: DataWipe.uncheckedLaunchesKey) == 2)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .abandoned(receipt.id))
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "pre-wipe")
    }

    @Test func aReceiptWrittenBeforeTheCountDecodesWithoutOne() {
        let id = UUID()
        let legacy = WipeReceipt(sqlValue: .text(#"{"id":"\#(id.uuidString)","committedAt":786089600}"#))
        #expect(legacy?.id == id)
        // Treated as 0: any unchecked launch holds its replay back.
        #expect(legacy?.uncheckedLaunches == nil)
    }

    @Test func theStoreRecordAloneSettlesTheCleanup() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        // Defaults lost with the device's power: the durable store record holds.
        defaults.removeObject(forKey: DataWipe.cleanupFinishedKey)
        defaults.set("post-wipe", forKey: HomeAreaHealing.fingerprintKey)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .notOwed)
        #expect(defaults.string(forKey: HomeAreaHealing.fingerprintKey) == "post-wipe")
    }

    @Test func aReplayRemovesOnlyTheInboxCopiesTheWipeSaw() async throws {
        let inbox = FileManager.default.temporaryDirectory
            .appending(path: "WipeReplayInbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        let older = inbox.appending(path: "before.travellog")
        try Data("pre-wipe".utf8).write(to: older)
        let seen = try #require(OpenedFile.inboxFileNumbers(in: inbox))
        #expect(seen.count == 1)
        // Delivered after the commit; its dates prove nothing (a clock can be
        // set back), its identity does.
        let newer = inbox.appending(path: "after.travellog")
        try Data("post-wipe".utf8).write(to: newer)

        #expect(OpenedFile.removeInboxCopies(in: inbox, only: Set(seen)))
        #expect(!FileManager.default.fileExists(atPath: older.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: newer.path(percentEncoded: false)))
        // A receipt without the list removes none; the wipe itself removes all.
        #expect(OpenedFile.removeInboxCopies(in: inbox, only: []))
        #expect(FileManager.default.fileExists(atPath: newer.path(percentEncoded: false)))
        #expect(OpenedFile.removeInboxCopies(in: inbox))
        #expect(!FileManager.default.fileExists(atPath: newer.path(percentEncoded: false)))
        #expect(OpenedFile.inboxFileNumbers(in: inbox.appending(path: "missing")) == [])
    }

    @Test func aWipeThatCouldNotListTheInboxReplaysWithoutClearingIt() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        var wiping = DataWipe.SideEffects.isolated
        wiping.inboxFileNumbers = { nil }
        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: wiping))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        #expect(receipt.inboxFiles == nil)
        defaults.removeObject(forKey: DataWipe.cleanupFinishedKey)
        try forgetCleanup(container)
        let log = ReplayLog()
        // No copy is removed (any may be new), and the replay says so.
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults, sideEffects: recording(log))
                == .replayed(receipt.id, succeeded: false))
        #expect(log.inboxFiles == [[]])
    }

    @Test func anAttachedStoreAnswersFromItsAttachSnapshotWhenReadsFail() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipt = try crashedWipe(coordinator.runner.container, defaults, suite)

        // The next launch attaches (its writer reads store_meta), then every
        // new read fails: the file can no longer be opened.
        device.closeAll()
        let reopened = device.container()
        try reopened.attach(mustExist: true)
        #expect(reopened.database.attachedMeta.flatMap { WipeReceipt.committed(in: $0) } == receipt)
        let path = device.finalStore.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        #expect(throws: (any Error).self) {
            try reopened.database.read { try StoreMetaSnapshot(reading: $0) }
        }

        // Neither the floors nor the replay can fail to read it; a later
        // reader reads live and fails instead.
        #expect(try WipeReceipt.committedAtActivation(in: reopened) == receipt)
        #expect(throws: (any Error).self) { try WipeReceipt.committed(in: reopened) }
        #expect(device.wipeRetirement.reassertAcceptanceFloors(container: reopened))
        #expect(device.raisedFloor == receipt.committedAt)
        let log = ReplayLog()
        #expect(DataWipe.finishInterruptedCleanup(container: reopened, defaults: defaults, sideEffects: recording(log))
                == .replayed(receipt.id, succeeded: true))
        #expect(defaults.integer(forKey: DataWipe.uncheckedLaunchesKey) == 0)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        try reopened.closeForActivation()
        #expect(reopened.database.attachedMeta?.values == nil)
        #expect(throws: (any Error).self) { try reopened.activationStoreMeta() }
    }

    @Test func aRetirementAfterANewerWipeNeverFallsBackToTheAttachCopy() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = try crashedWipe(coordinator.runner.container, defaults, suite)
        device.closeAll()
        let reopened = device.container()
        try reopened.attach(mustExist: true)
        // A newer wipe commits and is retired after the attach (another
        // connection, so the reopened store has no reader open yet).
        let other = device.container()
        try other.attach(mustExist: true)
        let second = WipeReceipt()
        let context = ModelContext(other)
        context.stageMetaWrite(key: WipeReceipt.metaKey, value: second.sqlValue)
        try context.save()
        #expect(device.wipeRetirement.retire(second, stateStore: device.stateStore) == .retired(second.id, overrodeDivergence: false))
        // Kept open until the end: SQLite reuses a closed connection's file
        // descriptor for the next open of the same file, which would let the
        // reads below through.
        defer { try? other.closeForActivation() }

        let path = device.finalStore.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        // The attach copy still names the first wipe; retirement never uses it.
        #expect(try WipeReceipt.committedAtActivation(in: reopened) == first)
        #expect(device.wipeRetirement.retirePending(container: reopened, stateStore: device.stateStore)
                == .refused(.stateUnreadable))
        #expect(try device.state()?.retiredWipeID == second.id.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(device.wipeRetirement.retirePending(container: reopened, stateStore: device.stateStore)
                == .alreadyRetired(second.id))
    }

    @Test func aHeldInboxStillGetsTheReplayBeforeAnyHandler() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipt = try crashedWipe(coordinator.runner.container, defaults, suite)
        // The floors' reader fails (the inbox is held); the replay still runs.
        device.wipeReceiptUnreadable.value = true
        let log = ReplayLog()
        let next = await relaunch(device, defaults, log)
        #expect(next.state == .active)
        #expect(device.raisedFloor == nil)
        #expect(log.replays == [.replayed(receipt.id, succeeded: true)])
        #expect(log.fingerprintAtActivation == .some(nil))
        device.wipeReceiptUnreadable.value = false
    }

    @Test func anUncheckedLaunchAdvancesEachCopyFromItsOwnValue() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        // The store holds 5; the defaults copy was lost.
        try container.database.write { db in
            _ = try db.run("INSERT INTO \"store_meta\" (\"key\", \"value\") VALUES (?, 5)",
                           [.text(DataWipe.uncheckedLaunchesMetaKey)])
        }
        let receipt = try crashedWipe(container, defaults, suite)
        #expect(receipt.uncheckedLaunches == 5)
        defaults.removeObject(forKey: DataWipe.uncheckedLaunchesKey)
        // An unchecked launch whose store still takes the write: 5 becomes 6,
        // never 1.
        DataWipe.countUncheckedLaunchForTesting(container: container, defaults: defaults)
        #expect(DataWipe.finishInterruptedCleanup(container: container, defaults: defaults) == .abandoned(receipt.id))
        #expect(defaults.integer(forKey: DataWipe.uncheckedLaunchesKey) == 6)
    }

    // MARK: Persistent caches

    @Test func theCacheClearingIsRecordedAgainstTheCommittedReceipt() async throws {
        let (device, coordinator) = try await activeDevice()
        defer { device.cleanUp() }
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = coordinator.runner.container
        var clears = 0
        // Before any wipe: cleared, nothing recorded, nothing owed.
        await DataWipe.clearPersistentCaches(container: container, defaults: defaults, clear: { clears += 1 })
        #expect(defaults.string(forKey: DataWipe.cachesClearedKey) == nil)

        #expect(DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated))
        let receipt = try #require(try WipeReceipt.committed(in: container))
        // The app ended before Settings cleared them: the launch does, once.
        #expect(await DataWipe.finishInterruptedCacheClearing(container: container, defaults: defaults,
                                                              clear: { clears += 1 }))
        #expect(defaults.string(forKey: DataWipe.cachesClearedKey) == receipt.id.uuidString)
        #expect(await !DataWipe.finishInterruptedCacheClearing(container: container, defaults: defaults,
                                                               clear: { clears += 1 }))
        #expect(clears == 2)
    }
}
