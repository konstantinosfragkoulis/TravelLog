//
//  MigrationFaultInjectionTests.swift
//  TravelLogDataTests
//
//  WP9: faults across the whole path, over the fake iCloud container. A
//  crash at each of WP5's points during a device's run (from a legacy store
//  and from a hydration), then a relaunch: the device converges on the
//  scenario's rows, the legacy family is untouched, nothing reaches iCloud
//  before the store is active and the account authorized, and no handoff
//  is written without coverage. Then iCloud's own faults (offline probe and
//  mirror, stale mirror, a zone that keeps changing, a handoff or another
//  account appearing mid-hydration, failed ownership lookups, a zone that
//  changes during the handoff's capture) and sync crashes (between a
//  fetched batch and its token, between the server's save and the device
//  learning of it, after a conflict's merge).
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Migration faults across devices (WP9)", .serialized)
struct MigrationFaultInjectionTests {

    /// The points a run passes (adoption, replacement and the empty-store
    /// swap have their own paths).
    nonisolated static let runFaultPoints: [MigrationFaultPoint] = MigrationFaultPoint.allCases.filter {
        $0 != .adoptAfterAttach && $0 != .replaceAfterMove && !$0.rawValue.hasPrefix("rehydrate")
    }

    // MARK: Run crashes (legacy store)

