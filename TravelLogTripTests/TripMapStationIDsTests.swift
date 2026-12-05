//
//  TripMapStationIDsTests.swift
//  TravelLogTripTests
//
//  The trip page's timeline marks the rows that are map stations through
//  `mapStationIDs`, which skips the captions `mapStations` formats. Both
//  must pick the same stays in the same order. Fictional stops only.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct TripMapStationIDsTests {

    @Test("the station ids are the stations' ids, in route order")
    func idsMatchStations() throws {
        let ctx = ModelContext(try TestSupport.makeInMemoryContainer())
        var rng = SplitMix64(state: 0x57A7)
        let categories: [StayCategory] = [.destination, .transit, .unclassified, .home]
        for count in [0, 1, 2, 5, 12, 40] {
            var stays: [Stay] = []
            for index in 0..<count {
                let start = Date(timeIntervalSinceReferenceDate: 800_000_000 + Double(index) * 20_000)
                let stay = Stay(
                    startTime: start, endTime: start.addingTimeInterval(Double(rng.next() % 200_000)),
                    centroidLatitude: 40 + Double(index), centroidLongitude: 20, h3IndexRes6: "H",
                    pingCount: 1, distanceFromHomeKm: 0, pingIDs: [])
                stay.category = categories[Int(rng.next() % UInt64(categories.count))]
                stay.isAirport = rng.next() % 4 == 0
                if rng.next() % 3 == 0 { stay.transitMode = .flight }
                ctx.insert(stay)
                stays.append(stay)
            }
            #expect(TripDetailView.mapStationIDs(stays) == TripDetailView.mapStations(stays).map(\.id))
        }
    }
}
