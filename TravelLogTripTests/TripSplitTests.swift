//
//  TripSplitTests.swift
//  TravelLogTests
//
//  "Split Trip Here" acts on the tapped Trip row and the tapped Stay row,
//  driven through the same static worker the gated TripDetailView path
//  calls: a row that is gone or moved before the unit runs fails the split.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Trip split", .serialized)
struct TripSplitTests {

    private static let base = Date(timeIntervalSinceReferenceDate: 1_077 * 86_400)
    private func d(_ days: Double) -> Date { Self.base.addingTimeInterval(days * 86_400) }

    private func stay(_ ctx: ModelContext, trip: Trip, day: Double, order: Int) -> Stay {
        let stay = Stay(
            startTime: d(day), endTime: d(day + 1),
            centroidLatitude: 44.3, centroidLongitude: 12.9,
            h3IndexRes6: "861ea3857ffffff", pingCount: 4,
            distanceFromHomeKm: 250, pingIDs: [])
        stay.category = .destination
        stay.orderInTrip = order
        stay.trip = trip
        ctx.insert(stay)
        return stay
    }

    private func completeTrip(_ day: Double, _ endDay: Double) -> Trip {
        let trip = Trip(startDate: d(day))
        trip.endDate = d(endDay)
        trip.isComplete = true
        return trip
    }

    @Test("a split whose tapped trip row is gone reports failure and splits nothing")
    func goneTappedRowFailsTheSplit() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let tapped = completeTrip(0, 4)
        let other = completeTrip(10, 14)
        ctx.insert(tapped)
        ctx.insert(other)
        _ = stay(ctx, trip: tapped, day: 0, order: 0)
        let b = stay(ctx, trip: tapped, day: 2, order: 1)
        let otherStayRows = [
            stay(ctx, trip: other, day: 10, order: 0), stay(ctx, trip: other, day: 12, order: 1),
        ].map(\.persistentModelID)
        try ctx.save()
        let tripID = tapped.id
        let tappedRow = tapped.persistentModelID
        let splitStayID = b.id
        let splitStayRow = b.persistentModelID
        // A unit ahead of the split in the gate removed the tapped row.
        ctx.delete(tapped)
        try ctx.save()

