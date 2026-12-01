//
//  CalendarRouteEdgeTests.swift
//  TravelLogTests
//
//  Route shapes real booking feeds write: a ferry's vessel name where the
//  departure port belongs, airline feeds in capitals, the same code at
//  both ends, a title origin the location contradicts; and bookings on the
//  user's own calendar called "Holidays". Places are fictional; airport
//  codes are real.
//

import Foundation
import Testing
@testable import TravelLog

private let start = Date(timeIntervalSince1970: 1_830_240_000)
private let hour: TimeInterval = 3600

private func event(
    _ title: String, location: String? = nil, at offset: TimeInterval = 0, hours: Double = 3,
    calendar: String = "Test", kind: CalendarKind = .icloud
) -> CalendarEventSnapshot {
    CalendarEventSnapshot(
        externalIdentifier: "ext", localIdentifier: "local", title: title, notes: nil,
        locationText: location, startDate: start.addingTimeInterval(offset),
        endDate: start.addingTimeInterval(offset + hours * hour),
        isAllDay: false, hasRecurrenceRules: false, isDetached: false,
        calendarTitle: calendar, calendarKind: kind)
}

/// "SEA" is an airport code too, as a vessel's first word may be.
private let codes: Set<String> = ["FRA", "JFK", "CDG", "MAD", "SEA"]
private func read(_ snapshot: CalendarEventSnapshot) -> CalendarLegReading {
    CalendarLegReader.read(snapshot, isAirportCode: { codes.contains($0) })
}

// MARK: - Reading

@MainActor
struct CalendarRouteEdgeTests {

    @Test("a vessel named in capitals where the departure port belongs is no origin")
    func vesselNameIsNoOrigin() {
        let ferry = read(event("Boat: Example Ferries from SEA STAR to Port Elara"))
        #expect(ferry.mode == .ferry)
        #expect(ferry.origin == nil)
        #expect(ferry.destination?.text == "Port Elara")

        // The location, the departure, then stands for it.
        let located = read(event("Boat: Example Ferries from SEA STAR to Port Elara", location: "Calden Harbour"))
        #expect(located.origin?.text == "Calden Harbour")
        #expect(located.destination?.text == "Port Elara")

        // Any script with capitals; a vessel of one long word too.
        #expect(read(event("Ferry: Blue Line from ΑΣΤΕΡΙ to Port Elara")).origin == nil)
        #expect(read(event("Train from NORTHERN STAR to Calden")).origin == nil)
    }

    @Test("feeds that write both ends in capitals keep both")
    func capitalsOnBothEnds() {
        let dashed = read(event("ZZ 2501 CALDEN - MIRROW"))
        #expect(dashed.origin?.text == "CALDEN")
        #expect(dashed.destination?.text == "MIRROW")

        let arrow = read(event("Flight: PARIS CDG -> NEW YORK JFK"))
        #expect(arrow.mode == .flight)
        #expect(arrow.origin?.airportCode == "CDG")
        #expect(arrow.destination?.airportCode == "JFK")
        #expect(arrow.destination?.text == "NEW YORK")

        let ferry = read(event("Boat: EXAMPLE FERRIES from CALDEN to PORT ELARA"))
        #expect(ferry.origin?.text == "CALDEN")
        #expect(ferry.destination?.text == "PORT ELARA")
    }

    @Test("a bare code or a name in ordinary case stays the origin")
    func ordinaryOrigins() {
        let code = read(event("Flight from JFK to Port Elara"))
        #expect(code.origin?.airportCode == "JFK")
        let name = read(event("Boat: Example Ferries from Calden to Port Elara"))
        #expect(name.origin?.text == "Calden")
    }

    @Test("the same code at both ends names where the leg goes, the location where it leaves")
    func sameCodeAtBothEnds() {
        let bare = read(event("Flight ZZ 603 from JFK to JFK"))
        #expect(bare.mode == .flight)
        #expect(bare.destination?.airportCode == "JFK")
        #expect(bare.origin == nil)

        let located = read(event("Flight ZZ 603 from JFK to JFK", location: "Calden FRA"))
        #expect(located.destination?.airportCode == "JFK")
        #expect(located.origin?.airportCode == "FRA")
    }

