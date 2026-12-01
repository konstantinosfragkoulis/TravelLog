//
//  CalendarLegReaderTests.swift
//  TravelLogTests
//
//  How a calendar event becomes a leg: its route read from the title and
//  location (`CalendarLegReader`), its ends placed against Home
//  (`PlannedLegResolver`), and legs chained home to home
//  (`PlannedTripChainer`). Places are fictional; airport codes are real.
//

import Foundation
import Testing
@testable import TravelLog

private let start = Date(timeIntervalSince1970: 1_830_240_000)

private func event(
    _ title: String, location: String? = nil, hours: Double = 3, allDay: Bool = false
) -> CalendarEventSnapshot {
    CalendarEventSnapshot(
        externalIdentifier: "ext", localIdentifier: "local", title: title, notes: nil,
        locationText: location, startDate: start, endDate: start.addingTimeInterval(hours * 3600),
        isAllDay: allDay, hasRecurrenceRules: false, isDetached: false,
        calendarTitle: "Test", calendarKind: .icloud)
}

/// Codes a booking would name, including the capitalised words that are
/// also airports ("FOR", "THE").
private let codes: Set<String> = ["FRA", "JFK", "CDG", "MAD", "FOR", "THE"]
private func read(_ snapshot: CalendarEventSnapshot) -> CalendarLegReading {
    CalendarLegReader.read(snapshot, isAirportCode: { codes.contains($0) })
}

@MainActor
struct CalendarLegReaderTests {

    @Test("a flight's location is where it leaves, the title's codes where it goes")
    func flightRouteFromCodes() {
        let reading = read(event(
            "Flight ZZ 481 from FRA to JFK",
            location: "Calden International Airport\nCalden International Airport, 100 00 Mirrow, Calden"))
        #expect(reading.mode == .flight)
        #expect(reading.origin?.airportCode == "FRA")
        #expect(reading.destination?.airportCode == "JFK")
        #expect(!reading.isNotUsersTravel)
    }

    @Test("a location that repeats the destination is not the departure")
    func locationRepeatingDestination() {
        let reading = read(event("Flight to Port Elara", location: "Port Elara"))
        #expect(reading.destination?.text == "Port Elara")
        #expect(reading.origin == nil)
    }

    @Test("capitalised words that are airport codes do not make a flight")
    func shoutedWordsAreNotARoute() {
        #expect(!read(event("DRINKS FOR THE TEAM")).isTransport)
        let joined = read(event("CDG → JFK • ZZ 246"))
        #expect(joined.mode == .flight)
        #expect(joined.origin?.airportCode == "CDG")
        #expect(joined.destination?.airportCode == "JFK")
    }

    @Test("return wording heads home; working from home is not travel")
    func returnWording() {
        let back = read(event("Rückflug", location: "Mirrow MAD"))
        #expect(back.isTransport)
        #expect(back.goesHome)
        #expect(read(event("Flight home")).goesHome)
        let desk = read(event("Work from home"))
        #expect(!desk.isTransport)
        #expect(!desk.goesHome)
    }

    @Test("errands and other people's bookings are not the user's travel")
    func othersTravel() {
        #expect(read(event("Pick up Mira at JFK")).isNotUsersTravel)
        #expect(read(event("Colleague flight to Calden — booking for Sam")).isNotUsersTravel)
        #expect(read(event("CANCELLED: Flight to Calden")).isNotUsersTravel)
        #expect(!read(event("Flight for work to Calden")).isNotUsersTravel)
    }

    @Test("a numeral ideograph inside a place name is not a flight number")
    func ideographIsNotADigit() {
        let reading = read(event("新幹線 京丘 → Calden"))
        #expect(reading.mode == .train)
        #expect(reading.origin?.text == "京丘")
        #expect(reading.destination?.text == "Calden")
        #expect(PlannedTripChainer.containsDigit("ZZ481"))
        #expect(!PlannedTripChainer.containsDigit("京丘"))
    }

