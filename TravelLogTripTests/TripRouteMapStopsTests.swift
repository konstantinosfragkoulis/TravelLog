//
//  TripRouteMapStopsTests.swift
//  TravelLogTripTests
//
//  Pins which stays the trip page's route map shows: the ground route at
//  the far end of the trip's flights, never the airports or the home side.
//

import Testing
@testable import TravelLog

@MainActor
struct TripRouteMapStopsTests {

    private typealias Facts = TripDetailView.MapStopFacts

    private static let transit = Facts(isDestination: false, isAirport: false, arrivedByFlight: false)
    private static let airport = Facts(isDestination: false, isAirport: true, arrivedByFlight: false)
    private static let landing = Facts(isDestination: false, isAirport: true, arrivedByFlight: true)
    private static let destination = Facts(isDestination: true, isAirport: false, arrivedByFlight: false)

    @Test("a trip with no destination yet shows every stop")
    func noDestinationShowsEverything() {
        let stays = [Self.transit, Self.airport, Self.landing, Self.transit]
        #expect(TripDetailView.mapStopIndices(stays) == [0, 1, 2, 3])
    }

    @Test("the train ride from the arrival airport to the first destination shows")
    func groundRouteAfterLandingShows() {
        // Drive to the airport, fly, train through two towns, then the hotel.
        let stays = [Self.transit, Self.airport, Self.landing, Self.transit, Self.transit, Self.destination]
        #expect(TripDetailView.mapStopIndices(stays) == [3, 4, 5])
    }

    @Test("the route back to the departure airport shows; the flight home and after do not")
    func groundRouteBeforeTheFlightHomeShows() {
        let stays = [
            Self.airport, Self.landing, Self.destination, Self.transit, Self.destination,
            Self.transit, Self.airport, Self.landing, Self.transit,
        ]
        #expect(TripDetailView.mapStopIndices(stays) == [2, 3, 4, 5])
    }

    @Test("without flights the road out of home and back stays off the map")
    func roadTripKeepsOnlyTheSpanBetweenDestinations() {
        let stays = [Self.transit, Self.transit, Self.destination, Self.transit, Self.destination, Self.transit]
        #expect(TripDetailView.mapStopIndices(stays) == [2, 3, 4])
    }

    @Test("an airport hotel that is a destination stays on the map")
    func airportDestinationShows() {
        let airportHotel = Facts(isDestination: true, isAirport: true, arrivedByFlight: true)
        let stays = [Self.airport, airportHotel, Self.transit, Self.destination]
        #expect(TripDetailView.mapStopIndices(stays) == [1, 2, 3])
    }

    @Test("a layover between two landings before the destination stays off the map")
    func layoverBeforeTheDestinationIsTrimmed() {
        let stays = [Self.airport, Self.landing, Self.transit, Self.landing, Self.transit, Self.destination]
        #expect(TripDetailView.mapStopIndices(stays) == [4, 5])
    }
}
