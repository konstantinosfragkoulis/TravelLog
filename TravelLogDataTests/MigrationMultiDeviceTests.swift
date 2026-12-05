//
//  MigrationMultiDeviceTests.swift
//  TravelLogDataTests
//
//  WP9: several devices of a few users updating from the released app,
//  over one fake iCloud container (`TravelLogTestSupport/FakeCloud`). Each
//  device runs the real launch coordinator, runner, strict importer and
//  activation over its own files and SQLite store, the real ownership,
//  coverage, handoff and hydration code against the fake container, and
//  `ReplicaSyncEngine` (CloudSyncEngine's instance logic over the real
//  store adapter) for sync. Every scenario checks row content: which
//  trips and stays each device holds, with their names and places, and
//  that devices agree column for column.
//
//  Scenarios M1-M11 are the plan's (MIGRATION-PLAN.md, WP9); M12-M15 cover
//  the WP6 council decisions D2, D3 and D4; M16-M19 Delete All Data while
//  sync keeps a divergence and held versions (WP6 follow-up 3).
//

import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import TravelLog

// MARK: - A simulated device

/// One phone or iPad: its own files, store, defaults, iCloud account and
/// view of the shared container.
@MainActor
final class CloudDevice {
    let name: String
    let files: MigrationDevice
    let account: FakeCloudAccount
    let services: FakeCloudServices
    var hydration: FakeCloudHydrationServices
    let reader = ScenarioLegacyReader()
    let defaults: UserDefaults
    private let suite: String
    private(set) var coordinator: LaunchCoordinator?
    private(set) var controller: ReplicaSyncController?

    init(_ name: String, server: FakeCloudServer, account: String?) throws {
        self.name = name
        files = try MigrationDevice(document: Data())
        self.account = FakeCloudAccount(account)
        services = FakeCloudServices(server: server, device: name, account: self.account)
        hydration = FakeCloudHydrationServices(services: services)
        suite = "MigrationMultiDevice-\(name)-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled)
    }

    /// The old app's store on this device (App Group).
    func installLegacy(_ envelope: LegacyStoreEnvelope) throws {
        try envelope.write(to: files.appGroup.appending(path: LegacyFamily.storeFileName))
    }

    var environment: MigrationEnvironment {
        files.environment(legacyReader: reader, steps: ScenarioVerificationSteps(),
                          activationGuard: HydrationActivationGuard(services: hydration))
    }

    /// Launches the updated app (a new process over the same files): the
    /// coordinator resolves and runs; sync is set up once the store is active.
    @discardableResult
    func launch() async -> LaunchCoordinator {
        controller = nil
        let coordinator = await files.launch(environment: environment, hydration: hydration)
        self.coordinator = coordinator
        controller = ReplicaSyncController(
            gate: coordinator, store: StoreSyncAdapter(container: coordinator.runner.container),
            services: services, defaults: defaults)
        return coordinator
    }

    /// Runs the coordinator again (a retry in the same process) and waits.
    func runAgain() async {
        guard let coordinator else { return }
        coordinator.runIfPossible()
        await coordinator.settleForTesting()
    }

    var isActive: Bool { coordinator?.state == .active }
    var adapter: StoreSyncAdapter { StoreSyncAdapter(container: coordinator!.runner.container) }

    func startSync() async {
        await controller?.start()
    }

    /// Starts sync if needed and syncs until quiet.
    func sync() async throws {
        if controller?.engine == nil { await startSync() }
        try await controller?.sync()
    }

    var cloudState: MigrationCloudState { coordinator?.loadCloudState() ?? MigrationCloudState() }
    var handoff: MigrationHandoff.State? { cloudState.handoff }
    var isHandedOff: Bool { if case .done = handoff { true } else { false } }

    /// This device's uploads of user rows (the per-device photo import
    /// state, a singleton every device syncs, left out).
    func uploads(to account: String? = nil) -> [FakeCloudServer.Upload] {
        allUploads(to: account).filter { !$0.recordName.hasPrefix("photo_import_state") }
    }

    /// Every upload of this device, of any record.
    func allUploads(to account: String? = nil) -> [FakeCloudServer.Upload] {
        services.server.uploads(by: name, account: account)
    }

    // MARK: Content

    /// Every row of every synced table, by entity and id (photo import
    /// state is per-device progress, left out).
    func dump() throws -> [String: [UUID: SyncColumns]] {
        var result: [String: [UUID: SyncColumns]] = [:]
        for entity in SyncRecordNaming.applyOrder where entity != "photo_import_state" {
            let rows = try adapter.rows(of: entity, after: nil, limit: 100_000)
            result[entity] = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.columns) })
        }
        return result
    }

    /// The trips this store holds, as the scenario describes them.
    func trips() throws -> [LegacyTrip] {
        let adapter = adapter
        let stays = try adapter.rows(of: "stay", after: nil, limit: 100_000)
        return try adapter.rows(of: "trip", after: nil, limit: 100_000).map { row in
            LegacyTrip(
                id: row.id, name: row.columns["custom_name"]?.text ?? "",
                start: row.columns["start_date"]?.date ?? .distantPast,
                end: row.columns["end_date"]?.date ?? .distantPast,
                stays: stays.filter { $0.columns["trip_id"] == .blob(CloudSyncEngine.uuidData(row.id)) }
                    .map { stay in
                        LegacyStay(
                            id: stay.id, locality: stay.columns["locality"]?.text ?? "",
                            countryCode: stay.columns["iso_country_code"]?.text ?? "",
                            latitude: stay.columns["centroid_latitude"]?.double ?? .nan,
                            longitude: stay.columns["centroid_longitude"]?.double ?? .nan,
                            start: stay.columns["start_time"]?.date ?? .distantPast,
                            end: stay.columns["end_time"]?.date ?? .distantPast)
                    }
                    .sorted { $0.start < $1.start })
        }
        .sorted { $0.start < $1.start }
    }

    /// Every user row this store holds is in `account`'s new zone with the
    /// same column values (the payloads decoded as a fetch would).
    func serverMirrorsStore(account: String = CloudWorld.alice) throws -> Bool {
        try storeMatchesServer(adapter, server: services.server, account: account)
    }

    func tombstoneGenerations(_ keys: [SyncRowKey]) throws -> [SyncRowKey: Int64] {
        try adapter.tombstones(keys)
    }

    /// The engine's bookkeeping as the store holds it.
    func bookkeeping(account: String) throws -> CloudSyncBookkeeping? {
        let scope = SyncScope(userRecordName: account, zoneName: SyncRecordNaming.zoneName)
        return try adapter.loadSyncState(scope)?.bookkeeping
            .flatMap { try? JSONDecoder().decode(CloudSyncBookkeeping.self, from: $0) }
    }

    /// Deletes trips (and their stays) as the user would, through the store.
    func deleteTrips(_ ids: Set<UUID>) throws {
        let context = ModelContext(coordinator!.runner.container)
        for trip in try context.fetch(FetchDescriptor<Trip>()) where ids.contains(trip.id) {
            for stay in trip.stays ?? [] { context.delete(stay) }
            context.delete(trip)
        }
        try context.save()
    }

    func renameTrip(_ id: UUID, to name: String) throws {
        let context = ModelContext(coordinator!.runner.container)
        for trip in try context.fetch(FetchDescriptor<Trip>()) where trip.id == id { trip.customName = name }
        try context.save()
    }

    /// Records a trip with no stays, as the user would.
    func addTrip(_ name: String, day: Double) throws -> UUID {
        let context = ModelContext(coordinator!.runner.container)
        let trip = Trip(startDate: Date(timeIntervalSinceReferenceDate: 800_000_000 + day * 86_400))
        trip.endDate = trip.startDate.addingTimeInterval(86_400)
        trip.customName = name
        context.insert(trip)
        try context.save()
        return trip.id
    }

    /// Records a home (a table Delete All Data keeps), as the user would.
    func addHome(_ label: String, id: UUID? = nil) throws -> UUID {
        let context = ModelContext(coordinator!.runner.container)
        let home = Home(label: label, latitude: 10.5, longitude: 20.5,
                        startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000))
        if let id { home.id = id }
        context.insert(home)
        try context.save()
        return home.id
    }

    /// Delete All Data, committed: its post-commit effect on sync
    /// (`forgetWipedSyncData`, a detached task in the app) is left to the
    /// test, which runs it, or not yet, as the scenario needs.
    func deleteAllData() -> Bool {
        DataWipe.execute(container: coordinator!.runner.container, defaults: defaults, sideEffects: .isolated)
    }

    /// The scope's saved bookkeeping as raw JSON (what a value kept in it
    /// would show up in).
    func bookkeepingJSON(account: String) throws -> String {
        let scope = SyncScope(userRecordName: account, zoneName: SyncRecordNaming.zoneName)
        return String(decoding: try adapter.loadSyncState(scope)?.bookkeeping ?? Data(), as: UTF8.self)
    }

    func cleanUp() {
        files.cleanUp()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defaults.removePersistentDomain(forName: suite)
    }
}

extension SyncValue {
    var text: String? { if case .text(let value) = self { value } else { nil } }
    var double: Double? { if case .real(let value) = self { value } else { nil } }
    var date: Date? { double.map { Date(timeIntervalSinceReferenceDate: $0) } }
}

// MARK: - A family's iCloud world

/// One user's container and devices, with the trips the scenarios use.
@MainActor
final class CloudWorld {
    nonisolated static let alice = "_alice"
    nonisolated static let bob = "_bob"

    let server = FakeCloudServer()
    private(set) var devices: [CloudDevice] = []
    /// Built v15 documents by content, so two devices that mirrored the same
    /// rows import byte-identical documents (as the real builder would).
    private var documents: [[LegacyTrip]: Data] = [:]

    let x = LegacyTrip.make("Fixtureville loop", places: ["Fixtureville", "Mockford"], day: 0)
    let y = LegacyTrip.make("Sampleton weekend", places: ["Sampleton"], day: 10)
    let z = LegacyTrip.make("Testhaven coast", places: ["Testhaven", "Demoport"], day: 20)

    func device(_ name: String, account: String? = CloudWorld.alice) throws -> CloudDevice {
        let device = try CloudDevice(name, server: server, account: account)
        devices.append(device)
        return device
    }

    func cleanUp() {
        for device in devices { device.cleanUp() }
    }

    private func document(_ trips: [LegacyTrip]) async throws -> Data {
        if let cached = documents[trips] { return cached }
        let data = try await LegacyDocument.make(trips)
        documents[trips] = data
        return data
    }

    /// The old zone of `account` holds `trips`, as an old-app device mirrored them.
    @discardableResult
    func seedOldZone(_ trips: [LegacyTrip], account: String = CloudWorld.alice) -> [UUID: String] {
        server.seedOldZone(account: account, trips: trips)
    }

    /// An old-app device's store holding `trips`, with evidence for every
    /// row the account's old zone holds (at the zone's current tag), unless
    /// `tags` says otherwise. Rows the zone lacks have no evidence.
    func mirroredStore(
        _ trips: [LegacyTrip], account: String = CloudWorld.alice,
        tags overrides: [UUID: String?] = [:], extraEvidence: [OldZoneEvidenceRecord] = []
    ) async throws -> LegacyStoreEnvelope {
        let records = server.oldRecords(account: account)
        var names: [UUID: String] = [:]
        var tags: [UUID: String?] = [:]
        for record in records.values {
            names[record.content.rowID] = record.name
            tags[record.content.rowID] = .some(record.tag)
        }
        for (id, tag) in overrides { tags[id] = tag }
        var envelope = try await LegacyStoreEnvelope.mirrored(
            trips, recordNames: names, tags: tags, extraEvidence: extraEvidence)
        envelope.document = try await document(trips)
        return envelope
    }

