//
//  PingMembershipReuseTests.swift
//  TravelLogDataTests
//
//  The import-ping orphan sweep keeps every stay's member pings between
//  sweeps and reads only the stays the change log lists since
//  (`StoreReadReuse.Read.pingMemberships`). Each case runs the same sweeps
//  over copies of one stored fixture, once reading every stay as before and
//  once with the kept memberships, while another context changes memberships
//  between sweeps, and compares what each sweep re-adopted.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct PingMembershipReuseTests {
    nonisolated static let base = Date(timeIntervalSince1970: 1_704_067_200)

    struct Fixture: Sendable {
        let url: URL
        let stayIDs: [UUID]
        let orphanIDs: [UUID]
    }

    /// Forty stays with three processed photo pings each, and ten processed
    /// photo pings no stay holds. Coordinates are round and fictional.
    static func makeFixture() throws -> Fixture {
        let url = TestSupport.temporaryStoreURL()
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)
        func ping(_ minute: Double) -> LocationPing {
            let ping = LocationPing(timestamp: base.addingTimeInterval(minute * 60), latitude: 1, longitude: 1,
                                    horizontalAccuracy: 10, h3IndexRes6: "orphans", source: .photoImport)
            ping.isProcessed = true
            context.insert(ping)
            return ping
        }
        var stayIDs: [UUID] = []
        for index in 0..<40 {
            let pings = (0..<3).map { ping(Double(index * 100 + $0)) }
            let start = base.addingTimeInterval(Double(index) * 3600)
            let stay = Stay(startTime: start, endTime: start.addingTimeInterval(1800), centroidLatitude: 1,
                            centroidLongitude: 1, h3IndexRes6: "orphans", pingCount: 3, distanceFromHomeKm: 0,
                            pingIDs: pings.map(\.id), source: .photoImport)
            context.insert(stay)
            stayIDs.append(stay.id)
        }
        let orphans = (0..<10).map { ping(Double(10_000 + $0)) }
        try context.save()
        return Fixture(url: url, stayIDs: stayIDs, orphanIDs: orphans.map(\.id))
    }

    /// Another context's commit before sweep `step`.
    nonisolated static func change(_ step: Int, fixture: Fixture, container: ModelContainer) throws {
        let context = ModelContext(container)
        func stay(_ index: Int) throws -> Stay? {
            let id = fixture.stayIDs[index]
            return try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.id == id })).first
        }
        switch step {
        case 1:
            // A member dropped, a stay gone, a column the sweep doesn't read.
            if let s = try stay(3) { s.pingIDs = Array(s.pingIDs.dropFirst()) }
            if let s = try stay(7) { context.delete(s) }
            try stay(9)?.category = .transit
        case 2:
            // Orphans taken in by a new stay and an existing one.
            let start = base.addingTimeInterval(-3600)
            context.insert(Stay(startTime: start, endTime: start.addingTimeInterval(600), centroidLatitude: 1,
                                centroidLongitude: 1, h3IndexRes6: "orphans", pingCount: 2, distanceFromHomeKm: 0,
                                pingIDs: Array(fixture.orphanIDs.prefix(2)), source: .photoImport))
            if let s = try stay(11) { s.pingIDs += [fixture.orphanIDs[2]] }
        case 3:
            break
        default:
            for index in 20..<40 { if let s = try stay(index) { s.pingIDs = [] } }
        }
        if context.hasChanges { try context.save() }
    }

    /// Runs the sweeps on a copy of the fixture; each step's re-adopted pings
    /// and first-sighting map.
    static func sweeps(_ fixture: Fixture, legacy: Set<StoreReadReuse.Read>,
                       counter: StoreReadReuse.Counter,
                       crossCheck: StoreReadReuse.Counter? = nil) async throws -> [String] {
        let url = TestSupport.temporaryStoreURL()
        try TestSupport.copyStoreFamily(from: fixture.url, to: url)
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let suite = "PingMembershipReuse-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var lines: [String] = []
        for step in 0..<5 {
            try change(step, fixture: fixture, container: container)
            let completed = await StoreReadReuse.TestHook.$legacy.withValue(legacy) {
                await StoreReadReuse.TestHook.$counter.withValue(counter) {
                    await StoreReadReuse.TestHook.$crossCheck.withValue(crossCheck) {
                        await PhotoImportPingDeduplicator.readoptOrphanImportPings(
                            modelContainer: container, now: base.addingTimeInterval(Double(step) * 3600 * 1.5),
                            defaults: defaults, importActivityProbe: { false })
                    }
                }
            }
            let readopted = try ModelContext(container).fetch(FetchDescriptor<LocationPing>())
                .filter { !$0.isProcessed }.map(\.id.uuidString).sorted()
            let observed = (defaults.dictionary(forKey: PhotoImportPingDeduplicator.orphanPingFirstObservedKey)
                as? [String: Double]) ?? [:]
            lines.append("step \(step) completed=\(completed) readopted=\(readopted) observed=\(observed.sorted { $0.key < $1.key })")
        }
        return lines
    }

    @Test("The orphan sweep re-adopts the same pings with kept memberships as with every stay read")
    func keptMembershipsMatchFullReads() async throws {
        let fixture = try Self.makeFixture()
        let legacyCounter = StoreReadReuse.Counter()
        let old = try await Self.sweeps(fixture, legacy: [.pingMemberships], counter: legacyCounter)
        let counter = StoreReadReuse.Counter()
        let checks = StoreReadReuse.Counter()
        let new = try await Self.sweeps(fixture, legacy: [], counter: counter, crossCheck: checks)
        #expect(old == new)
        // Each kept answer also equals a full read at the same point.
        #expect(checks[.pingMemberships] == 4)
        #expect(checks.mismatches(.pingMemberships) == 0)
        #expect(legacyCounter[.pingMemberships] == 0)
        // Every sweep after the first reads only the changed stays.
        #expect(counter[.pingMemberships] == 4)
        // The sweeps did re-adopt: the comparison is not vacuous.
        #expect(old.last?.contains("readopted=[]") == false)
    }
}