    @Test("vehicle emoji, airline dashes and plain arrows route a leg")
    func otherRouteForms() {
        let train = read(event("🚆 Calden"))
        #expect(train.mode == .train)
        #expect(train.destination?.text == "Calden")

        let airline = read(event("ZZ 2501 Calden – Mirrow"))
        #expect(airline.mode == .unspecified)
        #expect(airline.origin?.text == "Calden")
        #expect(airline.destination?.text == "Mirrow")

        let arrow = read(event("Calden → Port Elara"))
        #expect(arrow.mode == .unspecified)
        #expect(arrow.destination?.text == "Port Elara")
    }

    @Test("a trip block names its place in several languages")
    func tripBlocks() {
        #expect(read(event("Reise nach Calden", hours: 72, allDay: true)).placeText == "Calden")
        #expect(read(event("Viagem para Calden", hours: 72, allDay: true)).placeText == "Calden")
        #expect(read(event("Calden旅行", hours: 72, allDay: true)).placeText == "Calden")
    }
}

// MARK: - Placement

@MainActor
struct PlannedLegResolverTests {

    /// Home at (10, 10); "away" places a few degrees off, home-side ones
    /// within a few km. Airports by code, every other text by name.
    private let places: [String: ForwardGeocodedPlace] = [
        "FRA": ForwardGeocodedPlace(latitude: 10.05, longitude: 10.05, locality: nil, country: nil, isoCountryCode: "AA"),
        "JFK": ForwardGeocodedPlace(latitude: 14, longitude: 12, locality: nil, country: nil, isoCountryCode: "BB"),
        "Port Elara": ForwardGeocodedPlace(latitude: 14.01, longitude: 12.01, locality: "Port Elara", country: nil,
                                           isoCountryCode: "BB"),
        "Mirrow": ForwardGeocodedPlace(latitude: 10.02, longitude: 9.98, locality: "Mirrow", country: nil,
                                       isoCountryCode: "AA"),
    ]

    private func services(unavailable: Set<String> = []) -> PlannedLegResolver.Services {
        let places = self.places
        return PlannedLegResolver.Services(
            airport: { places[$0] },
            lookup: { text, _ in
                if unavailable.contains(text) { return .unavailable }
                return places[text].map { .resolved($0) } ?? .rejected
            },
            titleName: { latitude, _ in latitude > 12 ? "Port Elara" : "Mirrow" },
            homeDistanceKm: { latitude, longitude, _ in
                let dLat = (latitude - 10) * 111, dLon = (longitude - 10) * 111
                return (dLat * dLat + dLon * dLon).squareRoot()
            })
    }

    private func place(_ snapshot: CalendarEventSnapshot, unavailable: Set<String> = []) async
        -> PlannedLegResolver.Placement {
        await PlannedLegResolver.place(read(snapshot), startDate: start, services: services(unavailable: unavailable))
    }

    @Test("an outbound leg anchors where it lands, a return where it leaves")
    func anchorsAwayFromHome() async {
        let out = await place(event("Flight ZZ 481 from FRA to JFK"))
        #expect(Set(out.tags) == ["transport", "toAway", "fromHome"])
        #expect(out.anchor?.place.locality == "Port Elara")

        let back = await place(event("Flight ZZ 482 from JFK to FRA"))
        #expect(Set(back.tags) == ["transport", "toHome", "fromAway"])
        #expect(back.anchor?.place.latitude == 14)
    }

    @Test("a departure that resolves onto the destination is dropped")
    func sameEndDropped() async {
        let placement = await place(event("Flight to JFK", location: "Port Elara"))
        #expect(Set(placement.tags) == ["transport", "toAway"])
    }

    @Test("an arrow between two names counts only when both are places")
    func weakRouteNeedsBothEnds() async {
        let unknown = await place(event("Strategy → Execution"))
        #expect(unknown.tags.isEmpty)
        #expect(unknown.anchor == nil)
    }