    func localOnlyStore(_ trips: [LegacyTrip]) async throws -> LegacyStoreEnvelope {
        var envelope = try await LegacyStoreEnvelope.localOnly(trips)
        envelope.document = try await document(trips)
        return envelope
    }

    /// Evidence that the legacy store deleted `trip` (and its stays) after
    /// seeing exactly the zone's current versions, delete not yet exported.
    func pendingDeleteEvidence(of trip: LegacyTrip, account: String = CloudWorld.alice) -> [OldZoneEvidenceRecord] {
        let records = server.oldRecords(account: account).values
        return LegacyRowContent.rows(of: trip).compactMap { row in
            guard let record = records.first(where: { $0.content.rowID == row.rowID }) else { return nil }
            return OldZoneEvidenceRecord(
                recordName: record.name, recordType: record.recordType,
                entity: String(record.recordType.dropFirst(3)), pk: 9_000 + record.seq, changeTag: record.tag,
                zoneName: LegacyCloudZone.zoneName, rowExists: false, needsUpload: false, needsCloudDelete: true)
        }
    }

    /// A device on the old app at `trips`, migrated, active and syncing.
    func migratedDevice(_ name: String, trips: [LegacyTrip], sync: Bool = true) async throws -> CloudDevice {
        let device = try device(name)
        try device.installLegacy(try await mirroredStore(trips))
        await device.launch()
        #expect(device.isActive, "\(name) did not activate: \(String(describing: device.coordinator?.state))")
        if sync { try await device.sync() }
        return device
    }
}

/// Whether every user row of `store` has a live record in `account`'s new
/// zone whose payload decodes to the row's columns.
@MainActor
func storeMatchesServer(_ store: any SyncStore, server: FakeCloudServer, account: String) throws -> Bool {
    let schema = store.syncSchema()
    let records = server.newRecords(account: account)
    var checked = 0
    for entity in SyncRecordNaming.applyOrder where entity != "photo_import_state" {
        guard let table = schema[entity] else { continue }
        for row in try store.rows(of: entity, after: nil, limit: 100_000) {
            let name = SyncRecordNaming.recordName(entity: entity, id: row.id)
            guard let record = records[name] else { return false }
            let decoded = try SyncPayloadCodec.decode(record.payload, schema: table)
            guard !decoded.isTombstone else { return false }
            var columns = decoded.columns(over: nil, schema: table)
            columns["id"] = .blob(CloudSyncEngine.uuidData(row.id))
            guard columns == row.columns else { return false }
            checked += 1
        }
    }
    return checked > 0
}

/// Row names of a trip and its stays, as the new zone names them.
func recordNames(of trips: [LegacyTrip]) -> Set<String> {
    Set(trips.flatMap { trip in
        [SyncRecordNaming.recordName(entity: "trip", id: trip.id)]
            + trip.stays.map { SyncRecordNaming.recordName(entity: "stay", id: $0.id) }
    })
}

func rowKeys(of trip: LegacyTrip) -> [SyncRowKey] {
    [SyncRowKey(entity: "trip", id: trip.id)] + trip.stays.map { SyncRowKey(entity: "stay", id: $0.id) }
}

// MARK: - Scenarios

@MainActor
@Suite("Migration across devices (WP9)", .serialized)
struct MigrationMultiDeviceTests {

    // MARK: M1