    @Test("A crash during a legacy store's run converges on the next launch, uploads only then, and hands off",
          arguments: runFaultPoints)
    func legacyRunCrash(_ point: MigrationFaultPoint) async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore(all))
        let family = try a.files.familyHashes(.appGroup)
        a.files.faults.arm(point, .crash)

        let first = await a.launch()
        #expect(a.files.faults.hitCount(point) >= 1, "the run never reached \(point.rawValue)")
        if point != .activateAfterActiveState {
            #expect(first.state != .active)
            // Sync waits for the store: nothing goes out, nothing is decided.
            await a.startSync()
            #expect(a.controller?.startDecisions == [.notActive])
            #expect(a.controller?.engine == nil)
        }
        #expect(world.server.uploads.isEmpty)

        await a.launch()
        #expect(a.isActive, "\(point.rawValue): \(String(describing: a.coordinator?.state))")
        #expect(try a.files.state()?.state == .active)
        // The receipt says so too (the exported update report reads it).
        #expect(a.files.receipts.load()?.outcome == .active)
        #expect(try a.files.familyHashes(.appGroup) == family)
        #expect(try a.trips() == all)

        try await a.sync()
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        #expect(Set(a.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(a.isHandedOff)

        // Another device after the handoff gets exactly A's rows.
        let c = try world.device("C")
        await c.launch()
        try await c.sync()
        #expect(try c.dump() == a.dump())
    }

    // MARK: Run crashes (hydration)

    @Test("A crash during a hydrated run converges on the next launch with the old zone's rows",
          arguments: runFaultPoints)
    func hydrationRunCrash(_ point: MigrationFaultPoint) async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let c = try world.device("C")
        c.files.faults.arm(point, .crash)

        let first = await c.launch()
        let reached = c.files.faults.hitCount(point) >= 1
        if reached, point != .activateAfterActiveState { #expect(first.state != .active) }
        if first.state != .active {
            // Sync waits for the store: nothing goes out, nothing is decided.
            await c.startSync()
            #expect(c.controller?.startDecisions == [.notActive])
            #expect(c.controller?.engine == nil)
            await c.launch()
        }
        #expect(c.isActive, "\(point.rawValue): \(String(describing: c.coordinator?.state))")
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == all)
        #expect(world.server.uploads.isEmpty)

        try await c.sync()
        #expect(c.cloudState.ownership?.state == .ownerCurrent)
        #expect(Set(c.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(c.isHandedOff)
        #expect(reached, "a hydrated run never reached \(point.rawValue)")
    }

    // MARK: Empty-store look crashes (D4)

    @Test("A crash during the empty-store look's swap converges: after a relaunch the device holds the old zone's rows and hands off",
          arguments: [MigrationFaultPoint.rehydrateAfterClose, .rehydrateAfterActivatingState,
                      .activateAfterAside, .activateAfterRename, .activateAfterActiveState])
    func emptyStoreLookCrash(_ point: MigrationFaultPoint) async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let c = try world.device("C", account: nil)
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.emptyReason == .noAccount)
        c.account.current = CloudWorld.alice
        c.files.faults.arm(point, .crash)
        await c.startSync()
        #expect(c.files.faults.hitCount(point) >= 1, "the look never reached \(point.rawValue)")
        #expect(c.controller?.engine == nil)
        #expect(world.server.uploads.isEmpty)

        await c.launch()
        #expect(c.isActive, "\(point.rawValue): \(String(describing: c.coordinator?.state))")
        try await c.sync()
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == all)
        #expect(Set(c.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(try c.serverMirrorsStore())
        #expect(c.isHandedOff)
    }

    // MARK: Hydration and iCloud faults

    @Test("An offline probe and a failed mirror import never activate partial data; the retry hydrates")
    func hydrationOffline() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let c = try world.device("C")
        c.services.failNext(.markerPresence)
        await c.launch()
        #expect(c.coordinator?.state == .probingCloud)
        #expect(c.coordinator?.hasPendingRetryForTesting == true)
        #expect(!c.files.finalStoreExists)

        c.hydration.mirror.failRounds(1)
        await c.runAgain()
        #expect(c.coordinator?.state == .probingCloud)
        #expect(!c.files.finalStoreExists)

        await c.runAgain()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == all)
    }

    @Test("A mirror that lags behind a changed record is not taken: hydration waits for the current version")
    func hydrationStaleMirror() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x, world.y])
        var edited = world.x
        edited.name = "Fixtureville loop (renamed on the old app)"
        let renamed = edited
        let server = world.server
        let mirror: FakeHydrationMirror
        let c = try world.device("C")
        mirror = c.hydration.mirror
        let name = try #require(server.oldRecordName(account: CloudWorld.alice, rowID: world.x.id))
        mirror.afterRound = { round in
            guard round == 1 else { return }
            // An old-app device renames X after the mirror's first import;
            // the next import lags and still holds the old version.
            _ = server.writeOldRecord(account: CloudWorld.alice, name: name,
                                      content: .trip(id: renamed.id, name: renamed.name, start: renamed.start, end: renamed.end))
            mirror.lagRounds = 1
        }
        await c.launch()
        #expect(c.isActive)
        #expect(mirror.rounds >= 3)
        #expect(try c.trips() == [renamed, world.y])
    }

    @Test("A zone that changes on every round runs out of time and activates nothing; the retry hydrates all of it")
    func hydrationZoneKeepsChanging() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x])
        let c = try world.device("C")
        c.hydration.timeLimit = .seconds(1)
        let server = world.server
        let added = LockedList<LegacyTrip>()
        let changing = LockedList<Bool>()
        changing.append(true)
        c.hydration.mirror.afterRound = { round in
            guard changing.items.last == true else { return }
            let trip = LegacyTrip.make("Sampleton day \(round)", places: [], day: 100 + round)
            added.append(trip)
            for row in LegacyRowContent.rows(of: trip) { _ = server.writeOldRecord(account: CloudWorld.alice, content: row) }
        }
        await c.launch()
        #expect(c.coordinator?.state == .probingCloud)
        #expect(!c.files.finalStoreExists)
        #expect(try c.files.state()?.state != .active)

        changing.append(false)
        c.hydration.mirror.afterRound = nil
        #expect(added.items.count >= 2)
        c.hydration.timeLimit = .seconds(30)
        await c.runAgain()
        #expect(c.isActive)
        #expect(try c.trips() == ([world.x] + added.items).sorted { $0.start < $1.start })
    }

    @Test("A handoff that appears before a hydrated store activates discards the hydration; the store fills from the new zone")
    func hydrationHandoffAppears() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        // A migrated and uploaded; its handoff write has not gone out yet.
        let a = try await world.migratedDevice("A", trips: all, sync: false)
        a.services.failAlways(.handoffSave)
        try await a.sync()
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))

        let c = try world.device("C")
        let server = world.server
        c.hydration.mirror.afterRound = { round in
            if round == 1 { server.writeHandoff(account: CloudWorld.alice, device: "A") }
        }
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(try c.trips().isEmpty)

        try await c.sync()
        #expect(c.uploads().isEmpty)
        #expect(try c.trips() == all)
        #expect(try c.dump() == a.dump())
    }

    @Test("Another account mid-hydration discards the first account's rows")
    func hydrationAccountChanges() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x, world.y])
        let c = try world.device("C")
        let account = c.account
        c.hydration.mirror.afterRound = { round in
            if round == 1 { account.current = CloudWorld.bob }
        }
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(try c.trips().isEmpty)
        try await c.sync()
        #expect(try c.trips().isEmpty)
        #expect(world.server.newRecords(account: CloudWorld.bob).isEmpty)
    }

    @Test("Failed ownership lookups decide nothing and upload nothing; the next start decides and uploads")
    func ownershipLookupOffline() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore(all))
        await a.launch()
        a.services.failAlways(.lookup)
        await a.startSync()
        #expect(a.controller?.startDecisions == [.notReady])
        #expect(a.cloudState.ownership?.state == .undecided)
        #expect(a.controller?.engine == nil)
        #expect(world.server.uploads.isEmpty)

        a.services.restore(.lookup)
        try await a.sync()
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        #expect(Set(a.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(a.isHandedOff)
    }

    @Test("A record written to the old zone during the handoff's capture is a gap: no handoff")
    func oldZoneChangesDuringCapture() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all, sync: false)
        let late = LegacyTrip.make("Demoport ferry", places: [], day: 50)
        let served = LockedList<Int>()
        world.server.oldZoneWillServe = { server, account in
            served.append(0)
            // An old-app device exports a trip after the capture's full read,
            // before its stabilising re-read.
            if served.items.count == 2 {
                for row in LegacyRowContent.rows(of: late) { _ = server.writeOldRecord(account: account, content: row) }
            }
        }
        try await a.sync()
        // Full read, the re-read that saw the trip, and one that saw nothing new.
        #expect(served.items.count >= 3)
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.handoff == .coverageGap(1))
        #expect(try a.trips() == all)
    }

    // MARK: Old-zone paging

    @Test("Old-zone paging delivers every deletion a page's token passes, between modifications")
    func oldZonePagingKeepsDeletions() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x, world.y])
        let services = FakeCloudServices(server: world.server, device: "P", account: FakeCloudAccount(CloudWorld.alice))
        services.pageSize = 1
        var snapshot = try await OldZoneCapture.capture(account: CloudWorld.alice, source: services)
        #expect(snapshot.records.count == 5)

        // A deletion, then modifications after it: the first delta page ends
        // on the deletion, the next ones on the modifications.
        let staysOfX = world.x.stays.compactMap { world.server.oldRecordName(account: CloudWorld.alice, rowID: $0.id) }
        world.server.deleteOldRecord(account: CloudWorld.alice, name: staysOfX[0])
        var renamed = world.y
        renamed.name = "Sampleton weekend (renamed)"
        for row in LegacyRowContent.rows(of: renamed) { world.server.writeOldRecord(account: CloudWorld.alice, content: row) }
        _ = try await OldZoneCapture.fold(into: &snapshot, source: services)

        let server = world.server.oldRecords(account: CloudWorld.alice)
        #expect(Set(snapshot.records.keys) == Set(server.keys))
        #expect(snapshot.records[staysOfX[0]] == nil)
        #expect(snapshot.records.allSatisfy { $0.value.changeTag == server[$0.key]?.tag })
    }

    // MARK: Sync crashes

    /// A and B migrated and handed off.
    private func twoSyncedDevices() async throws -> (CloudWorld, CloudDevice, CloudDevice) {
        let world = CloudWorld()
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        let b = try await world.migratedDevice("B", trips: all)
        #expect(a.isHandedOff && b.isHandedOff)
        return (world, a, b)
    }

    @Test("A crash after a fetched batch committed (before its outbox effects, or before its token): the refetch applies it again, nothing echoes",
          arguments: [ReplicaFaultPoint.afterRemoteCommit, .fetchAfterApply])
    func crashAfterFetchedBatch(_ point: ReplicaFaultPoint) async throws {
        let (world, a, b) = try await twoSyncedDevices()
        defer { world.cleanUp() }
        try b.renameTrip(world.y.id, to: "Sampleton weekend (B)")
        try await b.sync()
        let yName = SyncRecordNaming.recordName(entity: "trip", id: world.y.id)

        await a.launch()
        a.controller?.engineCrashes = [point: 1]
        await a.startSync()
        await #expect(throws: ReplicaCrash(point: point)) { try await a.controller?.sync() }
        // The batch is in the store already.
        #expect(try a.trips().first { $0.id == world.y.id }?.name == "Sampleton weekend (B)")
        let fetchesBefore = world.server.deliveries(to: "A").count

        let sentBefore = a.allUploads().count
        await a.launch()
        try await a.sync()
        // The token never moved past the batch: the relaunch's first fetch
        // delivered B's version again, and re-applying it sent nothing back.
        let refetch = try #require(world.server.deliveries(to: "A").dropFirst(fetchesBefore).first)
        #expect(refetch.recordNames.contains(yName))
        #expect(a.allUploads().count == sentBefore)
        #expect(try a.trips().first { $0.id == world.y.id }?.name == "Sampleton weekend (B)")
        #expect(try a.dump() == b.dump())
    }

    @Test("A crash after the server saved, before the device learned it: fetch-first or send-first, it converges without a second save",
          arguments: [false, true])
    func crashAfterServerSave(sendFirst: Bool) async throws {
        let (world, a, b) = try await twoSyncedDevices()
        defer { world.cleanUp() }
        try a.renameTrip(world.x.id, to: "Fixtureville loop (A)")
        let xName = SyncRecordNaming.recordName(entity: "trip", id: world.x.id)
        let xSends = { world.server.uploads(by: "A").filter { $0.recordName == xName }.count }
        let before = xSends()
        await a.launch()
        a.controller?.engineCrashes = [.sendAfterServerSave: 1]
        await a.startSync()
        await #expect(throws: ReplicaCrash(point: .sendAfterServerSave)) { try await a.controller?.sync() }
        #expect(xSends() == before + 1)

        await a.launch()
        await a.startSync()
        if sendFirst {
            // The relaunch sends on its stale change tag: the server's answer
            // is a conflict with A's own saved version, merged to no change.
            try await a.controller?.sendOnce()
            #expect(world.server.conflicts(by: "A").contains(xName))
        }
        try await a.sync()
        try await b.sync()
        #expect(xSends() == before + 1)
        #expect(try a.trips().first { $0.id == world.x.id }?.name == "Fixtureville loop (A)")
        #expect(try b.trips().first { $0.id == world.x.id }?.name == "Fixtureville loop (A)")
        #expect(try a.dump() == b.dump())
        #expect(Set(world.server.newRecords(account: CloudWorld.alice).keys) == recordNames(of: [world.x, world.y, world.z]))
    }

    @Test("A crash in a conflict's merge (after its commit, or after its outbox effects): the relaunch keeps A's edit and both devices agree",
          arguments: [ReplicaFaultPoint.afterRemoteCommit, .sendAfterConflictMerge])
    func crashInConflictMerge(_ point: ReplicaFaultPoint) async throws {
        let (world, a, b) = try await twoSyncedDevices()
        defer { world.cleanUp() }
        try b.renameTrip(world.z.id, to: "Testhaven coast (B)")
        try await b.sync()
        try a.renameTrip(world.z.id, to: "Testhaven coast (A)")
        await a.launch()
        a.controller?.engineCrashes = [point: 1]
        await a.startSync()
        // A sends against B's newer version: the fetch fails so the send conflicts.
        a.services.failNext(.newZoneFetch)
        await #expect(throws: ReplicaCrash(point: point)) { try await a.controller?.sync() }
        let zName = SyncRecordNaming.recordName(entity: "trip", id: world.z.id)
        #expect(world.server.conflicts(by: "A").contains(zName))

        await a.launch()
        try await a.sync()
        try await b.sync()
        // The name is A's pending edit of a column B's version did not
        // anchor: the merge keeps it (SyncMerge.perField), on both devices.
        #expect(try a.trips().first { $0.id == world.z.id }?.name == "Testhaven coast (A)")
        #expect(try b.trips().first { $0.id == world.z.id }?.name == "Testhaven coast (A)")
        var expected = [world.x, world.y, world.z]
        expected[2].name = "Testhaven coast (A)"
        #expect(try a.trips() == expected)
        #expect(try a.dump() == b.dump())
    }
}

/// A list a `@Sendable` hook can append to.
nonisolated final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    func append(_ element: Element) { lock.withLock { storage.append(element) } }
    var items: [Element] { lock.withLock { storage } }
}