    @Test("a stay near home keeps its venue, tagged home, and scores as near home")
    func homeStay() async {
        let placement = await place(event("Hotel night", location: "Mirrow", hours: 30))
        #expect(placement.tags == ["stayHome"])
        #expect(placement.anchor?.place.locality == "Mirrow")
        #expect((placement.scoringDistanceKm ?? 999) < 10)
        #expect(placement.isDecided)
    }

    @Test("a lookup put off by budget leaves the placement undecided")
    func undecided() async {
        let placement = await place(event("Flight to Calden"), unavailable: ["Calden"])
        #expect(!placement.isDecided)
        #expect(placement.anchor == nil)
    }
}

// MARK: - Chaining placed legs

@MainActor
struct PlacedJourneyTests {

    private let hour: TimeInterval = 3600
    private let english = Locale(identifier: "en")

    private func leg(
        _ title: String, at startHour: Double, hours: Double = 3, place: String? = nil, tags: [String]
    ) -> PlannedTripChainer.Leg {
        PlannedTripChainer.Leg(
            id: UUID(), title: title, startDate: start.addingTimeInterval(startHour * hour),
            endDate: start.addingTimeInterval((startHour + hours) * hour), confidence: .high,
            resolvedLocality: place, resolvedISOCountryCode: place == nil ? nil : "BB",
            resolvedLatitude: place == nil ? nil : 14, signals: tags)
    }

    @Test("an outbound and its return a week later are one trip, named by where it went")
    func outAndBack() {
        let legs = [
            leg("Flight ZZ 481 from FRA to JFK", at: 0, place: "Port Elara", tags: ["transport", "toAway", "fromHome"]),
            leg("Flight ZZ 482 from JFK to FRA", at: 7 * 24, place: "Port Elara", tags: ["transport", "toHome", "fromAway"]),
            // The booking's check-out hour falls after the flight home.
            leg("Check-out: Harbour Hotel", at: 7 * 24 + 2, hours: 1, place: "Port Elara", tags: ["stayAway"]),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: [])
        #expect(journeys.count == 1)
        #expect(journeys.first?.legIDs.count == 3)
        #expect(journeys.first?.displayName(locale: english) == "Port Elara")
    }

    @Test("a lone return starts no trip")
    func loneReturn() {
        let legs = [leg("Flight ZZ 482 from JFK to FRA", at: 0, place: "Port Elara",
                        tags: ["transport", "toHome", "fromAway"])]
        #expect(PlannedTripChainer.journeys(from: legs, homeNames: []).isEmpty)
    }

    @Test("a connection is not a destination")
    func connection() {
        let legs = [
            leg("Flight to Mirrow Hub", at: 0, place: "Mirrow Hub", tags: ["transport", "toAway", "fromHome"]),
            leg("Flight to Port Elara", at: 5, place: "Port Elara", tags: ["transport", "toAway", "fromAway"]),
            leg("Flight to Mirrow Hub", at: 6 * 24, place: "Mirrow Hub", tags: ["transport", "toAway", "fromAway"]),
            leg("Flight home", at: 6 * 24 + 5, place: "Mirrow Hub", tags: ["transport", "toHome", "fromAway"]),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: [])
        #expect(journeys.count == 1)
        #expect(journeys.first?.displayName(locale: english) == "Port Elara")
    }

    @Test("two unnamed flights close their own trip before the next one")
    func unnamedFlights() {
        let legs = [
            leg("Flight ZZ 127", at: 0, tags: ["transport"]),
            leg("Flight ZZ 800", at: 7 * 24, tags: ["transport"]),
            leg("Stay at Harbour Hotel", at: 21 * 24, hours: 72, place: "Port Elara", tags: ["stayAway"]),
        ]
        #expect(PlannedTripChainer.journeys(from: legs, homeNames: []).count == 2)
    }
}
