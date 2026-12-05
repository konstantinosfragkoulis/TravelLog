//
//  ClassifierReusedReadTests.swift
//  TravelLogTripTests
//
//  The classifier answers some store reads from what it already holds
//  (`TripClassifier.ReusedRead`): an unchanged orbit evidence read, the
//  timeline across a pass's units, the journey walk's copies, the edited-trip
//  heal scan. Each case here runs the same pass twice from one stored
//  fixture, once with every read done the old way and once with the reuse,
//  and compares every stay and trip field by field. Another context writes
//  between units (inserts, deletes, moved and re-timed stays, changed orbit
//  evidence, a re-keyed edited trip), and a unit fails and rolls back.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Classifier reused reads", IsolatedTitleDefaults(), .timeLimit(.minutes(5)))
struct ClassifierReusedReadTests {
    nonisolated static let base = Date(timeIntervalSince1970: 1_704_067_200)
    nonisolated static let day: TimeInterval = 86_400
    static let allReads: Set<TripClassifier.ReusedRead> = [.orbitEvidence, .journeyCopies, .healScan, .timeline]

    /// What another context does before the classifier's `n`th unit save.
    enum Interference: Sendable {
        case none
        /// Inserts, deletes, re-times and moves stays, changes orbit
        /// evidence and live support, and re-keys an edited trip.
        case writes
        /// `writes`, and the fifth unit save fails, rolling its unit back.
        case writesAndFailure
    }

    struct Fixture: Sendable {
        let url: URL
        let stayIDs: [UUID]
        let editedTripIDs: [UUID]
        let tripIDs: Set<UUID>
        let rekeyedID = UUID()
        let insertedIDs = (0..<3).map { _ in UUID() }
    }

    // MARK: - Fixture

