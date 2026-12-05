//
//  TravelDaysGroupedSpansTests.swift
//  TravelLogTripTests
//
//  Stats builds each trip's span from the stays it already read
//  (`TravelDays.spans(trips:allStays:)`) instead of loading `Trip.stays`
//  per trip. The spans must be the ones `Trip.stays` gives: equal-instant
//  boundaries break on the UUID, stays of a missing trip and trips without
//  stays included. Fictional stays at round coordinates.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct TravelDaysGroupedSpansTests {

    private static func date(_ hours: Double) -> Date {
        Date(timeIntervalSince1970: 1_750_000_000 + hours * 3_600)
    }

    private static func stay(
        _ context: ModelContext, _ start: Double, _ end: Double, zone: String?, category: String,
        trip: Trip?, id: UUID = UUID()
    ) {
        let stay = Stay(startTime: date(start), endTime: date(end),
                        centroidLatitude: 40, centroidLongitude: 20,
                        h3IndexRes6: "", pingCount: 1, distanceFromHomeKm: 100,
                        pingIDs: [], timeZoneIdentifier: zone)
        stay.id = id
        stay.categoryRaw = category
        context.insert(stay)
        stay.trip = trip
    }

    private static func assertSameSpans(_ container: ModelContainer) throws {
        // As Stats reads them: the three category fetches, then the trips.
        let context = ModelContext(container)
        let all = try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate {
            $0.categoryRaw == "home" || $0.categoryRaw == "routine" || $0.categoryRaw == "destination"
        })) + context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.categoryRaw == "transit" }))
            + context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.categoryRaw == "unclassified" }))
        #expect(all.count == (try context.fetchCount(FetchDescriptor<Stay>())))
        let trips = try context.fetch(FetchDescriptor<Trip>())
        let grouped = TravelDays.spans(trips: trips, allStays: all, checkCancellation: {})
        // The reference: each trip's own `Trip.stays`, in a fresh context.
        let fresh = ModelContext(container)
        let reference = TravelDays.spans(trips: try fresh.fetch(FetchDescriptor<Trip>()), checkCancellation: {})
        #expect(grouped.count == reference.count)
        for (a, b) in zip(grouped, reference) {
            #expect(a.start == b.start)
            #expect(a.end == b.end)
            #expect(a.firstZone == b.firstZone)
            #expect(a.lastZone == b.lastZone)
        }
    }

    @Test("grouped spans equal Trip.stays spans: ties on the instant, every category, empty and orphaned")
    func groupedMatchesTripStays() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let low = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let high = UUID(uuidString: "F0000000-0000-4000-8000-000000000001")!
        let mid = UUID(uuidString: "9FFFFFFF-0000-4000-8000-000000000001")!
        let a = Trip(startDate: Self.date(0))
        a.endDate = Self.date(48)
        context.insert(a)
        // Two stays start and end at the same instants: the smaller UUID is
        // both first and last, whatever the insertion order.
        Self.stay(context, 0, 48, zone: "Europe/Athens", category: "destination", trip: a, id: high)
        Self.stay(context, 0, 48, zone: "Asia/Tokyo", category: "transit", trip: a, id: mid)
        Self.stay(context, 0, 48, zone: "America/Lima", category: "unclassified", trip: a, id: low)
        Self.stay(context, 10, 20, zone: nil, category: "home", trip: a)
        let b = Trip(startDate: Self.date(100))
        context.insert(b)
        Self.stay(context, 100, 101, zone: nil, category: "routine", trip: b)
        Self.stay(context, 102, 130, zone: "Pacific/Auckland", category: "destination", trip: b)
        Self.stay(context, 90, 100, zone: "Europe/London", category: "transit", trip: b)
        // A trip without stays, and stays of no trip.
        let empty = Trip(startDate: Self.date(200))
        context.insert(empty)
        Self.stay(context, 300, 301, zone: "UTC", category: "destination", trip: nil)
        try context.save()
        try Self.assertSameSpans(container)

        // A stay whose trip is gone keeps its reference: it joins no trip.
        let orphanTrip = Trip(startDate: Self.date(400))
        context.insert(orphanTrip)
        Self.stay(context, 400, 401, zone: "UTC", category: "destination", trip: orphanTrip)
        try context.save()
        context.delete(orphanTrip)
        try context.save()
        try Self.assertSameSpans(container)
    }

    @Test("Stats keeps Trip.stays when a stay has a category none of its reads covers")
    func unknownCategoryFallsBack() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let trip = Trip(startDate: Self.date(0))
        trip.endDate = Self.date(30)
        trip.isComplete = true
        context.insert(trip)
        // The trip's first stay carries a category no category read returns.
        Self.stay(context, 0, 5, zone: "Pacific/Kiritimati", category: "legacy", trip: trip)
        Self.stay(context, 6, 30, zone: "Pacific/Pago_Pago", category: "destination", trip: trip)
        try context.save()
        let projected = try StatsAggregator.compute(container: container, now: Self.date(1_000))
        // The reference spans read Trip.stays, which holds the legacy stay.
        let reference = TravelDays.spans(
            trips: try ModelContext(container).fetch(FetchDescriptor<Trip>()), checkCancellation: {})
        #expect(reference.first?.firstZone == "Pacific/Kiritimati")
        let days = TravelDays.labels(spans: reference, now: Self.date(1_000), fallbackZone: .current,
                                     checkCancellation: {})
        #expect(projected.travelDaysTotal == days.count)
    }
}