    @Test("a title origin the location contradicts wins; an agreeing location lends its code")
    func titleOriginWins() {
        let contradicted = read(event("Flight from Port Elara to Calden", location: "Mirrow MAD"))
        #expect(contradicted.origin?.text == "Port Elara")
        #expect(contradicted.origin?.airportCode == nil)
        #expect(contradicted.destination?.text == "Calden")

        let agreeing = read(event("Flight from Mirrow to Port Elara", location: "Mirrow MAD"))
        #expect(agreeing.origin?.text == "Mirrow")
        #expect(agreeing.origin?.airportCode == "MAD")

        // A code in the title is never replaced by the location's.
        let coded = read(event("Flight ZZ 12 from FRA to JFK", location: "Mirrow MAD"))
        #expect(coded.origin?.airportCode == "FRA")
    }
}

// MARK: - Placing and chaining

@MainActor
struct CalendarRoutePlacementEdgeTests {

    /// Home at (10, 10) in Calden. SEA is a far airport, and "NORTHERN
    /// STAR" also a far village a lookup would find.
    private let places: [String: ForwardGeocodedPlace] = [
        "FRA": ForwardGeocodedPlace(latitude: 10.05, longitude: 10.05, locality: nil, country: nil, isoCountryCode: "AA"),
        "JFK": ForwardGeocodedPlace(latitude: 14, longitude: 12, locality: nil, country: nil, isoCountryCode: "BB"),
        "MAD": ForwardGeocodedPlace(latitude: 18, longitude: 4, locality: nil, country: nil, isoCountryCode: "DD"),
        "SEA": ForwardGeocodedPlace(latitude: 30, longitude: 30, locality: nil, country: nil, isoCountryCode: "EE"),
        "Calden": ForwardGeocodedPlace(latitude: 10.01, longitude: 10.01, locality: "Calden", country: nil,
                                       isoCountryCode: "AA"),
        "Port Elara": ForwardGeocodedPlace(latitude: 14.01, longitude: 12.01, locality: "Port Elara", country: nil,
                                           isoCountryCode: "BB"),
        "NORTHERN STAR": ForwardGeocodedPlace(latitude: 12, longitude: 6, locality: "Northstar", country: nil,
                                              isoCountryCode: "CC"),
    ]

    private var services: PlannedLegResolver.Services {
        let places = self.places
        return PlannedLegResolver.Services(
            airport: { places[$0] },
            lookup: { text, _ in places[text].map { .resolved($0) } ?? .rejected },
            titleName: { latitude, longitude in
                places.values.first { $0.latitude == latitude && $0.longitude == longitude }?.locality
            },
            homeDistanceKm: { latitude, longitude, _ in
                let dLat = (latitude - 10) * 111, dLon = (longitude - 10) * 111
                return (dLat * dLat + dLon * dLon).squareRoot()
            })
    }

    private func place(_ snapshot: CalendarEventSnapshot) async -> PlannedLegResolver.Placement {
        await PlannedLegResolver.place(read(snapshot), startDate: snapshot.startDate, services: services)
    }

    @Test("a return ferry from a vessel anchors nowhere, and its vessel names no place")
    func returnFromVessel() async {
        let back = await place(event("Boat: Example Ferries from SEA STAR to Calden"))
        #expect(Set(back.tags) == ["transport", "toHome"])
        #expect(back.anchor == nil)

        // A destination the lookup cannot place leaves the vessel unplaced too.
        let cove = await place(event("Boat: Example Ferries from SEA STAR to Tiny Cove"))
        #expect(cove.anchor == nil)
        #expect(!cove.tags.contains("fromAway"))
    }