    /// A Home at the origin; 70 days of home days, day outings and two- to
    /// four-day trips 60 to 120 km away with airport and blip stops; live,
    /// merged (with member pings, some live) and photo stays; Visit links;
    /// an exclude area. A first pass groups trips, two of which the user
    /// then renames. Coordinates are round and fictional.
    static func makeFixture(seed: UInt64) async throws -> Fixture {
        let url = TestSupport.temporaryStoreURL()
        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)
        var rng = SplitMix64(state: seed)
        context.insert(Home(label: "Home", latitude: 0, longitude: 0, radiusKm: 2,
                            startedAt: base.addingTimeInterval(-400 * day)))
        context.insert(HomeAreaOverride(kind: .exclude, centerLatitude: 0.3, centerLongitude: 0.3,
                                        radiusKm: 1, homeID: nil))
        var stayIDs: [UUID] = []
        var dayIndex = 0
        func add(_ day: Int, _ hour: Double, _ minutes: Double, _ lat: Double, _ lon: Double,
                 airport: Bool = false, rng: inout SplitMix64) {
            let start = base.addingTimeInterval(Double(day) * Self.day + hour * 3600)
            let roll = Int.random(in: 0..<10, using: &rng)
            let source: DataSource = roll < 6 ? .liveSLC : (roll < 8 ? .merged : .photoImport)
            var pingIDs: [UUID] = []
            if source == .merged {
                for index in 0..<2 {
                    let ping = LocationPing(timestamp: start.addingTimeInterval(Double(index) * 60),
                        latitude: lat, longitude: lon, horizontalAccuracy: 10, h3IndexRes6: "reuse",
                        source: index == 0 && roll == 6 ? .liveSLC : .photoImport)
                    context.insert(ping)
                    pingIDs.append(ping.id)
                }
            }
            let stay = Stay(startTime: start, endTime: start.addingTimeInterval(minutes * 60),
                centroidLatitude: lat, centroidLongitude: lon, h3IndexRes6: "reuse-\(stayIDs.count)",
                pingCount: max(2, pingIDs.count), distanceFromHomeKm: (abs(lat) + abs(lon)) * 111,
                pingIDs: pingIDs, source: source)
            stay.isAirport = airport
            // Places, so a summary a heal recomputes can differ from the stored one.
            stay.locality = "Town \(Int((lat * 100).rounded()))-\(Int((lon * 100).rounded()))"
            stay.isoCountryCode = lat >= 0.5 ? "IT" : "GR"
            stay.country = lat >= 0.5 ? "Italy" : "Greece"
            context.insert(stay)
            if source == .merged, Bool.random(using: &rng) { context.insert(Visit(stayID: stay.id)) }
            stayIDs.append(stay.id)
        }
        while dayIndex < 70 {
            let kind = Int.random(in: 0..<10, using: &rng)
            if kind < 5 {
                add(dayIndex, 0, 480, 0, 0, rng: &rng)
                if kind < 3 {
                    let outing = [(0.1, 0.0), (0.0, 0.1), (0.3, 0.3), (0.2, -0.1)][kind]
                    add(dayIndex, 10, Double(Int.random(in: 60...300, using: &rng)), outing.0, outing.1, rng: &rng)
                }
                add(dayIndex, 18, 360, 0, 0, rng: &rng)
                dayIndex += 1
            } else {
                let length = Int.random(in: 2...4, using: &rng)
                let place = (0.5 + Double(kind - 5) * 0.1, 0.6)
                add(dayIndex, 0, 420, 0, 0, rng: &rng)
                add(dayIndex, 8, 70, 0.1, 0.1, airport: true, rng: &rng)
                add(dayIndex, 10, 20, 0.3, 0.4, rng: &rng)
                for night in 0..<length {
                    add(dayIndex + night, 13, 240, place.0 + 0.01, place.1, rng: &rng)
                    add(dayIndex + night, 18, Double(Int.random(in: 10...40, using: &rng)), place.0, place.1 + 0.02, rng: &rng)
                    add(dayIndex + night, 20, 720, place.0, place.1, rng: &rng)
                }
                add(dayIndex + length, 9, 60, 0.1, 0.1, airport: true, rng: &rng)
                add(dayIndex + length, 12, 600, 0, 0, rng: &rng)
                dayIndex += length + 1
            }
        }
        try context.save()