    @Test("M1: two devices migrate the same store: no duplicates, the second uploads nothing, both hand off")
    func m1SameStoreTwice() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x, world.y, world.z])
        let all = [world.x, world.y, world.z]

        let a = try await world.migratedDevice("A", trips: all)
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        #expect(Set(a.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(a.isHandedOff)

        let b = try await world.migratedDevice("B", trips: all)
        #expect(b.cloudState.ownership?.state == .sampledMatch)
        // B met every row in the zone first: nothing of its own to send.
        #expect(b.uploads().isEmpty)
        #expect(b.isHandedOff)
        #expect(b.cloudState.divergence == nil)

        // One record per row in the zone, and both runs' handoffs plus the marker.
        #expect(Set(world.server.newRecords(account: CloudWorld.alice).keys) == recordNames(of: all))
        let runs = [a, b].compactMap { $0.coordinator?.cloudFacts?.runID }.map(MigrationHandoff.recordName(runID:))
        #expect(world.server.handoffRecordNames(account: CloudWorld.alice)
            == Set(runs + [MigrationHandoff.markerRecordName]))

        // Row content: the scenario's trips on both, and the stores agree column for column.
        #expect(try a.trips() == all)
        #expect(try b.trips() == all)
        #expect(try a.dump() == b.dump())
    }

    // MARK: M2 (and D3's divergence, M13)

    /// A migrated first; B (still on the old app, offline) renamed X and
    /// recorded W, which never reached the old zone; then B migrates.
    private func divergedWorld() async throws -> (CloudWorld, CloudDevice, CloudDevice, LegacyTrip, LegacyTrip) {
        let world = CloudWorld()
        world.seedOldZone([world.x, world.y])
        let a = try await world.migratedDevice("A", trips: [world.x, world.y])
        #expect(a.isHandedOff)

        var renamedX = world.x
        renamedX.name = "Fixtureville loop (B's name)"
        let w = LegacyTrip.make("Mockford detour", places: ["Mockford"], day: 30)
        // B's X carries the zone's version plus an unexported local edit.
        var envelope = try await world.mirroredStore([renamedX, world.y, w])
        for index in envelope.evidence.indices where envelope.evidence[index].recordName
            == world.server.oldRecordName(account: CloudWorld.alice, rowID: world.x.id) {
            envelope.evidence[index].needsUpload = true
        }
        let b = try world.device("B")
        try b.installLegacy(envelope)
        await b.launch()
        #expect(b.isActive)
        try await b.sync()
        try await a.sync()
        return (world, a, b, renamedX, w)
    }

    @Test("M2: B's extra trip reaches A; B's edit of X yields to iCloud's version and is kept aside")
    func m2ExtraTripAndEdit() async throws {
        let (world, a, b, renamedX, w) = try await divergedWorld()
        defer { world.cleanUp() }

        // The extra trip, with its stays, is on A; B sent only it.
        #expect(Set(b.uploads().map(\.recordName)) == recordNames(of: [w]))
        #expect(try a.trips() == [world.x, world.y, w])
        #expect(try b.trips() == [world.x, world.y, w])
        #expect(try a.dump() == b.dump())

        // X: the zone's version (A's) wins on first contact (plan, risk 1);
        // B's name is not lost: the divergence keeps the replaced row and
        // the pre-update backup holds it too.
        let bookkeeping = try #require(try b.bookkeeping(account: CloudWorld.alice))
        let divergence = try #require(bookkeeping.divergences?.first)
        #expect(bookkeeping.divergences?.count == 1)
        #expect(divergence.recordName == SyncRecordNaming.recordName(entity: "trip", id: world.x.id))
        #expect(divergence.columns["custom_name"] == .text(renamedX.name))
        #expect(divergence.acknowledgedAt == nil)
        let run = try #require(b.coordinator?.cloudFacts?.runDirectory)
        let backup = try MigrationRunner.readDocument(run.appending(path: MigrationReceiptStore.preUpdateBackupFileName))
        #expect(String(decoding: backup, as: UTF8.self).contains(renamedX.name))

        // The divergence holds B's handoff back (D3: fails closed).
        #expect(b.handoff == .coverageGap(1))
        #expect(b.cloudState.divergence?.unresolved == 1)
        #expect(b.cloudState.blocksLegacyRetirement)
    }

    @Test("M13 (D3): only \"Use iCloud Versions\" resolves a divergence; the replaced copy stays kept")
    func m13DivergenceResolution() async throws {
        let (world, _, b, renamedX, _) = try await divergedWorld()
        defer { world.cleanUp() }
        #expect(b.handoff == .coverageGap(1))

        // More syncs and a relaunch resolve nothing: the gap is re-checked
        // once per launch and stays, durable across the relaunch.
        try await b.sync()
        await b.launch()
        try await b.sync()
        #expect(b.handoff == .coverageGap(1))
        #expect(b.cloudState.divergence?.unresolved == 1)
        #expect(b.controller?.handoffOutcomes.contains { if case .gap(let gap) = $0 { gap.diverged == 1 } else { false } } == true)
        #expect(!world.server.handoffWriters(account: CloudWorld.alice).contains("B"))

        // The user chooses the iCloud versions: the handoff follows, and B's
        // replaced name is still kept.
        await b.controller?.useICloudVersions()
        #expect(b.isHandedOff)
        #expect(b.cloudState.divergence?.unresolved == 0)
        #expect(b.cloudState.divergence?.resolvedAt != nil)
        #expect(!b.cloudState.blocksLegacyRetirement)
        let kept = try #require(try b.bookkeeping(account: CloudWorld.alice)?.divergences?.first)
        #expect(kept.columns["custom_name"] == .text(renamedX.name))
        #expect(kept.acknowledgedAt != nil)
        #expect(try b.trips().first { $0.id == world.x.id }?.name == world.x.name)
    }

    // MARK: M3

    @Test("M3: A deletes Y after migrating; B migrates later and Y does not come back")
    func m3DeleteIsNotResurrected() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        try a.deleteTrips([world.y.id])
        try await a.sync()
        let tombstones = world.server.uploads(by: "A").filter(\.isTombstone).map(\.recordName)
        #expect(Set(tombstones) == recordNames(of: [world.y]))

        let b = try await world.migratedDevice("B", trips: all)
        try await a.sync()
        #expect(try b.trips() == [world.x, world.z])
        #expect(try a.trips() == [world.x, world.z])
        #expect(try a.dump() == b.dump())
        // B never sent Y (or anything) back.
        #expect(b.uploads().isEmpty)
        // The deletes are kept as tombstones on B.
        #expect(try b.tombstoneGenerations(rowKeys(of: world.y)).count == rowKeys(of: world.y).count)
        #expect(b.isHandedOff)
    }

    // MARK: M4 / M5

    @Test("M4: a fresh device before any handoff fills itself from the old zone, then hands off")
    func m4FreshInstallHydrates() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        // A migrated with sync off: no handoff exists.
        let a = try await world.migratedDevice("A", trips: all, sync: false)

        let c = try world.device("C")
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(c.hydration.mirror.rounds >= 1)
        #expect(try c.trips() == all)

        try await c.sync()
        #expect(c.cloudState.ownership?.state == .ownerCurrent)
        #expect(Set(c.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(c.isHandedOff)

        try await a.sync()
        #expect(a.uploads().isEmpty)
        #expect(a.isHandedOff)
        #expect(try a.dump() == c.dump())
    }

    @Test("M5: a fresh device after a covered handoff starts empty and syncs everything from the new zone")
    func m5FreshInstallAfterHandoff() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        #expect(a.isHandedOff)

        let c = try world.device("C")
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.hydration.mirror.rounds == 0)
        #expect(try c.trips().isEmpty)

        try await c.sync()
        #expect(c.handoff == .notApplicable)
        #expect(c.uploads().isEmpty)
        #expect(try c.trips() == all)
        #expect(try a.dump() == c.dump())
    }

    // MARK: M6

    @Test("M6: A's upload fails: no handoff, so a fresh device hydrates; both converge once A recovers")
    func m6FailedUploadLeavesHydrationOpen() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all, sync: false)
        a.services.failAlways(.newZoneSave)
        try await a.sync()
        #expect(a.uploads().isEmpty)
        #expect(a.handoff == .pending)
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))

        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == all)
        try await c.sync()
        #expect(c.isHandedOff)

        a.services.restore(.newZoneSave)
        // A's retried saves go out before it fetches: every one meets C's
        // record (serverRecordChanged) and is merged onto it.
        try await a.controller?.sendOnce()
        #expect(Set(world.server.conflicts(by: "A")) == recordNames(of: all))
        #expect(a.uploads().isEmpty)
        try await a.sync()
        #expect(a.isHandedOff)
        #expect(try a.trips() == all)
        #expect(try a.dump() == c.dump())
        // Each row has exactly one record.
        #expect(Set(world.server.newRecords(account: CloudWorld.alice).keys) == recordNames(of: all))
    }

    // MARK: M7

    @Test("M7: old-zone records and handoff records in fetched changes never reach the store")
    func m7ForeignChangesIgnored() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        world.seedOldZone([world.x])
        let a = try await world.migratedDevice("A", trips: [world.x])
        let before = try a.dump()
        let engine = try #require(a.controller?.engine)

        // The fetch scope names only the new zone.
        let options = CloudSyncEngine.fetchOptions(from: CKSyncEngine.FetchChangesOptions())
        #expect(options.scope == .zoneIDs([CloudSyncEngine.zoneID]))

        // A server that delivers them anyway: an old-zone record with a valid
        // trip payload under a name this layer would parse, a handoff record,
        // and an old-zone deletion of a row A holds.
        let intruder = UUID()
        let oldZoneRecord = CKRecord(
            recordType: "trip", recordID: CKRecord.ID(
                recordName: SyncRecordNaming.recordName(entity: "trip", id: intruder), zoneID: LegacyCloudZone.zoneID))
        var columns = try #require(try a.adapter.rows(of: "trip", after: nil, limit: 1).first).columns
        columns["id"] = .blob(CloudSyncEngine.uuidData(intruder))
        columns["custom_name"] = .text("Intruder")
        oldZoneRecord.encryptedValues[SyncRecordNaming.payloadKey] = try SyncPayloadCodec.encode(columns)
        // A handoff-typed record in the new zone under a row name this layer
        // parses, with a valid payload: only its type keeps it out.
        let handoffRow = UUID()
        let handoff = CKRecord(recordType: MigrationHandoff.recordType, recordID: CKRecord.ID(
            recordName: SyncRecordNaming.recordName(entity: "trip", id: handoffRow), zoneID: CloudSyncEngine.zoneID))
        var handoffColumns = columns
        handoffColumns["id"] = .blob(CloudSyncEngine.uuidData(handoffRow))
        handoff.encryptedValues[SyncRecordNaming.payloadKey] = try SyncPayloadCodec.encode(handoffColumns)
        let xRecord = SyncRecordNaming.recordName(entity: "trip", id: world.x.id)
        let oldZoneDeletion = CKRecord.ID(recordName: xRecord, zoneID: LegacyCloudZone.zoneID)
        let handoffDeletion = CKRecord.ID(recordName: xRecord, zoneID: CloudSyncEngine.zoneID)
        let own = CloudSyncEngine.ownZoneChanges(
            modifications: [oldZoneRecord, handoff],
            deletions: [(oldZoneDeletion, "trip"), (handoffDeletion, MigrationHandoff.recordType)])
        #expect(own.records.isEmpty && own.deletions.isEmpty)
        await engine.deliverForeign(
            [oldZoneRecord, handoff],
            deletions: [(oldZoneDeletion, "trip"), (handoffDeletion, MigrationHandoff.recordType)])
        try await a.sync()

        #expect(try a.dump() == before)
        #expect(try a.trips() == [world.x])
        #expect(a.uploads().allSatisfy { $0.recordName != SyncRecordNaming.recordName(entity: "trip", id: intruder) })
    }

    // MARK: M8

    @Test("M8: another account after syncing asks first; nothing reaches it until the user confirms")
    func m8AccountSwitchAfterSync() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        #expect(a.controller?.lastSyncedUser == CloudWorld.alice)

        a.account.current = CloudWorld.bob
        try await a.sync()   // the engine sees the other account and stops
        await a.controller?.accountChanged()
        await a.startSync()
        #expect(a.controller?.phase == .accountChanged)
        try await a.sync()
        #expect(a.allUploads(to: CloudWorld.bob).isEmpty)
        #expect(world.server.newRecords(account: CloudWorld.bob).isEmpty)

        await a.controller?.adoptCurrentAccount()
        try await a.sync()
        #expect(Set(a.uploads(to: CloudWorld.bob).map(\.recordName)) == recordNames(of: all))
        // Ownership was proven for alice: no handoff in bob's zone.
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.bob))
        #expect(try a.trips() == all)
    }

    @Test("M8: a migrated store first synced under an account its old zone does not know seeds the sentinel and asks")
    func m8SentinelBeforeFirstSync() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try world.device("A", account: CloudWorld.bob)
        try a.installLegacy(try await world.mirroredStore(all))
        await a.launch()
        #expect(a.isActive)

        await a.startSync()
        #expect(a.cloudState.ownership?.state == .sampledNoMatch)
        #expect(a.controller?.lastSyncedUser == AccountOwnership.sentinel)
        #expect(a.controller?.phase == .accountChanged)
        try await a.sync()
        #expect(a.allUploads().isEmpty)

        await a.controller?.adoptCurrentAccount()
        try await a.sync()
        #expect(Set(a.uploads(to: CloudWorld.bob).map(\.recordName)) == recordNames(of: all))
        #expect(a.uploads(to: CloudWorld.alice).isEmpty)
        #expect(!a.isHandedOff)
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.bob))
    }

    // MARK: M9

    @Test("M9: Delete All Data on A after the handoff empties B, and nothing comes back")
    func m9DeleteAllData() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        let b = try await world.migratedDevice("B", trips: all)
        #expect(a.isHandedOff && b.isHandedOff)

        #expect(DataWipe.execute(container: a.coordinator!.runner.container, defaults: a.defaults,
                                 sideEffects: .isolated))
        try await a.sync()
        try await b.sync()
        try await a.sync()

        #expect(try a.trips().isEmpty)
        #expect(try b.trips().isEmpty)
        #expect(try b.dump().values.allSatisfy(\.isEmpty))
        #expect(try a.dump() == b.dump())
        // Every row's record in the zone is a tombstone; B sent nothing back.
        let schema = StoreSyncAdapter(container: a.coordinator!.runner.container).syncSchema()
        for (name, record) in world.server.newRecords(account: CloudWorld.alice) {
            let key = try #require(SyncRecordNaming.parse(recordName: name))
            guard key.entity != "photo_import_state", let table = schema[key.entity] else { continue }
            #expect(try SyncPayloadCodec.decode(record.payload, schema: table).isTombstone, "\(name)")
        }
        #expect(b.uploads().isEmpty)
        // The handoff stays (plan 1.11 item 7).
        #expect(world.server.handoffMarkerPresent(account: CloudWorld.alice))
    }

    // MARK: M10

    @Test("M10: the old zone holds Q that A never downloaded: A withholds its handoff, a fresh device brings Q")
    func m10CoverageGapFilledByHydration() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let q = LegacyTrip.make("Demoport harbour", places: [], day: 40)
        world.seedOldZone([world.x, world.y, q])
        let a = try await world.migratedDevice("A", trips: [world.x, world.y])
        #expect(a.handoff == .coverageGap(1))
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(try a.trips() == [world.x, world.y])

        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == [world.x, world.y, q])
        try await c.sync()
        #expect(Set(c.uploads().map(\.recordName)) == recordNames(of: [q]))
        #expect(c.isHandedOff)

        try await a.sync()
        #expect(try a.trips() == [world.x, world.y, q])
        #expect(try a.dump() == c.dump())
        // A's own source still lacks Q: its gap stands (no false claim).
        #expect(a.handoff == .coverageGap(1))
    }

    // MARK: M11

    @Test("M11: unknown and unmatched ownership upload nothing until confirmed; a never-mirrored store uploads")
    func m11OwnershipStates() async throws {
        // Each store meets its own container (the same rows uploaded by one
        // would be met, not uploaded, by the next).
        var worlds: [CloudWorld] = []
        defer { for world in worlds { world.cleanUp() } }
        func freshWorld() -> CloudWorld {
            let world = CloudWorld()
            world.seedOldZone([world.z])
            worlds.append(world)
            return world
        }

        // Unknown: mirroring tables without record metadata, and unreadable evidence.
        for summary in [OldZoneEvidenceSummary.noRecordMetadata(entityRowCount: 3), .unreadable(reason: "test")] {
            let world = freshWorld()
            let all = [world.x, world.y]
            let device = try world.device("U")
            var envelope = try await world.localOnlyStore(all)
            envelope.summary = summary
            try device.installLegacy(envelope)
            await device.launch()
            await device.startSync()
            #expect(device.cloudState.ownership?.state == .unknown, "\(summary)")
            #expect(device.controller?.lastSyncedUser == AccountOwnership.sentinel)
            #expect(device.controller?.phase == .accountChanged)
            try await device.sync()
            #expect(device.allUploads().isEmpty)
            await device.controller?.adoptCurrentAccount()
            try await device.sync()
            #expect(Set(device.uploads().map(\.recordName)) == recordNames(of: all), "\(summary)")
            #expect(try device.trips() == all)
            #expect(try device.serverMirrorsStore())
            #expect(device.handoff != nil && !device.isHandedOff)
        }

        // Unmatched: evidence names alice's zone does not hold.
        let world = freshWorld()
        let all = [world.x, world.y]
        let stranger = try world.device("N")
        let foreignNames = Dictionary(uniqueKeysWithValues: all.flatMap(LegacyRowContent.rows(of:)).map { ($0.rowID, "gone-\($0.rowID)") })
        let foreignTags = Dictionary(uniqueKeysWithValues: foreignNames.keys.map { ($0, Optional("old")) })
        var unmatched = try await LegacyStoreEnvelope.mirrored(all, recordNames: foreignNames, tags: foreignTags)
        unmatched.document = try await world.localOnlyStore(all).document
        try stranger.installLegacy(unmatched)
        await stranger.launch()
        await stranger.startSync()
        #expect(stranger.cloudState.ownership?.state == .sampledNoMatch)
        #expect(stranger.controller?.phase == .accountChanged)
        try await stranger.sync()
        #expect(stranger.allUploads().isEmpty)
        await stranger.controller?.adoptCurrentAccount()
        try await stranger.sync()
        #expect(Set(stranger.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(try stranger.trips() == all)
        #expect(try stranger.serverMirrorsStore())
        #expect(!stranger.isHandedOff)

        // Never mirrored: uploads at once, as any local store does today.
        let localWorld = freshWorld()
        let local = try localWorld.device("L")
        try local.installLegacy(try await localWorld.localOnlyStore([localWorld.x]))
        await local.launch()
        try await local.sync()
        #expect(local.cloudState.ownership?.state == .provenLocalOnly)
        #expect(Set(local.uploads().map(\.recordName)) == recordNames(of: [localWorld.x]))
        #expect(try local.trips() == [localWorld.x])
        #expect(try local.serverMirrorsStore())
        // The old zone holds z, which this store never had: no handoff claim.
        #expect(local.handoff == .coverageGap(rowKeys(of: localWorld.z).count))
    }

    // MARK: M12 (D2)

    @Test("M12 (D2): a deletion the old app never sent counts as covered, and its tombstone keeps a hydrating device from bringing it back")
    func m12LegacyDeleteIsCoveredAndTombstoned() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        // A deleted Y on the old app; the delete never reached the old zone.
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore(
            [world.x, world.z], extraEvidence: world.pendingDeleteEvidence(of: world.y)))
        await a.launch()
        a.services.failAlways(.handoffSave)
        try await a.sync()
        try await a.sync()
        // Coverage held (D2), the deletes were tombstoned and uploaded (from
        // the start, with the first send), only the handoff write failed.
        #expect(a.controller?.handoffOutcomes.contains { if case .gap = $0 { true } else { false } } == false)
        let tombstones = Set(world.server.uploads(by: "A").filter(\.isTombstone).map(\.recordName))
        #expect(tombstones == recordNames(of: [world.y]))
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))

        // C hydrates meanwhile: the old zone still holds Y.
        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try c.trips() == all)
        try await c.sync()
        // The first fetch brought A's tombstones: Y is gone on C and was never sent.
        #expect(try c.trips() == [world.x, world.z])
        #expect(c.uploads().allSatisfy { !recordNames(of: [world.y]).contains($0.recordName) })

        a.services.restore(.handoffSave)
        await a.controller?.evaluateHandoffIfDue()
        #expect(a.isHandedOff)
        #expect(try a.dump() == c.dump())
    }

    // MARK: M14 (D4)

    @Test("M14 (D4): a device that activated empty without an account looks in iCloud once at its first sync")
    func m14EmptyStoreRehydratesOnce() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let c = try world.device("C", account: nil)
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.coordinator?.cloudFacts?.emptyReason == .noAccount)
        #expect(try c.trips().isEmpty)

        c.account.current = CloudWorld.alice
        await c.startSync()
        #expect(c.controller?.startDecisions.first == .rehydrate)
        #expect(c.controller?.rehydrations == [.hydrated])
        #expect(c.coordinator?.cloudFacts?.origin == .hydration)
        #expect(c.cloudState.emptyStoreRecheck?.outcome == .hydrated)
        #expect(try c.trips() == all)
        // Nothing went out before the look settled; then the rows go up once.
        try await c.sync()
        #expect(c.cloudState.ownership?.state == .ownerCurrent)
        #expect(Set(c.uploads().map(\.recordName)) == recordNames(of: all))
        #expect(try c.serverMirrorsStore())
        #expect(c.isHandedOff)

        // Once only, and never by replacing rows: after a relaunch, a start
        // does not look again and the rows stay.
        let rounds = c.hydration.mirror.rounds
        await c.launch()
        await c.startSync()
        #expect(c.controller?.startDecisions.contains(.rehydrate) == false)
        #expect(c.controller?.rehydrations.isEmpty == true)
        #expect(c.hydration.mirror.rounds == rounds)
        #expect(try c.trips() == all)
    }

    @Test("M15 (D4): pings recorded before sign-in count as the store's own rows: no look, and the old zone stays untouched for a later device")
    func m15PingsBeforeSignInKeepTheEmptyStore() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let oldZone = world.server.oldRecords(account: CloudWorld.alice)
        let c = try world.device("C", account: nil)
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.emptyReason == .noAccount)

        // Location keeps recording before the user signs in to iCloud.
        let context = ModelContext(c.coordinator!.runner.container)
        let ping = LocationPing(timestamp: Date(timeIntervalSinceReferenceDate: 786_200_000),
                                latitude: 45.0, longitude: 13.0, horizontalAccuracy: 10, h3IndexRes6: "8a2a1072b59ffff")
        context.insert(ping)
        try context.save()
        let before = try c.dump()

        c.account.current = CloudWorld.alice
        await c.startSync()
        #expect(c.controller?.startDecisions.contains(.rehydrate) == false)
        #expect(c.controller?.rehydrations.isEmpty == true)
        #expect(c.cloudState.emptyStoreRecheck?.outcome == .userRowsPresent)
        #expect(c.hydration.mirror.rounds == 0)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        try await c.sync()
        // The store keeps exactly its own rows: the ping, no trip.
        #expect(try c.trips().isEmpty)
        #expect(try c.dump() == before)
        #expect(try c.dump()["location_ping"]?.keys.contains(ping.id) == true)
        #expect(Set(c.uploads().map(\.recordName)) == [SyncRecordNaming.recordName(entity: "location_ping", id: ping.id)])
        // The old zone is untouched and no handoff claims it was covered...
        #expect(world.server.oldRecords(account: CloudWorld.alice) == oldZone)
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(!c.isHandedOff)
        // ...so a later fresh device still fills itself from it.
        let d = try world.device("D")
        await d.launch()
        #expect(d.coordinator?.cloudFacts?.origin == .hydration)
        #expect(try d.trips() == all)
    }

    // MARK: M16-M19 (Delete All Data while sync keeps values)

    /// B's divergence (from `divergedWorld`) plus a held version: A records
    /// V, and B's download of its payload fails, so B holds it to fetch again.
    private func wipeWorld() async throws -> (CloudWorld, CloudDevice, CloudDevice, LegacyTrip, LegacyTrip, UUID) {
        let (world, a, b, renamedX, w) = try await divergedWorld()
        let v = try a.addTrip("Samplecove day", day: 50)
        let vName = SyncRecordNaming.recordName(entity: "trip", id: v)
        world.server.setAssetUnreadable(vName, for: "B")
        try await a.sync()
        try await b.sync()
        let before = try #require(try b.bookkeeping(account: CloudWorld.alice))
        #expect(before.unresolvedDivergences == 1)
        #expect(before.deferred.map(\.recordName) == [vName])
        #expect(before.deferred.first?.needsRefetch == true)
        #expect(try b.bookkeepingJSON(account: CloudWorld.alice).contains(renamedX.name))
        #expect(try b.dump()["trip"]?.keys.contains(v) == false)
        #expect(b.cloudState.divergence?.unresolved == 1)
        return (world, a, b, renamedX, w, v)
    }

    /// The store holds exactly the trips `ids` (no stays) and nothing else.
    private func holdsOnly(_ device: CloudDevice, trips ids: Set<UUID>) throws -> Bool {
        let dump = try device.dump()
        return Set((dump["trip"] ?? [:]).keys) == ids
            && dump.filter { $0.key != "trip" }.values.allSatisfy(\.isEmpty)
    }

    /// Every record of `trips` in the zone is a tombstone.
    private func zoneDeleted(_ trips: [LegacyTrip], world: CloudWorld) -> Bool {
        let records = world.server.newRecords(account: CloudWorld.alice)
        return recordNames(of: trips).allSatisfy { name in
            guard let record = records[name] else { return false }
            return SyncPayloadCodec.isTombstone(record.payload)
        }
    }

    @Test("M16: Delete All Data on B with an unresolved divergence and a held version: the values go, and nothing comes back on A, B or a fresh C")
    func m16DeleteAllDataForgetsKeptValues() async throws {
        let (world, a, b, renamedX, w, v) = try await wipeWorld()
        defer { world.cleanUp() }
        let vName = SyncRecordNaming.recordName(entity: "trip", id: v)

        // The wipe commits; its post-commit effect and the store's
        // local-change handler run.
        let uploadsBefore = b.uploads().count
        #expect(b.deleteAllData())
        await b.controller?.localChangesCommitted()
        await b.controller?.forgetWipedData()
        let wipe = try #require(try b.adapter.committedWipeID())
        let after = try #require(try b.bookkeeping(account: CloudWorld.alice))
        #expect(after.handledWipeID == wipe)
        #expect(after.divergences == nil && after.firstContactDivergences == nil)
        // The held version of a wiped table is kept only to apply a deletion.
        #expect(after.deferred.count == 1)
        #expect(after.deferred.first?.recordName == vName)
        #expect(after.deferred.first?.payload == nil)
        #expect(after.deferred.first?.onlyIfTombstone == true)
        #expect(try !b.bookkeepingJSON(account: CloudWorld.alice).contains(renamedX.name))
        // Reported resolved: the divergence no longer holds the handoff back.
        #expect(b.cloudState.divergence?.unresolved == 0)
        #expect(!b.cloudState.blocksLegacyRetirement)

        // V's payload downloads again; everyone syncs.
        world.server.setAssetUnreadable(vName, for: "B", false)
        try await b.sync()
        try await a.sync()
        try await b.sync()
        // B: empty. The refetched V is a live version of a wiped table, so
        // it is dropped, not applied.
        #expect(try holdsOnly(b, trips: []))
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.deferred.isEmpty == true)
        #expect(try !b.bookkeepingJSON(account: CloudWorld.alice).contains(renamedX.name))
        // Since the wipe B sent deletes only, one for every record it held.
        #expect(b.uploads().dropFirst(uploadsBefore).allSatisfy { $0.isTombstone })
        #expect(zoneDeleted([world.x, world.y, w], world: world))
        // A takes B's deletes. V, which B never applied, stays in the zone
        // and on A (by design: a wipe deletes what the device holds).
        #expect(try holdsOnly(a, trips: [v]))
        #expect(b.cloudState.divergence?.unresolved == 0)
        // The gap is re-checked once per launch, or when WP7's retirement
        // callback runs: it records the engine's own counts and looks again.
        #expect(b.handoff == .coverageGap(1))
        await b.controller?.wipeOverrodeDivergence()
        #expect(b.cloudState.divergence?.unresolved == 0)
        #expect(b.isHandedOff)
        await b.launch()
        try await b.sync()
        #expect(b.isHandedOff)
        #expect(try holdsOnly(b, trips: []))

        // A fresh device fills itself from the new zone only (the handoff
        // stays): no wiped trip, and none of B's replaced values.
        let c = try world.device("C")
        await c.launch()
        #expect(c.isActive)
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.hydration.mirror.rounds == 0)
        try await c.sync()
        #expect(try holdsOnly(c, trips: [v]))
        #expect(try a.dump() == c.dump())
    }

    @Test("M17: fetched batches computed before Delete All Data commits are refused and computed again: a held version is dropped, a fresh one applies")
    func m17StaleBatchesAfterWipe() async throws {
        let (world, a, b, renamedX, w, v) = try await wipeWorld()
        defer { world.cleanUp() }
        let vName = SyncRecordNaming.recordName(entity: "trip", id: v)
        world.server.setAssetUnreadable(vName, for: "B", false)
        let engine = try #require(b.controller?.engine)

        // The held V is retried at B's next fetch; the wipe commits between
        // that batch's computation and its commit.
        await engine.setBeforeRemoteCommit(holding: vName) { @MainActor [b] in _ = b.deleteAllData() }
        try await b.controller?.fetchOnce()
        let first = try #require(try b.adapter.committedWipeID())
        // The store refused the stale batch (and its state, which still had
        // the divergence); the next attempt handled the wipe first and
        // dropped V, a live version of a wiped table held before it.
        #expect(await engine.refusals == ["applyRemote.staleBatch"])
        let after = try #require(try b.bookkeeping(account: CloudWorld.alice))
        #expect(after.handledWipeID == first)
        #expect(after.divergences == nil)
        #expect(after.deferred.isEmpty)
        #expect(try !b.bookkeepingJSON(account: CloudWorld.alice).contains(renamedX.name))
        #expect(b.cloudState.divergence?.unresolved == 0)
        #expect(try holdsOnly(b, trips: []))

        // A records U; the wipe's deletes go out. Then B wipes again while
        // U's freshly fetched batch is between computation and commit.
        await b.controller?.forgetWipedData()
        let u = try a.addTrip("Mocksville night", day: 60)
        let uName = SyncRecordNaming.recordName(entity: "trip", id: u)
        try await a.sync()
        try await b.controller?.sendOnce()
        await engine.setBeforeRemoteCommit(holding: uName) { @MainActor [b] in _ = b.deleteAllData() }
        try await b.controller?.fetchOnce()
        let second = try #require(try b.adapter.committedWipeID())
        #expect(second != first)
        #expect(await engine.refusals == ["applyRemote.staleBatch", "applyRemote.staleBatch"])
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.handledWipeID == second)
        // U was fetched, not held: computed again after the wipe, it applies.
        #expect(try holdsOnly(b, trips: [u]))

        try await b.sync()
        try await a.sync()
        try await b.sync()
        #expect(try holdsOnly(b, trips: [u]))
        #expect(try holdsOnly(a, trips: [u, v]))
        #expect(zoneDeleted([world.x, world.y, w], world: world))
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.divergences == nil)
        let c = try world.device("C")
        await c.launch()
        try await c.sync()
        #expect(try holdsOnly(c, trips: [u, v]))
    }

    @Test("M18: metadata and state saved from before Delete All Data are refused, the wipe handled, and saved again")
    func m18StaleSavesAfterWipe() async throws {
        let (world, _, b, renamedX, _, _) = try await wipeWorld()
        defer { world.cleanUp() }
        let scope = SyncScope(userRecordName: CloudWorld.alice, zoneName: SyncRecordNaming.zoneName)
        let engine = try #require(b.controller?.engine)
        let yName = SyncRecordNaming.recordName(entity: "trip", id: world.y.id)

        // B's rename of Y is queued, and Y's metadata keeps a newer build's
        // column. The wipe commits before its post-commit effect runs.
        try b.renameTrip(world.y.id, to: "Sampleton weekend (B)")
        await b.controller?.localChangesCommitted()
        var yMeta = try #require(try b.adapter.recordMetadata(scope, recordNames: [yName])[yName])
        let tagBefore = yMeta.systemFields
        yMeta.unknownPayload = try SyncPayloadCodec.encodeExtras(["future_note": .text("Sampleton secret")])
        try b.adapter.saveRecordMetadata(scope, upserting: [yMeta], deleting: [])
        #expect(b.deleteAllData())
        let first = try #require(try b.adapter.committedWipeID())
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.handledWipeID == nil)

        // The send's metadata is built against the wipe state the engine saw
        // before (none): refused, the wipe handled, saved again with what
        // the wipe made sync forget left out.
        try await b.controller?.sendOnce()
        #expect(await engine.refusals == ["metadata.wipeUnhandled"])
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.handledWipeID == first)
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.divergences == nil)
        #expect(try !b.bookkeepingJSON(account: CloudWorld.alice).contains(renamedX.name))
        let serverY = try #require(world.server.newRecords(account: CloudWorld.alice)[yName])
        #expect(SyncPayloadCodec.isTombstone(serverY.payload))
        let savedY = try #require(try b.adapter.recordMetadata(scope, recordNames: [yName])[yName])
        #expect(savedY.systemFields == ReplicaSyncEngine.systemFields(tag: serverY.tag))
        #expect(savedY.systemFields != tagBefore)
        #expect(savedY.unknownPayload == nil)

        // A second wipe, and the account signs out before its effect runs:
        // the engine's state save is refused once, the wipe handled, and
        // the state saved again. The saved state is blanked first (engine
        // state and cursor), which only the engine's own save restores: the
        // store-wide pass keeps both as they are.
        let engineSaved = try #require(try b.adapter.loadSyncState(scope))
        #expect(engineSaved.engineState != nil && engineSaved.outboxCursor > 0)
        try b.adapter.saveSyncState(scope, SyncPersistedState(
            engineState: nil, outboxCursor: 0, bookkeeping: engineSaved.bookkeeping, handledWipeID: first))
        #expect(b.deleteAllData())
        let second = try #require(try b.adapter.committedWipeID())
        #expect(second != first)
        b.account.current = nil
        try await b.controller?.fetchOnce()
        #expect(await engine.refusals == ["metadata.wipeUnhandled", "persist.wipeUnhandled"])
        let saved = try #require(try b.adapter.loadSyncState(scope))
        #expect(saved.bookkeeping.flatMap { try? JSONDecoder().decode(CloudSyncBookkeeping.self, from: $0) }?
            .handledWipeID == second)
        // The engine's state as it holds it now (blanked above).
        #expect(saved.engineState != nil)
        #expect(saved.outboxCursor == engineSaved.outboxCursor)
        #expect(try holdsOnly(b, trips: []))
    }

    @Test("M19: a wipe handled while a held version is being fetched again: the version is dropped and the rewritten one kept")
    func m19WipeDuringRefetch() async throws {
        let (world, _, b, _, _, v) = try await wipeWorld()
        defer { world.cleanUp() }
        let vName = SyncRecordNaming.recordName(entity: "trip", id: v)
        world.server.setAssetUnreadable(vName, for: "B", false)
        let engine = try #require(b.controller?.engine)

        // While B fetches V again, the wipe commits and is handled; then
        // the network goes, so the next retry cannot settle anything.
        await engine.setDuringRefetch { @MainActor [b] in
            _ = b.deleteAllData()
            await b.controller?.forgetWipedData()
            b.services.failAlways(.newZoneFetch)
        }
        try await b.controller?.fetchOnce()
        let wipe = try #require(try b.adapter.committedWipeID())
        // The fetched V (live) was dropped; the held entry the wipe rewrote
        // was not settled with it.
        #expect(try holdsOnly(b, trips: []))
        let held = try #require(try b.bookkeeping(account: CloudWorld.alice))
        #expect(held.handledWipeID == wipe)
        #expect(held.deferred.map(\.recordName) == [vName])
        #expect(held.deferred.first?.onlyIfTombstone == true)

        // Back online: the placeholder refetches a live V and goes.
        b.services.restore(.newZoneFetch)
        try await b.controller?.fetchOnce()
        #expect(try holdsOnly(b, trips: []))
        #expect(try b.bookkeeping(account: CloudWorld.alice)?.deferred.isEmpty == true)
    }

    // MARK: M20-M22 (final review, round 1)

    @Test("M20: B uploads Y first, then A migrates with Y deleted and unsent: Y ends deleted on every device")
    func m20LegacyDeleteBeatsAnEarlierUpload() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        // B migrates with Y and uploads it to the new zone first.
        let b = try await world.migratedDevice("B", trips: all)
        #expect(b.isHandedOff)
        let records = world.server.newRecords(account: CloudWorld.alice)
        #expect(recordNames(of: [world.y]).allSatisfy { records[$0].map { !SyncPayloadCodec.isTombstone($0.payload) } == true })

        // A deleted Y on the old app; the delete never reached the old zone.
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore(
            [world.x, world.z], extraEvidence: world.pendingDeleteEvidence(of: world.y)))
        await a.launch()
        try await a.sync()
        // The deletes stood as tombstones before A's first fetch met B's Y,
        // decided from the store as the migration left it.
        let established = (a.controller?.legacyDeleteOutcomes ?? []).compactMap { outcome in
            if case .established(let done) = outcome { done } else { nil }
        }
        #expect(established.map(\.tombstoned) == [rowKeys(of: world.y).count])
        #expect(established.first?.keptTwins == 0 && established.first?.deferred == 0)
        #expect(a.cloudState.legacyDeletes?.tombstoned == rowKeys(of: world.y).count)
        #expect(try a.trips() == [world.x, world.z])
        #expect(zoneDeleted([world.y], world: world))
        #expect(a.isHandedOff)

        try await b.sync()
        #expect(try b.trips() == [world.x, world.z])
        #expect(try a.dump() == b.dump())
        // A fresh device after both handoffs fills itself from the new zone: no Y.
        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        try await c.sync()
        #expect(try c.trips() == [world.x, world.z])
        #expect(try a.dump() == c.dump())
        // Done once: a later start does not look again.
        await a.launch()
        try await a.sync()
        #expect(a.controller?.legacyDeleteOutcomes == [.notNeeded])
    }

    @Test("M21: Delete All Data before A's handoff: the marker waits for the kept home's upload, and a fresh device brings back nothing wiped")
    func m21WipeBeforeHandoffWritesTheMarker() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        // The old zone holds Q, which A never had: A's handoff is withheld.
        let q = LegacyTrip.make("Demoport harbour", places: [], day: 40)
        world.seedOldZone([world.x, world.y, q])
        let a = try await world.migratedDevice("A", trips: [world.x, world.y])
        #expect(a.handoff == .coverageGap(1))
        // The first start kept the run's proof for the tables a wipe keeps (none here).
        #expect(a.cloudState.keptTableProof == .init(evidence: []))
        // Offline, A records a home (a table the wipe keeps), then deletes all data.
        a.services.failAlways(.newZoneSave)
        let home = try a.addHome("Lakeside Flat")
        let homeName = SyncRecordNaming.recordName(entity: "home", id: home)
        #expect(a.deleteAllData())
        await a.controller?.localChangesCommitted()
        await a.controller?.forgetWipedData()
        // The next launch looks again: the run's proof no longer decides,
        // but the home is not in the new zone yet, so no marker.
        await a.launch()
        try await a.sync()
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.handoff == .coverageGap(1))

        a.services.restore(.newZoneSave)
        try await a.sync()
        #expect(a.isHandedOff)
        #expect(world.server.handoffMarkerPresent(account: CloudWorld.alice))
        let records = world.server.newRecords(account: CloudWorld.alice)
        #expect(records[homeName].map { !SyncPayloadCodec.isTombstone($0.payload) } == true)
        #expect(zoneDeleted([world.x, world.y], world: world))

        // A fresh device fills itself from the new zone only: the home, and
        // neither the wiped trips nor Q from the old zone.
        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.hydration.mirror.rounds == 0)
        try await c.sync()
        #expect(try c.trips().isEmpty)
        #expect(try c.dump()["home"].map { Array($0.keys) } == [home])
        #expect(try a.dump() == c.dump())
    }

    @Test("M22: a zone reset after the handoff takes the marker with it: it is saved again, also when the loss was missed, and a fresh device does not hydrate")
    func m22ZoneResetSavesTheMarkerAgain() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        #expect(a.isHandedOff)
        #expect(a.cloudState.handoffAccount == CloudWorld.alice)
        // The zone was rebuilt: the handoff records went with it.
        world.server.removeHandoffRecords(account: CloudWorld.alice)
        a.services.failAlways(.handoffSave)
        await a.controller?.receive(.zoneReset)
        #expect(a.cloudState.markerRepair == .init(account: CloudWorld.alice, generation: 1))
        try await a.sync()
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.cloudState.markerRepair != nil)

        // A relaunch with the repair still due saves nothing before its
        // first fetch: until then its readiness may rest on a reset zone.
        a.services.restore(.handoffSave)
        await a.launch()
        await a.startSync()
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        try await a.controller?.fetchOnce()
        #expect(world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.cloudState.markerRepair == nil)
        #expect(a.isHandedOff)

        // Lost again with no reset reported (a crash before the report): the
        // next launch's look finds it missing and saves it.
        world.server.removeHandoffRecords(account: CloudWorld.alice)
        await a.launch()
        try await a.sync()
        #expect(world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.cloudState.markerRepair == nil)

        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.hydration.mirror.rounds == 0)
        try await c.sync()
        #expect(try c.trips() == all)
    }

    // MARK: M23-M25 (final review, item K)

    /// A home the old app deleted on A and never sent, B's migrated copy of
    /// it in the new zone, and A's Delete All Data before its first sync
    /// start. The old zone also holds Q, which no device had: B's handoff is
    /// withheld, so the marker is A's to write.
    private struct KeptDelete {
        let a: CloudDevice
        let b: CloudDevice
        let home: UUID
        let homeName: String
        let evidence: OldZoneEvidenceRecord
    }

    private func keptDeleteThenWipe(_ world: CloudWorld) async throws -> KeptDelete {
        let q = LegacyTrip.make("Demoport harbour", places: [], day: 40)
        world.seedOldZone([world.x, world.y, q])
        let home = UUID()
        let oldName = world.server.writeOldRecord(
            account: CloudWorld.alice, content: .trip(id: home, name: "", start: .distantPast, end: .distantPast),
            recordType: "CD_Home")
        let b = try await world.migratedDevice("B", trips: [world.x, world.y])
        #expect(!b.isHandedOff)
        // B holds the home as migrated (generation 0) and uploads it first.
        _ = try b.addHome("Lakeside Flat", id: home)
        try await b.sync()
        let homeName = SyncRecordNaming.recordName(entity: "home", id: home)
        #expect(world.server.newRecords(account: CloudWorld.alice)[homeName]
            .map { !SyncPayloadCodec.isTombstone($0.payload) } == true)

        // A deleted the home on the old app; the delete never reached the old zone.
        let old = try #require(world.server.oldRecords(account: CloudWorld.alice)[oldName])
        let evidence = OldZoneEvidenceRecord(
            recordName: oldName, recordType: "CD_Home", entity: "Home", pk: 9_500, changeTag: old.tag,
            zoneName: LegacyCloudZone.zoneName, rowExists: false, needsUpload: false, needsCloudDelete: true)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore([world.x, world.y], extraEvidence: [evidence]))
        await a.launch()
        #expect(a.isActive)
        #expect(a.controller?.engine == nil)
        #expect(a.deleteAllData())
        return KeptDelete(a: a, b: b, home: home, homeName: homeName, evidence: evidence)
    }

    private func runsDirectoryPath(_ device: CloudDevice) -> String {
        device.files.migration.appending(path: "runs", directoryHint: .isDirectory).path(percentEncoded: false)
    }

    /// A's start established the home's delete, the fetched copy met it, and
    /// every device ends without the home; A wrote the marker.
    private func expectHomeDeletedEverywhere(_ world: CloudWorld, _ setup: KeptDelete) async throws {
        let a = setup.a
        let established = (a.controller?.legacyDeleteOutcomes ?? []).compactMap { outcome in
            if case .established(let done) = outcome { done } else { nil }
        }
        #expect(established.map(\.tombstoned) == [1])
        #expect(a.cloudState.legacyDeletes?.tombstoned == 1)
        #expect(try a.dump()["home"]?[setup.home] == nil)
        #expect(world.server.newRecords(account: CloudWorld.alice)[setup.homeName]
            .map { SyncPayloadCodec.isTombstone($0.payload) } == true)
        // The kept proof covers the old zone's home record (Q, a wiped
        // table's, is ignored): the marker is written.
        #expect(a.isHandedOff)
        #expect(world.server.handoffWriters(account: CloudWorld.alice).contains("A"))

        try await setup.b.sync()
        #expect(try setup.b.dump()["home"]?[setup.home] == nil)
        let c = try world.device("C")
        await c.launch()
        #expect(c.coordinator?.cloudFacts?.origin == .freshEmpty)
        #expect(c.hydration.mirror.rounds == 0)
        try await c.sync()
        #expect(try c.dump()["home"]?[setup.home] == nil)
    }

    @Test("M23: Delete All Data before the first sync start keeps the kept tables' unsent deletes: B's copy of the home ends deleted everywhere, and A writes the marker")
    func m23WipeBeforeFirstStartKeepsKeptDeletes() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        // The next launch retires the run's files, keeping in state.json the
        // proof for the tables a wipe keeps first (nothing of the wiped ones).
        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(!FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        #expect(state.cloud?.keptTableProof == .init(evidence: [setup.evidence]))
        #expect(state.cloud?.ownershipSample?.isEmpty == false)
        #expect(state.cloud?.pendingLegacyDeletes == LegacyDeleteIntent.retained([setup.evidence]))

        // Ownership is decided from the kept sample, and the start
        // establishes the home's delete from the kept copy.
        try await a.sync()
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        try await expectHomeDeletedEverywhere(world, setup)
        #expect(a.cloudState.keptTableProof == .init(evidence: [setup.evidence]))
    }

    @Test("M26: the wipe retires the run's files in the same process, after this state was loaded: the first start still reads what the retirement kept")
    func m26InProcessRetirementBeforeFirstStart() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        // As Delete All Data does in the app; the coordinator's loaded state
        // predates it.
        let container = try #require(a.coordinator?.runner.container)
        guard case .retired = a.files.wipeRetirement.retirePending(container: container, stateStore: a.files.stateStore) else {
            Issue.record("not retired")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        #expect(a.cloudState.keptTableProof == nil)

        try await a.sync()
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        try await expectHomeDeletedEverywhere(world, setup)
        #expect(try a.files.state()?.cloud?.keptTableProof == .init(evidence: [setup.evidence]))
    }

    @Test("M27: state.json can't be read when the start looks for what the retirement kept: nothing starts until it can")
    func m27UnreadableStateHoldsTheStart() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        let container = try #require(a.coordinator?.runner.container)
        guard case .retired = a.files.wipeRetirement.retirePending(container: container, stateStore: a.files.stateStore) else {
            Issue.record("not retired")
            return
        }
        let state = a.files.stateStore.fileURL.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: state)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: state) }
        await a.startSync()
        #expect(a.controller?.engine == nil)
        #expect(a.controller?.legacyDeleteOutcomes.isEmpty == true)
        #expect(a.cloudState.ownership == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: state)
        try await a.sync()
        #expect(a.cloudState.ownership?.state == .sampledMatch)
        try await expectHomeDeletedEverywhere(world, setup)
    }

    @Test("M24: a crash between keeping the kept proof and removing the run's files, then a sync start before the retirement ends: the delete stands once and the retirement completes")
    func m24KeptProofCrashWindow() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        // The retirement kept the proof, then the process died before
        // removing anything.
        let record = try #require(try a.files.state())
        #expect(a.files.wipeRetirement.keepRunCopies(record, stateStore: a.files.stateStore, container: a.coordinator?.runner.container))
        #expect(try a.files.state()?.cloud?.keptTableProof == .init(evidence: [setup.evidence]))
        #expect(try a.files.state()?.retired == false)
        #expect(FileManager.default.fileExists(atPath: runsDirectoryPath(a)))

        // A sync start reads the run's files first (the kept tables' deletes
        // only, after the wipe) and consumes them.
        try await a.sync()
        try await expectHomeDeletedEverywhere(world, setup)

        // The retirement then completes, the proof as the start left it.
        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(!FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        #expect(state.cloud?.keptTableProof == .init(evidence: [setup.evidence]))
        try await a.sync()
        #expect(a.controller?.legacyDeleteOutcomes == [.notNeeded])
        #expect(try a.dump()["home"]?[setup.home] == nil)
        #expect(a.isHandedOff)
    }

    @Test("M25: a run proof the retirement can't read for now (a passing error) holds the retirement and the sync start back (fail closed); once it reads, everything converges")
    func m25UnreadableProofHoldsRetirementAndStart() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        let path = evidence.path(percentEncoded: false)
        // As data protection before the first unlock: there, and not readable.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        // The retirement keeps the files, the only source of the proof.
        await a.launch().settleWipeLaunchWorkForTesting()
        var state = try #require(try a.files.state())
        #expect(!state.retired)
        #expect(FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        #expect(state.cloud?.keptTableProof == nil && state.cloud?.ownershipSample == nil)
        #expect(state.cloud?.pendingLegacyDeletes == nil)
        // The user confirms the account (the sample can't be read), and the
        // start still waits: no fetch before the deletes stand.
        try await a.sync()
        #expect(a.cloudState.ownership?.state == .unknown)
        await a.controller?.adoptCurrentAccount()
        #expect(a.controller?.legacyDeleteOutcomes == [.retryLater(LegacyDeleteIntent.evidenceUnreadable)])
        #expect(a.controller?.engine == nil)
        #expect(a.controller?.phase == .checkingAccount)
        // Every later start waits the same way while the file stays unreadable.
        await a.startSync()
        #expect(a.controller?.legacyDeleteOutcomes.count == 2)
        #expect(a.controller?.engine == nil)
        #expect(world.server.newRecords(account: CloudWorld.alice)[setup.homeName]
            .map { !SyncPayloadCodec.isTombstone($0.payload) } == true)

        #expect(a.cloudState.legacyDeletesUnknown == nil)

        // Readable again (data protection lifted): the retirement keeps the
        // copies, and the start stands for the delete.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        await a.launch().settleWipeLaunchWorkForTesting()
        state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(state.cloud?.pendingLegacyDeletes == LegacyDeleteIntent.retained([setup.evidence]))
        try await a.sync()
        let established = (a.controller?.legacyDeleteOutcomes ?? []).compactMap { outcome in
            if case .established(let done) = outcome { done } else { nil }
        }
        #expect(established.map(\.tombstoned) == [1])
        #expect(try a.dump()["home"]?[setup.home] == nil)
        #expect(world.server.newRecords(account: CloudWorld.alice)[setup.homeName]
            .map { SyncPayloadCodec.isTombstone($0.payload) } == true)
        try await setup.b.sync()
        #expect(try setup.b.dump()["home"]?[setup.home] == nil)
        // The user confirmed an ownership the evidence could not prove: no
        // marker (as before), so a fresh device still looks in the old zone.
        #expect(!a.isHandedOff)
    }

    /// The user confirms the account the evidence can't prove, and sync starts.
    private func confirmAndStart(_ device: CloudDevice) async throws {
        try await device.sync()
        guard device.controller?.engine == nil else { return }
        #expect(device.controller?.phase == .accountChanged)
        await device.controller?.adoptCurrentAccount()
        try await device.sync()
    }

    private func storeMetaUnknown(_ device: CloudDevice) throws -> MigrationCloudState.LegacyDeletesUnknown? {
        let container = try #require(device.coordinator?.runner.container)
        return MigrationCloudState.LegacyDeletesUnknown.stored(
            in: try container.database.read { try StoreMetaSnapshot(reading: $0) })
    }

    @Test("M31: the run's proof file is gone and nothing kept the deletes: the retirement goes ahead, and sync resumes without them (council B); B's home reappearing is the only effect")
    func m31MissingProofRetiresAndSyncResumes() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        try FileManager.default.removeItem(at: evidence)

        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(!FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        #expect(state.cloud?.pendingLegacyDeletes == nil)
        try await confirmAndStart(a)
        let unknown = try #require(a.cloudState.legacyDeletesUnknown)
        #expect(unknown.reason == .evidenceGone)
        #expect(a.controller?.legacyDeleteOutcomes == [.unknown(unknown)])
        #expect(try storeMetaUnknown(a) == unknown)
        #expect(a.controller?.engine != nil)
        // The accepted effect: the home the old app deleted is back.
        #expect(try a.dump()["home"]?[setup.home] != nil)
        #expect(world.server.newRecords(account: CloudWorld.alice)[setup.homeName]
            .map { !SyncPayloadCodec.isTombstone($0.payload) } == true)
    }

    @Test("M32: an evidence file that fails to decode at two launches: sync resumes without the legacy deletes, the deleted trip reappearing is the only effect, and the flag outlives state.json")
    func m32CorruptEvidenceAtTwoLaunches() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        let b = try await world.migratedDevice("B", trips: all)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore(
            [world.x, world.z], extraEvidence: world.pendingDeleteEvidence(of: world.y)))
        await a.launch()
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        let corrupt = Data("not evidence".utf8)
        try corrupt.write(to: evidence)

        // First launch: seen once, nothing starts.
        try await a.sync()
        await a.controller?.adoptCurrentAccount()
        #expect(a.controller?.legacyDeleteOutcomes == [.retryLater(LegacyDeleteIntent.evidenceCorrupt)])
        #expect(a.controller?.engine == nil)
        #expect(a.cloudState.legacyDeletesUnknown == nil)

        // The next launch sees the same bytes: unknowable, recorded, and sync resumes.
        await a.launch()
        try await a.sync()
        let unknown = try #require(a.cloudState.legacyDeletesUnknown)
        #expect(unknown == .init(reason: .evidenceCorrupt, at: unknown.at, fileSize: corrupt.count,
                                 sha256: MigrationCloudState.LegacyDeletesUnknown.digest(corrupt)))
        #expect(a.controller?.legacyDeleteOutcomes == [.unknown(unknown)])
        #expect(a.cloudState.legacyDeletes == nil)
        #expect(try storeMetaUnknown(a) == unknown)
        // The only effect: Y, deleted on the old app, is back on A; both stores agree.
        #expect(try a.trips() == all)
        #expect(try a.dump() == b.dump())
        #expect(world.server.uploads(by: "A").allSatisfy { !$0.isTombstone })
        #expect(!a.isHandedOff)

        // state.json is lost: the rebuilt record keeps the flag from store_meta.
        try Data("{not json".utf8).write(to: a.files.stateStore.fileURL)
        await a.launch()
        #expect(a.isActive)
        #expect(a.cloudState.legacyDeletesUnknown == unknown)
        try await confirmAndStart(a)
        #expect(a.controller?.legacyDeleteOutcomes.last == .unknown(unknown))
        #expect(a.controller?.engine != nil)
    }

    @Test("M35: the evidence reads again after the deletes were recorded unknowable, then Delete All Data: the retirement still keeps the readable deletes, and the flag stays")
    func m35ReadableEvidenceKeptDespiteTheFlag() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        _ = try await world.migratedDevice("B", trips: all)
        let deleted = world.pendingDeleteEvidence(of: world.y)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore([world.x, world.z], extraEvidence: deleted))
        await a.launch()
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        let readable = try Data(contentsOf: evidence)
        try Data("not evidence".utf8).write(to: evidence)
        try await a.sync()
        await a.controller?.adoptCurrentAccount()
        await a.launch()
        await a.startSync()
        let unknown = try #require(a.cloudState.legacyDeletesUnknown)
        await a.controller?.stop()

        // Restored readable; then the wipe, before the next start.
        try readable.write(to: evidence)
        #expect(a.deleteAllData())
        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(state.cloud?.pendingLegacyDeletes == LegacyDeleteIntent.retained(deleted))
        #expect(state.cloud?.legacyDeletesUnknown == unknown)
    }

    @Test("M33: state.json unreadable after a wipe retired the run's files: the rebuilt record has no evidence and no copies, so the deletes are recorded unknowable and sync resumes once the user confirms")
    func m33RebuiltAfterWipeResumes() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        await a.launch().settleWipeLaunchWorkForTesting()
        #expect(try a.files.state()?.retired == true)
        #expect(try a.files.state()?.cloud?.pendingLegacyDeletes?.isEmpty == false)

        try Data("{not json".utf8).write(to: a.files.stateStore.fileURL)
        await a.launch()
        #expect(a.isActive)
        let unknown = try #require(a.cloudState.legacyDeletesUnknown)
        #expect(unknown.reason == .stateRebuilt)
        #expect(try storeMetaUnknown(a) == unknown)
        try await confirmAndStart(a)
        #expect(a.controller?.legacyDeleteOutcomes == [.unknown(unknown)])
        #expect(a.controller?.engine != nil)
        #expect(a.cloudState.legacyDeletesUnknown == unknown)
        // The accepted effect: B's copy of the home comes back.
        #expect(try a.dump()["home"]?[setup.home] != nil)
    }

    @Test("M36: the evidence is recovered after a rebuild recorded the deletes unknowable: the start still uses it, and the home's delete stands")
    func m36EvidenceRecoveredAfterRebuild() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        let readable = try Data(contentsOf: evidence)
        await a.launch().settleWipeLaunchWorkForTesting()
        try Data("{not json".utf8).write(to: a.files.stateStore.fileURL)
        await a.launch()
        let unknown = try #require(a.cloudState.legacyDeletesUnknown)
        #expect(unknown.reason == .stateRebuilt)

        // Restored from a backup before the first start.
        try FileManager.default.createDirectory(at: evidence.deletingLastPathComponent(), withIntermediateDirectories: true)
        try readable.write(to: evidence)
        try await confirmAndStart(a)
        let established = (a.controller?.legacyDeleteOutcomes ?? []).compactMap { outcome in
            if case .established(let done) = outcome { done } else { nil }
        }
        #expect(established.map(\.tombstoned) == [1])
        #expect(try a.dump()["home"]?[setup.home] == nil)
        #expect(a.cloudState.legacyDeletesUnknown == unknown)
    }

    @Test("M34: a corrupt run proof never holds Delete All Data's retirement: the deletes are recorded unknowable first (state.json and store_meta), then the files go, and sync resumes")
    func m34CorruptProofRetires() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let setup = try await keptDeleteThenWipe(world)
        let a = setup.a
        let runID = try #require(try a.files.state()?.runID)
        let evidence = a.files.migration.appending(path: "runs/\(runID.uuidString)/\(OldZoneEvidenceRecord.fileName)")
        let corrupt = Data("not evidence".utf8)
        try corrupt.write(to: evidence)

        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(!FileManager.default.fileExists(atPath: runsDirectoryPath(a)))
        let unknown = try #require(state.cloud?.legacyDeletesUnknown)
        #expect(unknown.reason == .evidenceCorrupt && unknown.fileSize == corrupt.count
            && unknown.sha256 == MigrationCloudState.LegacyDeletesUnknown.digest(corrupt))
        #expect(try storeMetaUnknown(a) == unknown)

        try await confirmAndStart(a)
        #expect(a.controller?.legacyDeleteOutcomes == [.unknown(unknown)])
        #expect(a.controller?.engine != nil)
        #expect(try a.dump()["home"]?[setup.home] != nil)
    }

    // MARK: M28-M30 (final review, round 2)

    @Test("M28: Delete All Data before the first sync start keeps every table's unsent deletes: B's copy of the trip A deleted on the old app ends deleted everywhere")
    func m28WipeKeepsWipedTablesDeletes() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        // B migrates with Y and uploads it to the new zone.
        let b = try await world.migratedDevice("B", trips: all)
        #expect(b.isHandedOff)
        // A deleted Y on the old app; the delete never reached the old zone.
        let deleted = world.pendingDeleteEvidence(of: world.y)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore([world.x, world.z], extraEvidence: deleted))
        await a.launch()
        #expect(a.isActive)
        #expect(a.controller?.engine == nil)
        #expect(a.deleteAllData())
        await a.launch().settleWipeLaunchWorkForTesting()
        let state = try #require(try a.files.state())
        #expect(state.retired)
        #expect(state.cloud?.pendingLegacyDeletes == LegacyDeleteIntent.retained(deleted))

        try await a.sync()
        let established = (a.controller?.legacyDeleteOutcomes ?? []).compactMap { outcome in
            if case .established(let done) = outcome { done } else { nil }
        }
        #expect(established.map(\.tombstoned) == [rowKeys(of: world.y).count])
        #expect(try a.trips().allSatisfy { $0.id != world.y.id })
        #expect(zoneDeleted([world.y], world: world))
        try await b.sync()
        #expect(try b.trips().allSatisfy { $0.id != world.y.id })
        let c = try world.device("C")
        await c.launch()
        try await c.sync()
        #expect(try c.trips().allSatisfy { $0.id != world.y.id })
    }

    @Test("M29: the old zone stops listing Y after A's start tombstoned it: the tombstones still go out before A's handoff")
    func m29StandingDeletesUploadBeforeTheHandoff() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y, world.z]
        world.seedOldZone(all)
        // B holds Y as migrated, offline.
        let b = try await world.migratedDevice("B", trips: all, sync: false)
        let deleted = world.pendingDeleteEvidence(of: world.y)
        let a = try world.device("A")
        try a.installLegacy(try await world.mirroredStore([world.x, world.z], extraEvidence: deleted))
        await a.launch()
        await a.startSync()
        #expect(a.cloudState.legacyDeletes?.standing.map { Set($0) } == Set(rowKeys(of: world.y)))
        #expect(!a.isHandedOff)
        // Y leaves the old zone: no capture names it any more.
        for record in deleted { world.server.deleteOldRecord(account: CloudWorld.alice, name: record.recordName) }

        try await a.sync()
        #expect(a.isHandedOff)
        #expect(zoneDeleted([world.y], world: world))
        #expect(Set(world.server.uploads(by: "A").filter(\.isTombstone).map(\.recordName)) == recordNames(of: [world.y]))

        // B's first fetch meets the tombstones; a fresh device has no Y.
        try await b.sync()
        #expect(try b.trips() == [world.x, world.z])
        let c = try world.device("C")
        await c.launch()
        #expect(c.hydration.mirror.rounds == 0)
        try await c.sync()
        #expect(try c.trips() == [world.x, world.z])
    }

    @Test("M30: a zone reset while the marker repair awaits voids it: nothing is saved until the rebuilt zone was fetched")
    func m30ZoneResetDuringTheMarkerRepair() async throws {
        let world = CloudWorld()
        defer { world.cleanUp() }
        let all = [world.x, world.y]
        world.seedOldZone(all)
        let a = try await world.migratedDevice("A", trips: all)
        #expect(a.isHandedOff)
        world.server.removeHandoffRecords(account: CloudWorld.alice)
        await a.controller?.receive(.zoneReset)
        #expect(a.cloudState.markerRepair == .init(account: CloudWorld.alice, generation: 1))
        // The fetch after the reset starts the repair; a second reset
        // arrives while it awaits the account and readiness.
        let controller = try #require(a.controller)
        controller.duringResaveAwait = { await controller.receive(.zoneReset) }
        try await controller.fetchOnce()
        #expect(!world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.cloudState.markerRepair == .init(account: CloudWorld.alice, generation: 2))

        // The rebuilt zone's fetch: the repair saves the marker.
        try await controller.fetchOnce()
        #expect(world.server.handoffMarkerPresent(account: CloudWorld.alice))
        #expect(a.cloudState.markerRepair == nil)
        #expect(a.isHandedOff)
    }
}

