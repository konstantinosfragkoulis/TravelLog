//
//  PlannedLegPlacementEdgeTests.swift
//  TravelLogTests
//
//  Edges of placing and chaining planned legs: a leg whose destination
//  lookup is put off anchors nothing and keeps the row's stored placement,
//  a closed check-in/check-out pair waits for nothing, and a row stored
//  before placement is never read as a placed one. Places are fictional;
//  airport codes are real.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

private let start = Date(timeIntervalSince1970: 1_830_240_000)
private let hour: TimeInterval = 3600
private let day: TimeInterval = 24 * hour

private func event(
    _ title: String, location: String? = nil, at offset: TimeInterval = 0, hours: Double = 3
) -> CalendarEventSnapshot {
    CalendarEventSnapshot(
        externalIdentifier: "ext", localIdentifier: "local", title: title, notes: nil,
        locationText: location, startDate: start.addingTimeInterval(offset),
        endDate: start.addingTimeInterval(offset + hours * hour),
        isAllDay: false, hasRecurrenceRules: false, isDetached: false,
        calendarTitle: "Test", calendarKind: .icloud)
}

private let codes: Set<String> = ["FRA", "JFK"]
private func read(_ snapshot: CalendarEventSnapshot) -> CalendarLegReading {
    CalendarLegReader.read(snapshot, isAirportCode: { codes.contains($0) })
}

@MainActor
@Suite(.serialized, IsolatedCalendarDefaults())
struct PlannedLegPlacementEdgeTests {

    // MARK: - Placement

    /// Home at (10, 10) in Calden; JFK and Port Elara a few degrees away.
    private let places: [String: ForwardGeocodedPlace] = [
        "FRA": ForwardGeocodedPlace(latitude: 10.05, longitude: 10.05, locality: nil, country: nil, isoCountryCode: "AA"),
        "JFK": ForwardGeocodedPlace(latitude: 14, longitude: 12, locality: nil, country: nil, isoCountryCode: "BB"),
        "Calden": ForwardGeocodedPlace(latitude: 10.01, longitude: 10.01, locality: "Calden", country: nil,
                                       isoCountryCode: "AA"),
        "Port Elara": ForwardGeocodedPlace(latitude: 14.01, longitude: 12.01, locality: "Port Elara", country: nil,
                                           isoCountryCode: "BB"),
    ]

    private func services(unavailable: Set<String> = []) -> PlannedLegResolver.Services {
        let places = self.places
        return PlannedLegResolver.Services(
            airport: { places[$0] },
            lookup: { text, _ in
                if unavailable.contains(text) { return .unavailable }
                return places[text].map { .resolved($0) } ?? .rejected
            },
            titleName: { latitude, _ in latitude > 12 ? "Port Elara" : "Calden" },
            homeDistanceKm: { latitude, longitude, _ in
                let dLat = (latitude - 10) * 111, dLon = (longitude - 10) * 111
                return (dLat * dLat + dLon * dLon).squareRoot()
            })
    }

    private func place(_ snapshot: CalendarEventSnapshot, unavailable: Set<String> = []) async
        -> PlannedLegResolver.Placement {
        await PlannedLegResolver.place(read(snapshot), startDate: start, services: services(unavailable: unavailable))
    }

    @Test("a return home whose home lookup is put off anchors nothing at its departure")
    func undecidedReturnAnchorsNothing() async {
        let flight = event("Flight to Calden", location: "JFK")
        let undecided = await place(flight, unavailable: ["Calden"])
        #expect(undecided.anchor == nil)
        #expect(!undecided.isDecided)
        #expect(!undecided.wasRejected)
        // Still a transport leg for scoring, but no side of home is claimed.
        #expect(undecided.tags == ["transport"])

        // Once the lookup answers, the same event is a return from JFK.
        let decided = await place(flight)
        #expect(decided.isDecided)
        #expect(Set(decided.tags) == ["transport", "toHome", "fromAway"])
        #expect(decided.anchor?.place.latitude == 14)
    }

    @Test("an outbound whose destination lookup is put off does not anchor at an away departure")
    func undecidedOutboundAnchorsNothing() async {
        let undecided = await place(event("Flight ZZ 481 to Port Elara", location: "JFK"), unavailable: ["Port Elara"])
        #expect(undecided.anchor == nil)
        #expect(!undecided.isDecided)
        #expect(!undecided.tags.contains("fromAway"))
    }