        let classifier = TripClassifier(modelContainer: container)
        let seeded = await StoreReadReuse.TestHook.$legacy.withValue(allReads) {
            await classifier.classifyAndAssembleTripsQueuedWithGates(
                maxStaysPerCall: nil, gate: PipelineGate(forTesting: ()))
        }
        #expect(seeded)
        let trips = try context.fetch(FetchDescriptor<Trip>(sortBy: [SortDescriptor(\.startDate)]))
            .filter { !$0.isDeleted }
        #expect(trips.count >= 4)
        let edited = [trips[1], trips[trips.count - 2]]
        for (index, trip) in edited.enumerated() {
            trip.userEdited = true
            trip.customName = "Renamed \(index)"
        }
        // Stays the rebuild classifies again, so the heal reads edited owners.
        for stay in try context.fetch(FetchDescriptor<Stay>()) where stay.category == .destination {
            if Int.random(in: 0..<3, using: &rng) == 0 { stay.category = .unclassified }
        }
        try context.save()
        return Fixture(url: url, stayIDs: stayIDs, editedTripIDs: edited.map(\.id),
                       tripIDs: Set(trips.map(\.id)))
    }

    // MARK: - Runs

    /// Opens a copy of the fixture, runs `pass` with `legacy` reads done the
    /// old way while `interference` writes from another context, and returns
    /// the store's rows and the reads the classifier reused.
    static func run(
        _ fixture: Fixture, legacy: Set<TripClassifier.ReusedRead>, interference: Interference,
        pass: @escaping @Sendable (TripClassifier, PipelineGate) async -> String,
        crossCheck: StoreReadReuse.Counter? = nil
    ) async throws -> (snapshot: [String], reused: StoreReadReuse.Counter) {
        let url = TestSupport.temporaryStoreURL()
        try TestSupport.copyStoreFamily(from: fixture.url, to: url)
        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let classifier = TripClassifier(modelContainer: container)
        await classifier.setUncappedStage2UnitSizeForTesting(5)
        let counter = StoreReadReuse.Counter()
        let saves = SaveCounter()
        let hook: @Sendable () throws -> Void = {
            let n = saves.next()
            guard interference != .none else { return }
            if interference == .writesAndFailure, n == 5 { throw CocoaError(.fileWriteUnknown) }
            try interfere(n, fixture: fixture, container: container)
        }
        let outcome = await StoreReadReuse.TestHook.$legacy.withValue(legacy) {
            await StoreReadReuse.TestHook.$counter.withValue(counter) {
                await StoreReadReuse.TestHook.$crossCheck.withValue(crossCheck) {
                    await TripClassifier.SaveTestHook.$beforeSave.withValue(hook) {
                        await pass(classifier, PipelineGate(forTesting: ()))
                    }
                }
            }
        }
        // A pass a failed unit stopped finishes on the next call.
        let recovery = await StoreReadReuse.TestHook.$legacy.withValue(legacy) {
            await StoreReadReuse.TestHook.$counter.withValue(counter) {
                await StoreReadReuse.TestHook.$crossCheck.withValue(crossCheck) {
                    await classifier.classifyAndAssembleTripsQueuedWithGates(
                        maxStaysPerCall: nil, gate: PipelineGate(forTesting: ()))
                }
            }
        }
        return (["outcome \(outcome)", "recovery \(recovery)"]
            + (try snapshot(container, fixture: fixture)), counter)
    }

    final class SaveCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }

    /// Another context's commit before the classifier's `n`th unit save.
    nonisolated static func interfere(_ n: Int, fixture: Fixture, container: ModelContainer) throws {
        let context = ModelContext(container)
        func stay(_ index: Int) throws -> Stay? {
            let id = fixture.stayIDs[index % fixture.stayIDs.count]
            return try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.id == id })).first
        }
        func trip(_ id: UUID) throws -> Trip? {
            try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first
        }
        switch n {
        case 2:
            // A new stop mid-timeline and a new stay at home.
            for (index, (offset, lat)) in [(13.6, 0.7), (30.1, 0.0)].enumerated() {
                let start = base.addingTimeInterval(offset * day)
                let inserted = Stay(startTime: start, endTime: start.addingTimeInterval(5400),
                    centroidLatitude: lat, centroidLongitude: lat, h3IndexRes6: "inserted",
                    pingCount: 2, distanceFromHomeKm: lat * 150, pingIDs: [])
                inserted.id = fixture.insertedIDs[index]
                context.insert(inserted)
            }
        case 3:
            // Re-timed past a neighbour, and moved: order and orbit evidence change.
            if let moved = try stay(40) {
                moved.startTime += 7 * 3600
                moved.endTime += 7 * 3600
                moved.centroidLatitude += 0.01
            }
            try stay(41)?.category = .transit
        case 4:
            // Live support: a Visit link and a merged stay turned photo.
            if let linked = try stay(12) { context.insert(Visit(stayID: linked.id)) }
            try stay(13)?.source = .photoImport
        case 6:
            // An edited trip takes a new UUID; its stays follow.
            try trip(fixture.editedTripIDs[0])?.id = fixture.rekeyedID
        case 7:
            if let gone = try stay(60) { context.delete(gone) }
            context.insert(HomeAreaOverride(kind: .exclude, centerLatitude: 0.6, centerLongitude: 0.6,
                                            radiusKm: 1, homeID: nil))
        case 8:
            // A stay of another trip's place moves into the other edited trip.
            if let owner = try trip(fixture.editedTripIDs[1]),
               let moved = try context.fetch(FetchDescriptor<Stay>(sortBy: [SortDescriptor(\.startTime)]))
                .first(where: { $0.centroidLatitude >= 0.5 && $0.trip?.id != owner.id
                    && $0.locality != owner.stays?.first?.locality }) {
                moved.trip = owner
                moved.category = .unclassified
            }
        case 10:
            try stay(90)?.endTime += 3600
            if let gone = try stay(91) { context.delete(gone) }
        default:
            return
        }
        try context.save()
    }

    /// Every stay and trip, field by field. Trips are named by their stays;
    /// a trip UUID the fixture or a test did not choose is "new" (assembly
    /// draws it at random); write times are left out.
    static func snapshot(_ container: ModelContainer, fixture: Fixture) throws -> [String] {
        let context = ModelContext(container)
        let stays = try context.fetch(FetchDescriptor<Stay>())
        let trips = try context.fetch(FetchDescriptor<Trip>())
        var members: [UUID: [String]] = [:]
        for stay in stays { if let ref = stay._tripRef { members[ref, default: []].append(stay.id.uuidString) } }
        func tripKey(_ id: UUID?) -> String {
            guard let id else { return "-" }
            return "[" + (members[id] ?? []).sorted().joined(separator: ",") + "]"
        }
        let known = fixture.tripIDs.union([fixture.rekeyedID])
        var lines: [String] = []
        for stay in stays {
            let fields = zip(Stay.table.columns, Stay.table.columns.map { $0.encode(stay) }).map { column, value in
                column.name == "trip_id" ? "trip_id=\(tripKey(stay._tripRef))" : "\(column.name)=\(value)"
            }
            lines.append("stay " + fields.joined(separator: " "))
        }
        for trip in trips {
            let fields = zip(Trip.table.columns, Trip.table.columns.map { $0.encode(trip) }).compactMap { column, value in
                switch column.name {
                case "id": known.contains(trip.id) ? "id=\(trip.id)" : "id=new"
                case "summary_generated_at": nil
                default: "\(column.name)=\(value)"
                }
            }
            lines.append("trip \(tripKey(trip.id)) " + fields.joined(separator: " "))
        }
        return lines.sorted()
    }

    static func expectSame(_ legacy: [String], _ reused: [String], _ label: String) {
        #expect(legacy.count == reused.count, "\(label): row counts")
        let diff = Array(Set(legacy).symmetricDifference(reused).sorted().prefix(6))
        #expect(diff.isEmpty, "\(label): \(diff.joined(separator: "\n"))")
    }

    static let rebuild: @Sendable (TripClassifier, PipelineGate) async -> String = { classifier, gate in
        "\(await classifier.reclassifyAll(gate: gate))"
    }

    static let drain: @Sendable (TripClassifier, PipelineGate) async -> String = { classifier, gate in
        "\(await classifier.classifyAndAssembleTripsQueuedWithGates(maxStaysPerCall: nil, gate: gate))"
    }

    // MARK: - Tests

    @Test("A rebuild gives the same trips and stays with every read reused, alone or together",
          arguments: [Interference.none, .writes, .writesAndFailure])
    func rebuildMatchesOldReads(_ interference: Interference) async throws {
        let fixture = try await Self.makeFixture(seed: 0x5EED_0001)
        let old = try await Self.run(fixture, legacy: Self.allReads, interference: interference, pass: Self.rebuild)
        let new = try await Self.run(fixture, legacy: [], interference: interference, pass: Self.rebuild)
        Self.expectSame(old.snapshot, new.snapshot, "all reads")
        #expect(old.reused[.timeline] == 0 && old.reused[.orbitEvidence] == 0)
        // Every reuse is taken on this fixture.
        for read in Self.allReads { #expect(new.reused[read] > 0, "\(read) never reused") }
        for read in Self.allReads {
            let single = try await Self.run(fixture, legacy: Self.allReads.subtracting([read]),
                                            interference: interference, pass: Self.rebuild)
            Self.expectSame(old.snapshot, single.snapshot, "only \(read)")
        }
    }

    @Test("An uncapped classification pass gives the same trips and stays with the reads reused",
          arguments: [Interference.none, .writes, .writesAndFailure])
    func drainMatchesOldReads(_ interference: Interference) async throws {
        let fixture = try await Self.makeFixture(seed: 0x5EED_0002)
        let old = try await Self.run(fixture, legacy: Self.allReads, interference: interference, pass: Self.drain)
        let new = try await Self.run(fixture, legacy: [], interference: interference, pass: Self.drain)
        Self.expectSame(old.snapshot, new.snapshot, "all reads")
    }

    @Test("Every reused orbit, timeline, journey and heal answer equals the old read at the same point",
          arguments: [Interference.none, .writes, .writesAndFailure])
    func reusedAnswersMatchOldReadsInPlace(_ interference: Interference) async throws {
        let fixture = try await Self.makeFixture(seed: 0x5EED_0003)
        let reads: [TripClassifier.ReusedRead] = [.orbitEvidence, .journeyCopies, .healScan, .timeline]
        let checks = StoreReadReuse.Counter()
        for pass in [Self.rebuild, Self.drain] {
            _ = try await Self.run(fixture, legacy: [], interference: interference, pass: pass, crossCheck: checks)
        }
        for read in reads {
            #expect(checks[read] > 0, "\(read) never checked")
            #expect(checks.mismatches(read) == 0, "\(read) differed from the old read")
        }
    }

    @Test("The orbit prime reads its evidence again after any change it reads, and only then")
    func orbitEvidenceSkipFollowsChanges() async throws {
        let fixture = try await Self.makeFixture(seed: 0x5EED_0003)
        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: fixture.url))
        let classifier = TripClassifier(modelContainer: container)
        let writer = ModelContext(container)
        let counter = StoreReadReuse.Counter()
        func prime() async throws -> (orbits: [String: [HomeOrbit.OrbitDisc]], reused: Int) {
            let before = counter[.orbitEvidence]
            let orbits = await StoreReadReuse.TestHook.$counter.withValue(counter) {
                await classifier.primedOrbitsForTesting()
            }
            let legacy = await StoreReadReuse.TestHook.$legacy.withValue(Self.allReads) {
                await classifier.primedOrbitsForTesting()
            }
            #expect(orbits == legacy)
            return (orbits, counter[.orbitEvidence] - before)
        }
        _ = try await prime()
        #expect(try await prime().reused == 1)
        let home = try #require(try writer.fetch(FetchDescriptor<Stay>(
            sortBy: [SortDescriptor(\.startTime)])).first { $0.centroidLatitude == 0 })
        // A column the prime doesn't read: still skipped.
        home.locality = "Elsewhere"
        try writer.save()
        _ = await classifier.primedOrbitsForTesting()
        #expect(try await prime().reused == 1)
        // Each input it reads: read again.
        let changes: [(String, () -> Void)] = [
            ("latitude", { home.centroidLatitude += 0.001 }),
            ("source", { home.source = .photoImport }),
            ("airport", { home.isAirport.toggle() }),
            ("end", { home.endTime += 60 }),
            ("pings", { home.pingIDsString = UUID().uuidString }),
            ("override", { writer.insert(HomeAreaOverride(kind: .exclude, centerLatitude: 0.05,
                centerLongitude: 0.05, radiusKm: 1, homeID: nil)) }),
            ("visit", { writer.insert(Visit(stayID: home.id)) }),
            ("ping", { writer.insert(LocationPing(timestamp: Self.base, latitude: 0, longitude: 0,
                horizontalAccuracy: 5, h3IndexRes6: "reuse")) }),
        ]
        for (name, change) in changes {
            _ = await classifier.primedOrbitsForTesting()
            change()
            try writer.save()
            #expect(try await prime().reused == 0, "\(name) must be read again")
        }
    }
}
