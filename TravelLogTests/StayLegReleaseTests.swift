//
//  StayLegReleaseTests.swift
//  TravelLogTests
//
//  Stored leg distances belong to exact geometry: a writer that moves a
//  stay's centroid releases the stay's inbound leg and the next stay's (as
//  TransitInferer reads predecessors), for the transit drain to judge and
//  measure again, once the leg it would measure differs from the stored one
//  by more than 100 m. The user's Not a Flight keeps its distance, as
//  interval moves keep it.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Leg release on centroid moves")
struct StayLegReleaseTests {
    private static let base = Date(timeIntervalSince1970: 1_760_000_000)
    private static let lat = -20.0
    private static let lon = 50.0

    private func at(_ hour: Int, _ minute: Int = 0) -> Date {
        Self.base.addingTimeInterval(TimeInterval(hour * 3_600 + minute * 60))
    }

    private func longitude(metersEast: Double) -> Double {
        Self.lon + metersEast / (111_320 * cos(Self.lat * .pi / 180))
    }

    private func cell(_ metersEast: Double) -> String {
        H3Service.cellIndex(latitude: Self.lat, longitude: longitude(metersEast: metersEast)) ?? ""
    }

    /// The leg the drain measures between two places east of the base.
    private func legKm(_ from: Double, _ to: Double) -> Double {
        TransitInferer.legDistanceKm(
            from: CLLocationCoordinate2D(latitude: Self.lat, longitude: longitude(metersEast: from)),
            to: CLLocationCoordinate2D(latitude: Self.lat, longitude: longitude(metersEast: to)))
    }

    @discardableResult
    private func insertStay(_ context: ModelContext, start: Date, end: Date, metersEast: Double = 0,
                            pings: Int = 0, transit: TransitMode? = .unknown,
                            fromMetersEast: Double? = nil) -> Stay {
        let pingRows = (0..<pings).map { index -> LocationPing in
            let ping = LocationPing(
                timestamp: start.addingTimeInterval(TimeInterval(index * 60)), latitude: Self.lat,
                longitude: longitude(metersEast: metersEast), horizontalAccuracy: 5,
                h3IndexRes6: cell(metersEast))
            ping.isProcessed = true
            context.insert(ping)
            return ping
        }
        let stay = Stay(
            startTime: start, endTime: end, centroidLatitude: Self.lat,
            centroidLongitude: longitude(metersEast: metersEast), h3IndexRes6: cell(metersEast),
            pingCount: pingRows.count, distanceFromHomeKm: .greatestFiniteMagnitude,
            pingIDs: pingRows.map(\.id), source: .liveSLC)
        stay.transitFromPreviousRaw = transit?.rawValue
        stay.distanceFromPreviousKm = fromMetersEast.map { legKm($0, metersEast) }
        context.insert(stay)
        return stay
    }

    private func stay(_ id: UUID, in container: ModelContainer) throws -> Stay {
        try #require(try ModelContext(container).fetch(FetchDescriptor<Stay>(
            predicate: #Predicate { $0.id == id })).first)
    }

    private func released(_ stay: Stay) -> Bool {
        stay.transitFromPreviousRaw == nil && stay.distanceFromPreviousKm == nil
    }

