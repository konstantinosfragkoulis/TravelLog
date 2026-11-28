//
//  FlightLegVisibilityTests.swift
//  TravelLogTests
//
//  Which stays a recorded flight puts in the air (`FlightJudge.Timeline
//  .recordedFlights`), and the map, Stats and the Travel Stats widget hiding
//  exactly those cells: the fixes between take-off and landing, never an
//  airport the user stood in.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Flight legs on the map")
struct FlightLegVisibilityTests {

    private let base = Date(timeIntervalSince1970: 1_750_000_000)

    /// Real airport points (`airports.json`); every other place is fictional.
    private static let departure = (lat: 44.02002, lon: 12.6122)
    private static let arrival = (lat: 55.6179, lon: 12.656)
    private static let secondDeparture = (lat: 44.5354, lon: 11.2887)
    private static let secondArrival = (lat: 59.64849, lon: 17.92883)
    private static let climb = (lat: 48.0, lon: 13.0)
    private static let cruise = (lat: 51.0, lon: 13.0)
    private static let town = (lat: 59.3, lon: 18.1)

    private func judged(
        _ point: (lat: Double, lon: Double), _ start: TimeInterval, _ end: TimeInterval,
        airport: Bool = false, mode: FlightJudge.Mode = .unknown
    ) -> FlightJudge.Stay {
        FlightJudge.Stay(
            id: UUID(), start: base.addingTimeInterval(start), end: base.addingTimeInterval(end),
            latitude: point.lat, longitude: point.lon, isAirport: airport, islandName: nil,
            pingCount: 2, isPhoto: false, mode: mode)
    }

    @Test("an airport the flight landed at, holding the flight, is ground: nothing is in the air")
    func arrivalHoldingTheFlightIsGround() {
        let origin = judged(Self.departure, -3 * 3_600, -10 * 60, airport: true)
        let landed = judged(Self.arrival, 2 * 3_600, 4 * 3_600, airport: true, mode: .flight)
        let legs = FlightJudge.Timeline([origin, landed]).recordedFlights()
        #expect(legs.airborne.isEmpty)
        #expect(legs.arrivals == [landed.id])
    }

    @Test("the fixes between take-off and landing are in the air, and the walk lands at the airport")
    func waypointsAreAirborne() {
        let origin = judged(Self.departure, -3 * 3_600, -10 * 60, airport: true)
        let first = judged(Self.climb, 0, 5 * 60, mode: .flight)
        let second = judged(Self.cruise, 40 * 60, 45 * 60)
        let landed = judged(Self.arrival, 80 * 60, 3 * 3_600, airport: true)
        let legs = FlightJudge.Timeline([landed, second, origin, first]).recordedFlights()
        #expect(legs.airborne == [first.id, second.id])
        #expect(legs.arrivals == [landed.id])
    }

    @Test("a flight held by a stay of real dwell has nothing in the air")
    func flightHeldByARealPlaceIsGround() {
        let origin = judged(Self.departure, -3 * 3_600, -10 * 60, airport: true)
        let hotel = judged(Self.town, 3 * 3_600, 9 * 3_600, mode: .flight)
        let later = judged(Self.town, 10 * 3_600, 11 * 3_600)
        let legs = FlightJudge.Timeline([origin, hotel, later]).recordedFlights()
        #expect(legs.airborne.isEmpty)
        #expect(legs.arrivals == [hotel.id])
    }

    // MARK: - One rule for the map, Stats and the widget

    @discardableResult
    private func stay(
        _ context: ModelContext, at point: (lat: Double, lon: Double),
        from start: TimeInterval, to end: TimeInterval, category: StayCategory = .transit,
        airport: Bool = false, flight: Bool = false
    ) throws -> Stay {
        let cell = try #require(H3Service.cellIndex(latitude: point.lat, longitude: point.lon))
        let row = Stay(
            startTime: base.addingTimeInterval(start), endTime: base.addingTimeInterval(end),
            centroidLatitude: point.lat, centroidLongitude: point.lon, h3IndexRes6: cell,
            pingCount: 2, distanceFromHomeKm: 0, pingIDs: [])
        row.category = category
        row.isAirport = airport
        if flight { row.transitFromPreviousRaw = TransitMode.flight.rawValue }
        context.insert(row)
        context.insert(HexVisit(h3Index: cell, firstVisited: row.startTime,
                                centerLatitude: point.lat, centerLongitude: point.lon))
        return row
    }

    @Test("the map, Stats and the widget hide the cells flown over and show every airport stood in")
    func surfacesAgree() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let day = 86_400.0
        // A flight with two fixes in the air before landing.
        try stay(context, at: Self.departure, from: -3 * 3_600, to: -10 * 60, airport: true)
        let first = try stay(context, at: Self.climb, from: 0, to: 5 * 60, flight: true)
        let second = try stay(context, at: Self.cruise, from: 40 * 60, to: 45 * 60)
        try stay(context, at: Self.arrival, from: 80 * 60, to: 3 * 3_600, airport: true)
        // Days later, a flight the phone first saw on landing, at the airport.
        try stay(context, at: Self.secondDeparture, from: 3 * day - 3 * 3_600, to: 3 * day - 10 * 60,
                 airport: true)
        try stay(context, at: Self.secondArrival, from: 3 * day + 2 * 3_600, to: 3 * day + 4 * 3_600,
                 airport: true, flight: true)
        try stay(context, at: Self.town, from: 3 * day + 5 * 3_600, to: 4 * day, category: .destination)
        try context.save()

        #expect(try HexVisibility.airborneStayIDs(in: ModelContext(container)) == [first.id, second.id])
        let flownOver: Set<String> = [first.h3IndexRes6, second.h3IndexRes6]
        let map = try await HexMapDataLoader.load(context: context)
        #expect(map.rows.count == 5)
        #expect(Set(map.rows.map(\.h3Index)).isDisjoint(with: flownOver))
        let stats = try StatsAggregator.compute(container: container)
        #expect(stats.totalHexes == map.rows.count)
        #expect(try Stay.widgetTravelStats(in: container).hexCount == map.rows.count)
    }
}
