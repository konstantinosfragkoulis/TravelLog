//
//  AirborneInMemoryParityTests.swift
//  TravelLogTests
//
//  Stats picks the fixes in the air from the stays it already read
//  (`HexVisibility.airborneStayIDs(in:allStays:)`), and a clean context
//  reads all flight windows in one scan, instead of reading each flight
//  window. All must name the same stays: overlapping and merged
//  windows, stays straddling windows, long stays, equal starts, departures,
//  no flights at all. Seeded fictional timelines at round coordinates; the
//  airport points are real ones from `airports.json`.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct AirborneInMemoryParityTests {

    private static let base = Date(timeIntervalSince1970: 1_750_000_000)
    /// Real airport points, then fictional round places.
    private static let points: [(lat: Double, lon: Double)] = [
        (44.02002, 12.6122), (55.6179, 12.656), (44.5354, 11.2887), (59.64849, 17.92883),
        (48.0, 13.0), (51.0, 13.0), (59.0, 18.0), (45.0, 12.0), (40.0, 20.0), (0.0, 179.9), (0.0, -179.9),
    ]

    private static func both(_ container: ModelContainer) throws -> (read: Set<UUID>, inMemory: Set<UUID>) {
        let read = try HexVisibility.airborneStayIDs(in: ModelContext(container))
        // An unsaved trip touches no stay read but keeps the per-window reads.
        let windowed = ModelContext(container)
        windowed.insert(Trip(startDate: base))
        #expect(windowed.hasChanges)
        #expect(try HexVisibility.airborneStayIDs(in: windowed) == read)
        let context = ModelContext(container)
        let all = try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate {
            $0.categoryRaw == "home" || $0.categoryRaw == "routine" || $0.categoryRaw == "destination"
        })) + context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.categoryRaw == "transit" }))
            + context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.categoryRaw == "unclassified" }))
        #expect(all.count == (try context.fetchCount(FetchDescriptor<Stay>())))
        return (read, try HexVisibility.airborneStayIDs(in: context, allStays: all))
    }

    @Test("no stays, and stays without a flight: nothing in the air either way")
    func empty() throws {
        let container = try TestSupport.makeInMemoryContainer()
        var result = try Self.both(container)
        #expect(result.read.isEmpty && result.inMemory.isEmpty)
        let context = ModelContext(container)
        let stay = Stay(startTime: Self.base, endTime: Self.base.addingTimeInterval(3_600),
                        centroidLatitude: 40, centroidLongitude: 20, h3IndexRes6: "", pingCount: 2,
                        distanceFromHomeKm: 0, pingIDs: [])
        stay.category = .transit
        context.insert(stay)
        try context.save()
        result = try Self.both(container)
        #expect(result.read.isEmpty && result.inMemory.isEmpty)
    }

    @Test("seeded timelines: the in-memory pick and the one-scan read equal the per-window reads")
    func seededTimelines() throws {
        var nonEmpty = 0
        let rounds = TestSupport.soak ? 300 : 60
        for seed in 0..<UInt64(rounds) {
            var random = SplitMix64(state: seed &* 7_919 &+ 1)
            let container = try TestSupport.makeInMemoryContainer()
            let context = ModelContext(container)
            let categories: [StayCategory] = [.transit, .transit, .transit, .destination, .home, .routine, .unclassified]
            let count = 5 + Int(random.next() % 60)
            // Flight windows span 10 days: a 120-day history gets separate,
            // touching and merged windows; some starts repeat exactly.
            var starts: [Double] = []
            for _ in 0..<count {
                if !starts.isEmpty, random.next() % 8 == 0 {
                    starts.append(starts[Int(random.next() % UInt64(starts.count))])
                } else {
                    starts.append(Double(random.next() % (120 * 24)) * 3_600)
                }
            }
            for start in starts {
                let point = Self.points[Int(random.next() % UInt64(Self.points.count))]
                // Minutes to three weeks: long stays straddle windows.
                let length = random.next() % 10 == 0 ? Double(random.next() % (21 * 24)) * 3_600
                    : Double(5 + random.next() % 600) * 60
                let stay = Stay(startTime: Self.base.addingTimeInterval(start),
                                endTime: Self.base.addingTimeInterval(start + length),
                                centroidLatitude: point.lat, centroidLongitude: point.lon,
                                h3IndexRes6: "", pingCount: 1 + Int(random.next() % 5),
                                distanceFromHomeKm: 0, pingIDs: [])
                stay.category = categories[Int(random.next() % UInt64(categories.count))]
                stay.isAirport = random.next() % 3 == 0
                if random.next() % 4 == 0 { stay.transitFromPreviousRaw = TransitMode.flight.rawValue }
                context.insert(stay)
                if random.next() % 5 == 0 {
                    context.insert(Visit(arrivalDate: stay.startTime,
                                         departureDate: stay.endTime, stayID: stay.id))
                }
            }
            // Planted flights (as `FlightLegVisibilityTests` lays them out:
            // airport, two fixes in the air, airport) among the random stays,
            // so most timelines have fixes in the air.
            for _ in 0..<(1 + Int(random.next() % 3)) {
                let at = Double(random.next() % (120 * 24)) * 3_600
                let legs: [(point: (lat: Double, lon: Double), from: Double, to: Double, airport: Bool, flight: Bool)] = [
                    (Self.points[0], -3 * 3_600, -10 * 60, true, false),
                    ((48.0, 13.0), 0, 5 * 60, false, true),
                    ((51.0, 13.0), 40 * 60, 45 * 60, false, false),
                    (Self.points[1], 80 * 60, 3 * 3_600, true, false),
                ]
                for leg in legs {
                    let stay = Stay(startTime: Self.base.addingTimeInterval(at + leg.from),
                                    endTime: Self.base.addingTimeInterval(at + leg.to),
                                    centroidLatitude: leg.point.lat, centroidLongitude: leg.point.lon,
                                    h3IndexRes6: "", pingCount: 2, distanceFromHomeKm: 0, pingIDs: [])
                    stay.category = .transit
                    stay.isAirport = leg.airport
                    if leg.flight { stay.transitFromPreviousRaw = TransitMode.flight.rawValue }
                    context.insert(stay)
                }
            }
            try context.save()
            let (read, inMemory) = try Self.both(container)
            #expect(read == inMemory, "seed \(seed)")
            if !read.isEmpty { nonEmpty += 1 }
        }
        // The fixtures do put fixes in the air.
        #expect(nonEmpty > rounds / 4)
    }
}