// MARK: - D4 at the start gate

/// A gate for a store that activated empty without an account, so the
/// start check's side of D4 runs on its own.
@MainActor
final class EmptyStoreGate: MigrationSyncGate {
    var state = MigrationCloudState()
    var answer: EmptyStoreRehydration = .notNeeded(.nothingToHydrate)
    private(set) var asked: [String] = []
    var cloudFacts: MigrationCloudFacts? { MigrationCloudFacts(origin: .freshEmpty, emptyReason: .noAccount) }
    func loadCloudState() -> MigrationCloudState { state }
    func saveCloudState(_ state: MigrationCloudState) throws { self.state = state }
    /// While true, the look waits for `release()` (an unanswered look).
    var holds = false
    private var waiting: CheckedContinuation<Void, Never>?

    func rehydrateEmptyStore(account: String) async -> EmptyStoreRehydration {
        asked.append(account)
        if holds { await withCheckedContinuation { waiting = $0 } }
        return answer
    }

    var isWaiting: Bool { waiting != nil }

    func release() {
        holds = false
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
@Suite("D4 empty-store look at the first sync start (WP9)", .serialized)
struct MigrationEmptyStoreStartTests {
    private func setUp(rows: [LegacyTrip] = [], handoff: Bool = false)
        async throws -> (FakeCloudServer, EmptyStoreGate, ReplicaSyncController, ModelContainer, UserDefaults, String) {
        let server = FakeCloudServer()
        server.seedOldZone(account: CloudWorld.alice, trips: [LegacyTrip.make("Fixtureville loop", places: ["Fixtureville"], day: 0)])
        let services = FakeCloudServices(server: server, device: "C", account: FakeCloudAccount(CloudWorld.alice))
        if handoff {
            try await services.save(MigrationHandoff.records(runID: "other", rowCount: 1, coveredOldZoneRecords: 1, completedAt: .now))
        }
        let container = try ModelContainer(for: TestSupport.schema, configurations: [ModelConfiguration(url: TestSupport.temporaryStoreURL())])
        if !rows.isEmpty {
            let context = ModelContext(container)
            for legacy in rows {
                let trip = Trip(startDate: legacy.start)
                trip.id = legacy.id
                trip.customName = legacy.name
                context.insert(trip)
            }
            try context.save()
        }
        let suite = "MigrationEmptyStore-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: CloudSyncDefaultsKeys.iCloudSyncEnabled)
        let gate = EmptyStoreGate()
        let controller = ReplicaSyncController(
            gate: gate, store: StoreSyncAdapter(container: container), services: services, defaults: defaults)
        return (server, gate, controller, container, defaults, suite)
    }

    @Test("An empty store with no handoff in iCloud looks first; the engine never starts before the answer")
    func emptyStoreLooksFirst() async throws {
        let (server, gate, controller, container, defaults, suite) = try await setUp()
        defer { defaults.removePersistentDomain(forName: suite); _ = container }
        gate.answer = .retryLater
        await controller.start()
        #expect(controller.startDecisions == [.rehydrate])
        #expect(gate.asked == [CloudWorld.alice])
        #expect(controller.engine == nil)
        #expect(controller.phase == .checkingAccount)
        #expect(server.uploads.isEmpty)
        #expect(gate.state.emptyStoreRecheck == nil)

        // Settled: recorded once, then sync starts; a later start never looks again.
        gate.answer = .notNeeded(.nothingToHydrate)
        await controller.start()
        #expect(gate.state.emptyStoreRecheck?.outcome == .nothingToHydrate)
        #expect(controller.engine != nil)
        controller.relaunch()
        await controller.start()
        #expect(gate.asked.count == 2)
    }

    @Test("A start while the look is unanswered starts nothing and asks nothing more")
    func startDuringTheLook() async throws {
        let (server, gate, controller, container, defaults, suite) = try await setUp()
        defer { defaults.removePersistentDomain(forName: suite); _ = container }
        gate.holds = true
        let first = Task { await controller.start() }
        while !gate.isWaiting { await Task.yield() }
        #expect(controller.isRehydrating)
        await controller.start()
        #expect(gate.asked == [CloudWorld.alice])
        #expect(controller.startDecisions == [.rehydrate])
        #expect(controller.engine == nil)
        #expect(server.uploads.isEmpty)

        gate.answer = .notNeeded(.nothingToHydrate)
        gate.release()
        await first.value
        #expect(gate.asked == [CloudWorld.alice])
        #expect(gate.state.emptyStoreRecheck?.outcome == .nothingToHydrate)
        #expect(controller.engine != nil)
    }

    @Test("A handoff in iCloud, or rows of its own, end the look without replacing anything")
    func handoffOrRowsSkipTheLook() async throws {
        let (handoffServer, handoffGate, handoffController, c1, d1, s1) = try await setUp(handoff: true)
        defer { d1.removePersistentDomain(forName: s1); _ = c1; _ = handoffServer }
        await handoffController.start()
        #expect(handoffGate.asked.isEmpty)
        #expect(handoffGate.state.emptyStoreRecheck?.outcome == .handoffExists)
        #expect(handoffController.engine != nil)

        let own = LegacyTrip.make("Testhaven day", places: [], day: 3)
        let (rowsServer, rowsGate, rowsController, c2, d2, s2) = try await setUp(rows: [own])
        defer { d2.removePersistentDomain(forName: s2); _ = c2 }
        let adapter = StoreSyncAdapter(container: c2)
        let userRows = { () throws -> [String: [SyncRow]] in
            var rows: [String: [SyncRow]] = [:]
            for entity in SyncRecordNaming.applyOrder where entity != "photo_import_state" {
                rows[entity] = try adapter.rows(of: entity, after: nil, limit: 10_000)
            }
            return rows
        }
        let before = try userRows()
        await rowsController.start()
        #expect(rowsGate.asked.isEmpty)
        #expect(rowsGate.state.emptyStoreRecheck?.outcome == .userRowsPresent)
        try await rowsController.sync()
        // The store's own rows are kept and uploaded, column for column.
        #expect(rowsServer.uploads(by: "C").map(\.recordName).contains(SyncRecordNaming.recordName(entity: "trip", id: own.id)))
        let kept = try #require(try adapter.rows(of: "trip", after: nil, limit: 10).first)
        #expect(kept.id == own.id && kept.columns["custom_name"] == .text(own.name))
        #expect(try userRows().mapValues { $0.map(\.columns) } == before.mapValues { $0.map(\.columns) })
        #expect(try storeMatchesServer(adapter, server: rowsServer, account: CloudWorld.alice))
    }
}

// MARK: - The replica stays a replica

/// `ReplicaSyncEngine` and `ReplicaSyncController` port these production
/// functions (what the engine exposes as functions, such as `makeBatch`, is
/// called instead); a change to one fails here until the port is re-read and
/// the fingerprint updated. Fingerprint: SHA-256 (first 16 hex digits) of the
/// function's text, comment and blank lines dropped, trailing spaces trimmed.
struct ReplicaDriftTests {
    static let mirrored: [(file: String, function: String, fingerprint: String)] = [
        ("CloudSyncEngine.swift", "start", "db719363520b24a7"),
        ("CloudSyncEngine.swift", "handoffReadiness", "0fb6f216239fdda8"),
        ("CloudSyncEngine.swift", "acknowledgeDivergences", "cbd6694c797689fc"),
        ("CloudSyncEngine.swift", "tombstoneLegacyDeletes", "461197f4bc09da6f"),
        ("CloudSyncEngine.swift", "drainLocalChanges", "09bbcbcb3bf96074"),
        ("CloudSyncEngine.swift", "schedule", "5348c22a923bcb3a"),
        ("CloudSyncEngine.swift", "enqueueAllRows", "630a43d8b6a3c266"),
        ("CloudSyncEngine.swift", "enqueueAllTombstones", "55ac7df190701359"),
        ("CloudSyncEngine.swift", "queueSweep", "759a38a1f0670aa4"),
        ("CloudSyncEngine.swift", "checkSweepDone", "dde15e0d0f775e5e"),
        ("CloudSyncEngine.swift", "recreateVanishedRecords", "320f7e87cd8eba7a"),
        ("CloudSyncEngine.swift", "handleEvent", "85411e3f1c6a3632"),
        ("CloudSyncEngine.swift", "nextRecordZoneChangeBatch", "9cf75420335c75e5"),
        ("CloudSyncEngine.swift", "buildRecords", "b36f76b3da91fedc"),
        ("CloudSyncEngine.swift", "applyFetched", "c00c1894dbbe4fa3"),
        ("CloudSyncEngine.swift", "finish", "96d8d11bc1dd3ccd"),
        ("CloudSyncEngine.swift", "heldNames", "136856c6022ebeb3"),
        ("CloudSyncEngine.swift", "supersedeHeld", "d4205f12602c0c12"),
        ("CloudSyncEngine.swift", "hold", "55012a0cdd94cf9b"),
        ("CloudSyncEngine.swift", "retryHeld", "6c5846dd7a1710c5"),
        ("CloudSyncEngine.swift", "handleSent", "b833b7af6cc103d5"),
        ("CloudSyncEngine.swift", "resolveConflicts", "6330fb3ffcfc1929"),
        ("CloudSyncEngine.swift", "handleAccountChange", "e1767b65a1686403"),
        ("CloudSyncEngine.swift", "currentState", "efad634d65be588c"),
        ("CloudSyncEngine.swift", "func forgetWipedData() async", "137d6391252d7b52"),
        ("CloudSyncEngine.swift", "wipeUnhandled", "557215aeb137ea48"),
        ("CloudSyncEngine.swift", "forgetWipedDataNow", "48d9e2795306c560"),
        ("CloudSyncEngine.swift", "localChangesCommitted", "c3a4b39e524676f4"),
        ("CloudSyncEngine.swift", "saveMetadata", "68998be44fd95d08"),
        ("CloudSyncEngine.swift", "persist", "c214afa5b18af668"),
        ("CloudSyncEngine.swift", "beginRemoteWrite", "b115163e91f72baa"),
        ("CloudSyncEngine.swift", "endRemoteWrite", "c759d20abd9a6d8e"),
        ("CloudSyncEngine.swift", "unschedule", "acdbe91755bf3234"),
        ("CloudSyncController.swift", "start", "8289e36c0d36cca0"),
        ("CloudSyncController.swift", "adoptCurrentAccount", "3239ff521188d1e7"),
        ("CloudSyncController.swift", "receive", "f32dfb7f42293ec7"),
        ("CloudSyncController.swift", "syncDidStart", "b1ad9661bd8e41bb"),
        ("CloudSyncController.swift", "queueStandingDeletes", "22f2f26e386ee89a"),
        ("CloudSyncController.swift", "rehydrate", "2d3b98baaeff98c4"),
        ("CloudSyncController.swift", "recordDivergence", "1faa1465795ab18f"),
        ("CloudSyncController.swift", "wipeOverrodeDivergence", "611395ce1f3764c8"),
        ("CloudSyncController.swift", "useICloudVersions", "434a312b98b34768"),
        ("CloudSyncController.swift", "invalidateAccountBoundState", "85b91b553e7f4d53"),
        ("CloudSyncController.swift", "evaluateHandoffIfDue", "abb503c0435f6f15"),
        ("CloudSyncController.swift", "apply", "d0b19994eca05846"),
        ("CloudSyncController.swift", "func forgetWipedData() async", "6c7d5ff13b742291"),
        ("CloudSyncController.swift", "handoffIsOpen", "c1864430849c8a13"),
        ("CloudSyncController.swift", "recordEmptyStoreRecheck", "3bbe136ef79f51f0"),
        ("CloudSyncController.swift", "markerLost", "298a2d35b1bfb15c"),
        ("CloudSyncController.swift", "checkMarkerOnce", "515ee3dfc5d7df51"),
        ("CloudSyncController.swift", "resaveMarkerIfDue", "7fd343e8f6a6974c"),
    ]

    static func fingerprint(of function: String, in source: String) -> String? {
        // A name, or (with a parenthesis) the exact text that starts it.
        let patterns = function.contains("(") ? [function] : ["func \(function)(", "func \(function)<", "var \(function):"]
        guard let match = patterns
            .lazy.compactMap({ source.range(of: $0) }).first else { return nil }
        let lineStart = source[..<match.lowerBound].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex
        guard let open = source[match.lowerBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var end = open
        for index in source[open...].indices {
            let character = source[index]
            if character == "{" { depth += 1 } else if character == "}" {
                depth -= 1
                if depth == 0 { end = index; break }
            }
        }
        let lines = source[lineStart...end].split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                var line = line
                while let last = line.last, last == " " || last == "\t" { line = line.dropLast() }
                return line
            }
            .filter { line in
                let trimmed = line.drop { $0 == " " || $0 == "\t" }
                return !trimmed.isEmpty && !trimmed.hasPrefix("//")
            }
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    @Test("The production sync functions the replica ports are unchanged")
    func productionFunctionsUnchanged() throws {
        let sync = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "TravelLog/Services/Sync", directoryHint: .isDirectory)
        for (file, function, expected) in Self.mirrored {
            let source = try String(contentsOf: sync.appending(path: file), encoding: .utf8)
            #expect(Self.fingerprint(of: function, in: source) == expected,
                    "\(file) \(function) changed: re-port it in TravelLogTestSupport/FakeCloud and update its fingerprint")
        }
    }
}