    @Test("a put-off departure does not hold back a resolved destination")
    func undecidedOriginKeepsDestination() async {
        let placement = await place(event("Flight from Calden to JFK"), unavailable: ["Calden"])
        #expect(placement.anchor?.place.latitude == 14)
        #expect(placement.tags.contains("toAway"))
    }

    // MARK: - Stored row across an undecided scan

    private func rows(_ container: ModelContainer) throws -> [PlannedTrip] {
        try ModelContext(container).fetch(FetchDescriptor<PlannedTrip>())
    }

    @Test("an undecided scan keeps the row's place and the tags that place it")
    func undecidedScanKeepsStoredPlacement() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let enricher = CalendarEnricher(modelContainer: container)
        let flight = event("Flight ZZ 482 to Calden", location: "JFK", at: 30 * day)
        let now = start
        let away = ForwardGeocodedPlace(latitude: 14, longitude: 12, locality: "Port Elara", country: nil,
                                        isoCountryCode: "BB")
        await enricher.applyScan(detections: [PlannedTripDetection(
            snapshot: flight, confidence: .high, signals: ["flightCode", "transport", "toHome", "fromAway"],
            resolved: ResolvedPlannedPlace(place: away, distanceFromHomeKm: 500))], now: now)

        // Calden's lookup put off: no place, partial tags.
        await enricher.applyScan(detections: [PlannedTripDetection(
            snapshot: flight, confidence: .high, signals: ["flightCode", "transport"],
            geocodeDisposition: .notAttempted)], now: now.addingTimeInterval(hour))
        let row = try #require(try rows(container).first)
        #expect(row.resolvedLatitude == 14)
        #expect(row.signals.count == 4)
        #expect(Set(row.signals) == ["flightCode", "transport", "toHome", "fromAway"])
        // Still the lone return it was: no trip.
        #expect(PlannedTripChainer.journeys(from: [PlannedTripChainer.Leg(row)], homeNames: ["Calden"]).isEmpty)
    }

    @Test("an edited event's stored place and tags both go when its placement is undecided")
    func editedUndecidedEventDropsStoredPlacement() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let enricher = CalendarEnricher(modelContainer: container)
        let away = ForwardGeocodedPlace(latitude: 14, longitude: 12, locality: "Port Elara", country: nil,
                                        isoCountryCode: "BB")
        await enricher.applyScan(detections: [PlannedTripDetection(
            snapshot: event("Flight ZZ 481 to Port Elara", location: "FRA", at: 30 * day),
            confidence: .high, signals: ["flightCode", "transport", "toAway", "fromHome"],
            resolved: ResolvedPlannedPlace(place: away, distanceFromHomeKm: 500))], now: start)

        await enricher.applyScan(detections: [PlannedTripDetection(
            snapshot: event("Flight ZZ 481 to Mirrow", location: "FRA", at: 30 * day),
            confidence: .high, signals: ["flightCode"], geocodeDisposition: .notAttempted)],
            now: start.addingTimeInterval(hour))
        let row = try #require(try rows(container).first)
        #expect(row.resolvedLatitude == nil)
        #expect(row.signals == ["flightCode"])
    }

    // MARK: - Check-in and check-out pairs

    private func leg(
        _ title: String, at offset: TimeInterval, hours: Double = 1, location: String? = nil,
        place: String? = nil, iso: String? = nil, latitude: Double? = nil, tags: [String]
    ) -> PlannedTripChainer.Leg {
        PlannedTripChainer.Leg(
            id: UUID(), title: title, startDate: start.addingTimeInterval(offset),
            endDate: start.addingTimeInterval(offset + hours * hour), confidence: .high, locationText: location,
            resolvedLocality: place, resolvedISOCountryCode: iso ?? (place == nil ? nil : "BB"),
            resolvedLatitude: latitude ?? (place == nil ? nil : 14), signals: tags)
    }

    @Test("the same hotel booked twice, two weeks apart, is two trips")
    func closedPairWaitsForNothing() {
        let legs = [
            leg("Check-in: Harbour Hotel", at: 3 * day + 15 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Check-out: Harbour Hotel", at: 5 * day + 11 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Check-in: Harbour Hotel", at: 17 * day + 15 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Check-out: Harbour Hotel", at: 19 * day + 11 * hour, place: "Port Elara", tags: ["stayAway"]),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: ["Calden"])
        #expect(journeys.count == 2)
        #expect(journeys.map(\.legCount) == [2, 2])
    }

    @Test("a check-in still waits for its check-out days later")
    func openCheckInJoinsItsCheckOut() {
        let legs = [
            leg("Check-in: Harbour Hotel", at: 3 * day + 15 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Check-out: Harbour Hotel", at: 12 * day + 11 * hour, place: "Port Elara", tags: ["stayAway"]),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: ["Calden"])
        #expect(journeys.count == 1)
        #expect(journeys.first?.legCount == 2)
    }

    @Test("a multi-day stay between a check-in and its check-out keeps one trip")
    func multiDayStayInsideOpenPair() {
        let legs = [
            leg("Check-in: Harbour Hotel", at: 3 * day + 15 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Conference", at: 4 * day, hours: 72, place: "Port Elara", tags: ["stayAway"]),
            leg("Check-out: Harbour Hotel", at: 12 * day + 11 * hour, place: "Port Elara", tags: ["stayAway"]),
        ]
        #expect(PlannedTripChainer.journeys(from: legs, homeNames: ["Calden"]).map(\.legCount) == [3])
    }

    @Test("a check-out after the flight home still belongs to the trip")
    func lateCheckOutStillJoins() {
        let legs = [
            leg("Flight ZZ 481 from FRA to JFK", at: 0, hours: 8, place: "Port Elara",
                tags: ["transport", "toAway", "fromHome"]),
            leg("Check-in: Harbour Hotel", at: 15 * hour, place: "Port Elara", tags: ["stayAway"]),
            leg("Flight ZZ 482 from JFK to FRA", at: 6 * day + 7 * hour, hours: 8, place: "Port Elara",
                tags: ["transport", "toHome", "fromAway"]),
            leg("Check-out: Harbour Hotel", at: 6 * day + 11 * hour, place: "Port Elara", tags: ["stayAway"]),
        ]
        #expect(PlannedTripChainer.journeys(from: legs, homeNames: ["Calden"]).map(\.legCount) == [4])
    }

    // MARK: - Rows stored before placement

    @Test("a row stored before placement is not read as a return by its departure's geocode")
    func unplacedRowKeepsItsTrip() {
        // An earlier version geocoded the location: the departure airport,
        // in the home city.
        let outbound = leg("Flight to Port Elara", at: 2 * day, hours: 5, location: "Calden Airport, Calden",
                           place: "Calden", iso: "AA", latitude: 10.01, tags: [])
        let back = leg("Flight to Calden", at: 9 * day, hours: 5, location: "Port Elara Airport",
                       place: "Port Elara", tags: [])
        // Any placed row moves the whole set to home-to-home chaining.
        let unrelated = leg("Stay at Mirrow Lodge", at: 40 * day, hours: 72, place: "Mirrow", iso: "CC",
                            latitude: 20, tags: ["stayAway"])
        let journeys = PlannedTripChainer.journeys(from: [outbound, back, unrelated], homeNames: ["Calden"])
        #expect(journeys.count == 2)
        #expect(journeys.first?.legIDs == [outbound.id, back.id])
        // Its stored places are departures: they name nothing, home least of all.
        #expect(journeys.first?.isNamed == false)
    }

    @Test("a row stored before placement with no location keeps its title's place")
    func unplacedRowWithoutLocationKeepsItsPlace() {
        let stay = leg("Trip to Port Elara", at: 2 * day, hours: 72, place: "Port Elara", tags: [])
        let placed = leg("Stay at Mirrow Lodge", at: 40 * day, hours: 72, place: "Mirrow", iso: "CC",
                         latitude: 20, tags: ["stayAway"])
        let home = leg("Trip to Calden", at: 20 * day, hours: 72, place: "Calden", iso: "AA", latitude: 10.01, tags: [])
        let journeys = PlannedTripChainer.journeys(from: [stay, placed, home], homeNames: ["Calden"])
        #expect(journeys.map { $0.displayName(locale: Locale(identifier: "en")) } == ["Port Elara", "Mirrow"])
    }
}
