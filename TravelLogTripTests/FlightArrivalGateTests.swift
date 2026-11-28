//
//  FlightArrivalGateTests.swift
//  TravelLogTripTests
//
//  The trip gate's airport neutrality: being at an airport says nothing of
//  how far the user went, but an airport a recorded flight landed at is the
//  far end of that flight and counts with its distance. Pinned through the
//  open-tail fast path, where it decides whether a trip opens on landing.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor @Suite(IsolatedLineageDefaults())
struct FlightArrivalGateTests {

    private static let home = (lat: 44.3, lon: 12.9)
    /// Just outside the home's 1 km disc: an errand's distance, never a trip.
    private static let nearHome = (lat: 44.315, lon: 12.9)
    /// Real airport points (`airports.json`): the departure, then the arrival.
    private static let departure = (lat: 44.02002, lon: 12.6122)
    private static let arrival = (lat: 55.6179, lon: 12.656)

    private enum Landing {
        /// The arrival airport holds the flight (no fix in the air).
        case flightHeldByArrival
        /// A fix on the climb holds the flight; the arrival comes after it.
        case flightHeldByWaypoint
        /// No recorded flight: someone met at a far airport by car, or bad data.
        case noFlight
    }

    @discardableResult
    private func stay(
        _ ctx: ModelContext, at point: (lat: Double, lon: Double),
        from start: TimeInterval, to end: TimeInterval,
        airport: Bool = false, flight: Bool = false, pings: [LocationPing] = []
    ) -> Stay {
        let row = Stay(
            startTime: .now.addingTimeInterval(start), endTime: .now.addingTimeInterval(end),
            centroidLatitude: point.lat, centroidLongitude: point.lon,
            h3IndexRes6: H3Service.cellIndex(latitude: point.lat, longitude: point.lon) ?? "cell",
            pingCount: max(2, pings.count), distanceFromHomeKm: 0, pingIDs: pings.map(\.id))
        row.category = .transit
        row.isAirport = airport
        if flight { row.transitFromPreviousRaw = TransitMode.flight.rawValue }
        ctx.insert(row)
        return row
    }

    /// An errand near home, the departure airport, then a fresh landing with a
    /// corroborated live witness: the open tail the fast path judges.
    private func classifier(landing: Landing) async throws -> TripClassifier {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        ctx.insert(Home(label: "Home", latitude: Self.home.lat, longitude: Self.home.lon,
                        radiusKm: 1, startedAt: .now.addingTimeInterval(-30 * 86_400)))
        stay(ctx, at: Self.nearHome, from: -6 * 3_600, to: -5.8 * 3_600)
        stay(ctx, at: Self.departure, from: -5 * 3_600, to: -2 * 3_600, airport: true)
        if landing == .flightHeldByWaypoint {
            stay(ctx, at: Self.nearHome, from: -110 * 60, to: -105 * 60, flight: true)
        }
        let pings = [-9 * 60.0, -60].map {
            LocationPing(timestamp: .now.addingTimeInterval($0), latitude: Self.arrival.lat,
                         longitude: Self.arrival.lon, horizontalAccuracy: 25,
                         h3IndexRes6: H3Service.cellIndex(
                            latitude: Self.arrival.lat, longitude: Self.arrival.lon) ?? "cell",
                         source: .liveSLC)
        }
        pings.forEach { ctx.insert($0) }
        stay(ctx, at: Self.arrival, from: -10 * 60, to: -60, airport: true,
             flight: landing == .flightHeldByArrival, pings: pings)
        try ctx.save()
        let classifier = TripClassifier(modelContainer: container)
        await classifier.primeShapeForTesting(
            latitude: Self.home.lat, longitude: Self.home.lon,
            shape: HomeShape.fallbackDisc(latitude: Self.home.lat, longitude: Self.home.lon))
        return classifier
    }

    @Test("a trip opens on landing at an airport the recorded flight holds")
    func flightHeldByArrivalOpens() async throws {
        let classifier = try await classifier(landing: .flightHeldByArrival)
        #expect(await classifier.assembleTrips() == 1)
        let trips = await classifier.assembledTripsForTesting()
        #expect(trips.count == 1)
        #expect(trips.first?.isComplete == false)
    }

    @Test("a trip opens on landing after a fix in the air holds the flight")
    func flightHeldByWaypointOpens() async throws {
        let classifier = try await classifier(landing: .flightHeldByWaypoint)
        #expect(await classifier.assembleTrips() == 1)
        #expect(await classifier.assembledTripsForTesting().first?.isComplete == false)
    }

    @Test("an airport with no recorded flight into it stays neutral")
    func airportWithoutFlightStaysNeutral() async throws {
        let classifier = try await classifier(landing: .noFlight)
        #expect(await classifier.assembleTrips() == 0)
        #expect(await classifier.assembledTripsForTesting().isEmpty)
    }

    @Test("the gate counts only the airport a recorded flight landed at")
    func confidenceInputsMarkOnlyTheArrival() {
        func row(_ point: (lat: Double, lon: Double), _ start: TimeInterval, _ end: TimeInterval,
                 airport: Bool = false, flight: Bool = false) -> Stay {
            let stay = Stay(startTime: .now.addingTimeInterval(start), endTime: .now.addingTimeInterval(end),
                            centroidLatitude: point.lat, centroidLongitude: point.lon, h3IndexRes6: "",
                            pingCount: 2, distanceFromHomeKm: 0, pingIDs: [])
            stay.isAirport = airport
            if flight { stay.transitFromPreviousRaw = TransitMode.flight.rawValue }
            return stay
        }
        let origin = row(Self.departure, -5 * 3_600, -2 * 3_600, airport: true)
        let climb = row(Self.nearHome, -110 * 60, -105 * 60, flight: true)
        let landing = row(Self.arrival, -10 * 60, -60, airport: true)
        let inputs = TripClassifier.confidenceInputs([origin, climb, landing])
        #expect(inputs.map(\.isTransitNode) == [true, false, false])
        // Without the flight both airports are nodes again.
        climb.transitFromPreviousRaw = TransitMode.unknown.rawValue
        #expect(TripClassifier.confidenceInputs([origin, climb, landing]).map(\.isTransitNode)
            == [true, false, true])
    }
}