        #expect(!TripDetailView.applySplit(
            tripID: tripID, tripIdentifier: tappedRow,
            splitStayID: splitStayID, splitStayIdentifier: splitStayRow, in: ctx))

        let fresh = ModelContext(container)
        let trips = try fresh.fetch(FetchDescriptor<Trip>())
        #expect(trips.map(\.persistentModelID) == [other.persistentModelID])
        #expect(trips.first?.orderedStays.map(\.persistentModelID) == otherStayRows)
        #expect(trips.first?.userEdited == false)
    }

    @Test("a split whose tapped stay left the trip reports failure")
    func movedTappedStayFailsTheSplit() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let trip = completeTrip(0, 6)
        let elsewhere = completeTrip(10, 12)
        ctx.insert(trip)
        ctx.insert(elsewhere)
        let a = stay(ctx, trip: trip, day: 0, order: 0)
        let tappedStay = stay(ctx, trip: trip, day: 2, order: 1)
        let c = stay(ctx, trip: trip, day: 4, order: 3)
        try ctx.save()
        // Before the unit ran, the tapped stay row was moved to another trip.
        tappedStay.trip = elsewhere
        tappedStay.orderInTrip = 0
        try ctx.save()
        let tripRow = trip.persistentModelID
        let remaining = [a, c].map(\.persistentModelID)

        #expect(!TripDetailView.applySplit(
            tripID: trip.id, tripIdentifier: tripRow,
            splitStayID: tappedStay.id, splitStayIdentifier: tappedStay.persistentModelID, in: ctx))

        let fresh = ModelContext(container)
        #expect(try fresh.fetch(FetchDescriptor<Trip>()).count == 2)
        let freshTrip = try #require(try fresh.fetch(FetchDescriptor<Trip>()).first { $0.persistentModelID == tripRow })
        #expect(freshTrip.orderedStays.map(\.persistentModelID) == remaining)
        #expect(!freshTrip.userEdited)
    }

    @Test("a split is the user's own edit: both halves are edited and neither carries a temporary home's mark")
    func splitClearsATemporaryHomesMark() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let trip = completeTrip(0, 6)
        trip.userEdited = true
        trip.keptByTemporaryHome = true
        ctx.insert(trip)
        _ = stay(ctx, trip: trip, day: 0, order: 0)
        let b = stay(ctx, trip: trip, day: 2, order: 1)
        _ = stay(ctx, trip: trip, day: 4, order: 2)
        try ctx.save()

        #expect(TripDetailView.applySplit(
            tripID: trip.id, tripIdentifier: trip.persistentModelID,
            splitStayID: b.id, splitStayIdentifier: b.persistentModelID, in: ctx))

        let halves = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        #expect(halves.count == 2)
        for half in halves {
            #expect(half.userEdited)
            #expect(!half.keptByTemporaryHome)
        }
    }
    @Test("a manual split copies all hidden choices with fresh identities and keeps the originals")
    func splitPreservesHiddenChoices() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let trip = completeTrip(0, 6)
        ctx.insert(trip)
        _ = stay(ctx, trip: trip, day: 0, order: 0)
        let tail = stay(ctx, trip: trip, day: 2, order: 1)
        let hidden = HiddenPhoto(localIdentifier: "hidden-local", tripID: trip.id)
        hidden.cloudIdentifier = "hidden-cloud"
        hidden.hiddenAt = d(-2)
        let localOnly = HiddenPhoto(localIdentifier: "local-only", tripID: trip.id)
        localOnly.hiddenAt = d(-1)
        ctx.insert(hidden)
        ctx.insert(localOnly)
        ctx.insert(PinnedPhoto(localIdentifier: "pin", tripID: trip.id))
        try ctx.save()
        let originalID = trip.id
        let originalRowIDs = Set([hidden.id, localOnly.id])

        #expect(TripDetailView.applySplit(
            tripID: originalID, tripIdentifier: trip.persistentModelID,
            splitStayID: tail.id, splitStayIdentifier: tail.persistentModelID, in: ctx))
        let fresh = ModelContext(container)
        let newTrip = try #require(try fresh.fetch(FetchDescriptor<Trip>()).first { $0.id != originalID })
        let rows = try fresh.fetch(FetchDescriptor<HiddenPhoto>())
        let originals = rows.filter { $0.tripID == originalID }
        let copies = rows.filter { $0.tripID == newTrip.id }
        #expect(Set(originals.map(\.id)) == originalRowIDs)
        #expect(copies.count == 2)
        #expect(Set(copies.map(\.id)).isDisjoint(with: originalRowIDs))
        #expect(copies.first { $0.localIdentifier == "hidden-local" }?.cloudIdentifier == "hidden-cloud")
        #expect(copies.first { $0.localIdentifier == "hidden-local" }?.hiddenAt == d(-2))
        #expect(copies.first { $0.localIdentifier == "local-only" }?.cloudIdentifier == nil)
        #expect(copies.first { $0.localIdentifier == "local-only" }?.hiddenAt == d(-1))
        #expect(try fresh.fetch(FetchDescriptor<PinnedPhoto>()).map(\.tripID) == [originalID])
    }

    #if DEBUG
    @Test("a failed split annotation read or save leaves stays and hidden choices in place",
          arguments: [TripDetailView.EditFault.splitHiddenRead, .splitSave])
    func splitHiddenFailureIsAtomic(fault: TripDetailView.EditFault) throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let trip = completeTrip(0, 6)
        let unrelated = completeTrip(10, 12)
        ctx.insert(trip)
        ctx.insert(unrelated)
        let first = stay(ctx, trip: trip, day: 0, order: 0)
        let tail = stay(ctx, trip: trip, day: 2, order: 1)
        let hidden = HiddenPhoto(localIdentifier: "hidden", tripID: trip.id)
        ctx.insert(hidden)
        try ctx.save()
        let originalID = trip.id
        let hiddenID = hidden.id
        let unrelatedID = unrelated.id
        unrelated.customName = "Earlier edit"

        TripDetailView.$editFaultForTesting.withValue(fault) {
            #expect(!TripDetailView.applySplit(
                tripID: originalID, tripIdentifier: trip.persistentModelID,
                splitStayID: tail.id, splitStayIdentifier: tail.persistentModelID, in: ctx))
        }
        let fresh = ModelContext(container)
        let trips = try fresh.fetch(FetchDescriptor<Trip>())
        #expect(trips.count == 2)
        let original = try #require(trips.first { $0.id == originalID })
        #expect(original.orderedStays.map(\.id) == [first, tail].map(\.id))
        #expect(original.endDate == d(6))
        #expect(!original.userEdited)
        #expect(trips.first { $0.id == unrelatedID }?.customName == "Earlier edit")
        #expect(try fresh.fetch(FetchDescriptor<HiddenPhoto>()).map(\.id) == [hiddenID])
        #expect(!ctx.hasChanges)
    }
    #endif

}