    // The outbound's landing is a cove no lookup places: its vessel would
    // otherwise anchor the leg and name the trip.
    @Test("an island trip whose ferries name their vessels is named by the island alone")
    func islandTripNamedByIsland() async {
        let day: TimeInterval = 24 * hour
        let events = [
            event("Boat: Example Ferries from NORTHERN STAR to Tiny Cove", at: 0, hours: 5),
            event("Stay at Harbour Inn", location: "Port Elara", at: 6 * hour, hours: 4 * 24),
            event("Boat: Example Ferries from NORTHERN STAR to Calden", at: 4 * day + 8 * hour, hours: 5),
        ]
        var legs: [PlannedTripChainer.Leg] = []
        for snapshot in events {
            let placement = await place(snapshot)
            let anchor = placement.anchor?.place
            legs.append(PlannedTripChainer.Leg(
                id: UUID(), title: snapshot.title, startDate: snapshot.startDate, endDate: snapshot.endDate,
                confidence: .high, locationText: snapshot.locationText, resolvedLocality: anchor?.locality,
                resolvedISOCountryCode: anchor?.isoCountryCode, resolvedLatitude: anchor?.latitude,
                signals: placement.tags))
        }
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: [])
        #expect(journeys.count == 1)
        #expect(journeys.first?.legIDs.count == 3)
        #expect(journeys.first?.titlePlaces == [.place("Port Elara")])
    }

    @Test("the same code at both ends places the leg by its location")
    func sameCodePlacement() async {
        let out = await place(event("Flight ZZ 603 from JFK to JFK", location: "Calden FRA"))
        #expect(Set(out.tags) == ["transport", "toAway", "fromHome"])
        #expect(out.anchor?.place.latitude == 14)

        let unlocated = await place(event("Flight ZZ 603 from JFK to JFK"))
        #expect(Set(unlocated.tags) == ["transport", "toAway"])
    }

    @Test("a return anchors at the title's origin, not at the location's airport")
    func titleOriginAnchorsReturn() async {
        let back = await place(event("Flight from Port Elara to Calden", location: "Mirrow MAD"))
        #expect(Set(back.tags) == ["transport", "toHome", "fromAway"])
        #expect(back.anchor?.place.locality == "Port Elara")
    }
}

// MARK: - Holiday calendars

@MainActor
struct HolidayCalendarEdgeTests {

    @Test("only a public-holidays calendar is a holiday calendar")
    func holidayCalendars() {
        // Published holiday calendars: Apple's subscription, Google's names.
        #expect(PlannedTripDetector.isHolidayCalendar(title: "Holidays", kind: .subscribed))
        #expect(PlannedTripDetector.isHolidayCalendar(title: "US Holidays", kind: .subscribed))
        #expect(PlannedTripDetector.isHolidayCalendar(title: "Holidays in Greece", kind: .caldav))
        #expect(PlannedTripDetector.isHolidayCalendar(title: "US Holidays", kind: .caldav))
        #expect(PlannedTripDetector.isHolidayCalendar(title: "United States holidays", kind: .exchange))
        #expect(PlannedTripDetector.isHolidayCalendar(title: "Αργίες στην Ελλάδα", kind: .caldav))
        // The user's own calendars, where bookings live.
        #expect(!PlannedTripDetector.isHolidayCalendar(title: "Holidays", kind: .icloud))
        #expect(!PlannedTripDetector.isHolidayCalendar(title: "Holidays", kind: .caldav))
        #expect(!PlannedTripDetector.isHolidayCalendar(title: "Holiday bookings", kind: .caldav))
        #expect(!PlannedTripDetector.isHolidayCalendar(title: "Family holidays", kind: .local))
        #expect(!PlannedTripDetector.isHolidayCalendar(title: "Work", kind: .subscribed))
    }

    @Test("a booking on the user's own Holidays calendar keeps its confidence")
    func bookingOnOwnHolidaysCalendar() throws {
        for (calendar, kind) in [("Holidays", CalendarKind.icloud), ("Holiday bookings", .caldav)] {
            let ferry = try #require(PlannedTripDetector.evaluate(
                event("Boat: Blue Line from Calden to Port Elara", calendar: calendar, kind: kind)))
            #expect(ferry.confidence != .low, "\(calendar)")
            #expect(!ferry.signals.contains(PlannedTripDetector.signalHolidayCalendarPenalty), "\(calendar)")
        }
        // The same booking on a published holidays calendar is penalized.
        let published = PlannedTripDetector.rawScore(
            event("Boat: Blue Line from Calden to Port Elara", calendar: "Holidays in Greece", kind: .caldav))
        #expect(published?.signals.contains(PlannedTripDetector.signalHolidayCalendarPenalty) == true)
    }
}
