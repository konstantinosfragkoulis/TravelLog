//
//  RecoveryTwinMembershipTests.swift
//  TravelLogTests
//
//  A removed trip that came back is back whole only when no recorded stay
//  is still unassigned: the whole-trip predicate the Removed Trips settle,
//  the rescue and Restore read.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct RecoveryTwinMembershipTests {

    private static let base = Date(timeIntervalSinceReferenceDate: 830_000_000)
    private static let away = (lat: 44.3, lon: 13.4)

    private func at(hours: Double) -> Date {
        Self.base.addingTimeInterval(hours * 3_600)
    }

    private func makeStay(_ ctx: ModelContext, hours: Double) -> Stay {
        let stay = Stay(
            startTime: at(hours: hours), endTime: at(hours: hours + 2),
            centroidLatitude: Self.away.lat, centroidLongitude: Self.away.lon,
            h3IndexRes6: "A", pingCount: 2, distanceFromHomeKm: 40, pingIDs: [])
        stay.category = .destination
        ctx.insert(stay)
        return stay
    }

    private func makeTrip(_ ctx: ModelContext, id: UUID, holding stays: [Stay]) -> Trip {
        let trip = Trip(startDate: stays.map(\.startTime).min() ?? at(hours: 0))
        trip.id = id
        trip.endDate = stays.map(\.endTime).max()
        trip.isComplete = true
        ctx.insert(trip)
        for (order, stay) in stays.enumerated() {
            stay.trip = trip
            stay.orderInTrip = order
        }
        return trip
    }

    private func record(_ id: UUID, stays: [Stay]) -> DissolvedTripRecord {
        DissolvedTripRecord(
            id: id, dissolvedAt: at(hours: 30), displayName: "Away",
            startDate: at(hours: 0), endDate: at(hours: 12), isComplete: true,
            destinationSummary: "Away", countryCodes: "", classifiedByAI: false,
            aiGeneratedTitle: nil, aiGeneratedSummary: nil, summarySourceRaw: nil,
            sourceRaw: DataSource.liveSLC.rawValue, customName: nil, userEdited: false,
            stays: stays.enumerated().map {
                .init(id: $0.element.id, categoryRaw: "destination", orderInTrip: $0.offset)
            })
    }

    @Test("one populated row with a recorded stay still unassigned is not back whole")
    func singleRowWithOutstandingStayIsNotWhole() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let tripID = UUID()
        let a = makeStay(ctx, hours: 0)
        let c = makeStay(ctx, hours: 8)
        let parked = record(tripID, stays: [a, c])
        let row = makeTrip(ctx, id: tripID, holding: [a])
        try ctx.save()
        #expect(!TripClassifier.returnedTripIsWhole(parked, rows: [row], stays: [a, c]))
        c.trip = row
        #expect(TripClassifier.returnedTripIsWhole(parked, rows: [row], stays: [a, c]))
        // A stayless row is never the trip back (a detached copy: the id is taken).
        let stayless = Trip(startDate: at(hours: 0))
        stayless.id = tripID
        stayless.isComplete = true
        #expect(!TripClassifier.returnedTripIsWhole(parked, rows: [stayless], stays: [a, c]))
    }
}
