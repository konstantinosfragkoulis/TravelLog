//
//  HomePlaceWindowTests.swift
//  TravelLogTests
//
//  `TripTitleStore.homePlaceNames` finds the home stays inside a trip's
//  padded window by binary search over the time-sorted index. Its names
//  must be the ones the full scan of every home stay gave, for windows
//  before, across, between and after the stays, with shared times and
//  names that are sometimes and sometimes not tied to a country.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct HomePlaceWindowTests {

    /// `homePlaceNames` for stays only (no Home or temporary home rows), by
    /// scanning every stay of the snapshot as before the window search.
    private static func scanned(
        _ snapshot: TripTitleStore.HomePlaceIndex.Snapshot, tripStart: Date, tripEnd: Date
    ) -> Set<String> {
        let padding = TimeInterval(TripTitleStore.homeEraPaddingDays) * 86_400
        let lower = tripStart.addingTimeInterval(-padding)
        let upper = tripEnd.addingTimeInterval(padding)
        var names = Set<String>()
        var countries: [String: Set<String>] = [:]
        var anywhere = Set<String>()
        for stay in snapshot.stays where stay.time >= lower && stay.time <= upper {
            names.insert(stay.name)
            if let code = TripTitleStore.homeCountryCode(stay.iso) {
                countries[stay.name, default: []].insert(code)
            } else {
                anywhere.insert(stay.name)
            }
        }
        names.remove("")
        for (name, codes) in countries where !name.isEmpty && !anywhere.contains(name) {
            for code in codes { names.insert(TripTitleStore.homePlaceCountryEntry(name: name, isoCountryCode: code)) }
        }
        return names
    }

    @Test("the window search names what a scan of every home stay named")
    func windowSearchMatchesScan() throws {
        let ctx = ModelContext(try TestSupport.makeInMemoryContainer())
        var rng = SplitMix64(state: 0x40_3E)
        let day: TimeInterval = 86_400
        let base: TimeInterval = 700_000_000
        let towns = ["Placeville", "Port Elara", "Mirrow", "Calden", "Ostrava Nova"]
        let codes: [String?] = ["FD", "fd ", nil, "ZZ", "QX", ""]
        for index in 0..<600 {
            // Clusters of home stays with gaps of a year and more, many on shared days.
            let cluster = Double(index / 100) * 400
            let start = Date(timeIntervalSinceReferenceDate: base + (cluster + Double(rng.next() % 60)) * day)
            let stay = Stay(
                startTime: start, endTime: start.addingTimeInterval(8 * 3600),
                centroidLatitude: 40, centroidLongitude: 20, h3IndexRes6: "H",
                pingCount: 1, distanceFromHomeKm: 0, pingIDs: [])
            stay.category = .home
            stay.locality = towns[Int(rng.next() % UInt64(towns.count))]
            stay.isoCountryCode = codes[Int(rng.next() % UInt64(codes.count))]
            ctx.insert(stay)
        }
        try ctx.save()
        TripTitleStore.invalidateHomePlaceIndex()
        let snapshot = try TripTitleStore.HomePlaceIndex.uncached(for: ctx)
        #expect(zip(snapshot.stays, snapshot.stays.dropFirst()).allSatisfy { $0.time <= $1.time })
        var nonEmpty = 0
        for startDay in stride(from: -400.0, through: 2_800, by: 37) {
            for length in [0.0, 0.5, 3, 20, 200, 900] {
                let tripStart = Date(timeIntervalSinceReferenceDate: base + startDay * day)
                let tripEnd = tripStart.addingTimeInterval(length * day)
                let names = try TripTitleStore.HomePlaceIndex.$pinned.withValue(snapshot) {
                    try TripTitleStore.homePlaceNames(tripStart: tripStart, tripEnd: tripEnd, in: ctx)
                }
                #expect(names == Self.scanned(snapshot, tripStart: tripStart, tripEnd: tripEnd),
                        "start day \(startDay), length \(length)")
                if !names.isEmpty { nonEmpty += 1 }
            }
        }
        #expect(nonEmpty > 100)
        // A trip ending before it starts, exactly on a stay's padded edge.
        let edge = try #require(snapshot.stays.first).time
            .addingTimeInterval(TimeInterval(TripTitleStore.homeEraPaddingDays) * day)
        let names = try TripTitleStore.HomePlaceIndex.$pinned.withValue(snapshot) {
            try TripTitleStore.homePlaceNames(tripStart: edge, tripEnd: edge.addingTimeInterval(-day), in: ctx)
        }
        #expect(names == Self.scanned(snapshot, tripStart: edge, tripEnd: edge.addingTimeInterval(-day)))
    }
}