    /// A ping that moves the ongoing stay's centroid 200 m releases its
    /// inbound leg, a flight's and an older build's mode included; the
    /// user's Not a Flight keeps its distance.
    @Test(arguments: [TransitMode.unknown, .flight, .automotive, .notFlight])
    func appendedPingReleasesTheLeg(mode: TransitMode) async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        insertStay(context, start: at(6), end: at(7), metersEast: -20_000, pings: 1, transit: nil)
        let ongoing = insertStay(context, start: at(9), end: at(10), pings: 2, transit: mode,
                                 fromMetersEast: -20_000)
        let stored = try #require(ongoing.distanceFromPreviousKm)
        context.insert(LocationPing(
            timestamp: at(10, 30), latitude: Self.lat, longitude: longitude(metersEast: 600),
            horizontalAccuracy: 5, h3IndexRes6: cell(600)))
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        let saved = try stay(ongoing.id, in: container)
        #expect(saved.pingCount == 3)
        if mode == .notFlight {
            #expect(saved.transitFromPreviousRaw == mode.rawValue)
            #expect(saved.distanceFromPreviousKm == stored)
        } else {
            #expect(released(saved))
        }
    }

    /// The running mean moves with every fix; a leg that moved less than
    /// 100 m moved within the fixes' own accuracy and is kept.
    @Test func smallCentroidMoveKeepsTheLeg() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        insertStay(context, start: at(6), end: at(7), metersEast: -20_000, pings: 1, transit: nil)
        let ongoing = insertStay(context, start: at(9), end: at(10), pings: 2, fromMetersEast: -20_000)
        let stored = try #require(ongoing.distanceFromPreviousKm)
        context.insert(LocationPing(
            timestamp: at(10, 30), latitude: Self.lat, longitude: longitude(metersEast: 120),
            horizontalAccuracy: 5, h3IndexRes6: cell(120)))
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        let saved = try stay(ongoing.id, in: container)
        #expect(saved.pingCount == 3)
        #expect(saved.centroidLongitude != longitude(metersEast: 0))
        #expect(saved.transitFromPreviousRaw == TransitMode.unknown.rawValue)
        #expect(saved.distanceFromPreviousKm == stored)
    }

    /// A Visit that moves a pingless stay to its own coordinate releases the
    /// stay's leg and the next stay's.
    @Test func visitMovingAPinglessStayReleasesBothLegs() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        insertStay(context, start: at(6), end: at(7), metersEast: -10_000, pings: 1, transit: nil)
        let pingless = insertStay(context, start: at(9), end: at(10), fromMetersEast: -10_000)
        let next = insertStay(context, start: at(14), end: at(15), metersEast: 10_000, pings: 1,
                              fromMetersEast: 0)
        context.insert(Visit(
            arrivalDate: at(9), departureDate: at(10), latitude: Self.lat,
            longitude: longitude(metersEast: 500), horizontalAccuracy: 10, receivedAt: at(10)))
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        let moved = try stay(pingless.id, in: container)
        #expect(moved.centroidLongitude == longitude(metersEast: 500))
        #expect(released(moved))
        #expect(released(try stay(next.id, in: container)))
    }

    /// A photo absorbed into a stored stay moves its centroid: the stay's leg
    /// and the next stay's are released in the batch's save; a leg measured
    /// from another stay is not.
    @Test func importedPhotoReleasesTheHostAndNextLegs() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        insertStay(context, start: at(6), end: at(7), metersEast: -10_000, pings: 1, transit: nil)
        let host = insertStay(context, start: at(9), end: at(11), pings: 1, fromMetersEast: -10_000)
        let next = insertStay(context, start: at(14), end: at(15), metersEast: 10_000, pings: 1,
                              fromMetersEast: 0)
        let later = insertStay(context, start: at(20), end: at(21), metersEast: 900_000, pings: 1,
                               transit: .flight, fromMetersEast: 10_000)
        try context.save()
        let recorder = PingRecorder(modelContainer: container)

        let accepted = try await recorder.recordImportedPings([ImportedPingCandidate(
            timestamp: at(10), latitude: Self.lat, longitude: longitude(metersEast: 400),
            horizontalAccuracy: 10)])
        try await recorder.saveImportBatch()

        #expect(accepted == 1)
        let absorbed = try stay(host.id, in: container)
        #expect(absorbed.pingCount == 2)
        #expect(released(absorbed))
        #expect(released(try stay(next.id, in: container)))
        let untouched = try stay(later.id, in: container)
        #expect(untouched.transitFromPreviousRaw == TransitMode.flight.rawValue)
        #expect(untouched.distanceFromPreviousKm == legKm(10_000, 900_000))
    }

    /// The next stay's leg is the moved stay's only when TransitInferer
    /// would measure it from that stay: the latest-ending stay before it.
    /// A stay that starts first after the moved one but follows a longer
    /// overlapping stay keeps its leg.
    @Test func successorIsTheStayMeasuredFromIt() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let moved = insertStay(context, start: at(9), end: at(10), transit: nil)
        insertStay(context, start: at(8), end: at(12), metersEast: 2_000, transit: nil)
        let next = insertStay(context, start: at(13), end: at(14), metersEast: 10_000,
                              fromMetersEast: 2_000)
        try context.save()

        moved.centroidLongitude = longitude(metersEast: 1_500)
        try StayLegs.releaseLegs(aroundMoved: [moved], in: context)

        #expect(next.transitFromPreviousRaw == TransitMode.unknown.rawValue)
        #expect(next.distanceFromPreviousKm == legKm(2_000, 10_000))
    }

    /// Every stay measured from the moved one is released: two stays that
    /// overlap each other both follow it. A stay after them is measured
    /// from one of them and keeps its leg.
    @Test func everyStayMeasuredFromTheMovedOneIsReleased() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let moved = insertStay(context, start: at(9), end: at(10), transit: nil)
        let first = insertStay(context, start: at(13), end: at(16), metersEast: 10_000, fromMetersEast: 0)
        let inner = insertStay(context, start: at(14), end: at(15), metersEast: 12_000, fromMetersEast: 0)
        let later = insertStay(context, start: at(17), end: at(18), metersEast: 20_000,
                               fromMetersEast: 10_000)
        try context.save()

        moved.centroidLongitude = longitude(metersEast: 1_500)
        try StayLegs.releaseLegs(aroundMoved: [moved], in: context)

        #expect(released(first))
        #expect(released(inner))
        #expect(later.distanceFromPreviousKm == legKm(10_000, 20_000))
    }

    /// Of stays ending together, the next stay is measured from the one
    /// with the larger uuidString, as the timeline reads it, however many
    /// share the end: only moving that one releases its leg.
    @Test func equalEndsBreakOnTheLargerUUID() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let offsets: [Double] = [1_000, 2_000, 3_000, 4_000, 5_000, 6_000]
        let tied = offsets.map { insertStay(context, start: at(10), end: at(12), metersEast: $0, transit: nil) }
        let winner = try #require(tied.indices.max { tied[$0].id.uuidString < tied[$1].id.uuidString })
        let next = insertStay(context, start: at(13), end: at(14), metersEast: 20_000,
                              fromMetersEast: offsets[winner])
        try context.save()
        let stored = next.distanceFromPreviousKm

        for index in tied.indices {
            tied[index].centroidLongitude = longitude(metersEast: offsets[index] + 1_500)
            try StayLegs.releaseLegs(aroundMoved: [tied[index]], in: context)
            #expect(released(next) == (index == winner))
            tied[index].centroidLongitude = longitude(metersEast: offsets[index])
            next.transitFromPreviousRaw = TransitMode.unknown.rawValue
            next.distanceFromPreviousKm = stored
        }
    }
}
