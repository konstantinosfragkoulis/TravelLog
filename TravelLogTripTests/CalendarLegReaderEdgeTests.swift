//
//  CalendarLegReaderEdgeTests.swift
//  TravelLogTests
//
//  Edge readings of one calendar event (`CalendarLegReader`): a flight
//  number that only the notes carry, and the user's own travel written in
//  the first person. Places are fictional; airport codes are real.
//

import Foundation
import Testing
@testable import TravelLog

private let start = Date(timeIntervalSince1970: 1_830_240_000)

private func event(
    _ title: String, location: String? = nil, notes: String? = nil, hours: Double = 3, allDay: Bool = false
) -> CalendarEventSnapshot {
    CalendarEventSnapshot(
        externalIdentifier: "ext", localIdentifier: "local", title: title, notes: notes,
        locationText: location, startDate: start, endDate: start.addingTimeInterval(hours * 3600),
        isAllDay: allDay, hasRecurrenceRules: false, isDetached: false,
        calendarTitle: "Test", calendarKind: .icloud)
}

private let codes: Set<String> = ["FRA", "JFK", "CDG", "MAD"]
private func read(_ snapshot: CalendarEventSnapshot) -> CalendarLegReading {
    CalendarLegReader.read(snapshot, isAirportCode: { codes.contains($0) })
}

@MainActor
struct CalendarLegReaderEdgeTests {

    @Test("a flight number in a stay's notes leaves the stay at its venue")
    func notesFlightKeepsStay() {
        let stays = [
            "Hotel: Harbour Inn", "Check-in Casa Mirrow", "Stay at Harbour Inn", "Booking.com reservation",
            "Ξενοδοχείο Harbour", "Harbour ホテル", "Otel Mirrow",
        ]
        for title in stays {
            let reading = read(event(title, location: "Port Elara", notes: "Inbound flight ZZ 631", hours: 70))
            #expect(!reading.isTransport, "\(title)")
            #expect(reading.placeText == "Port Elara", "\(title)")
        }
    }

    @Test("a flight number in the notes still makes a flight of a title that is no stay")
    func notesFlightWithoutStay() {
        #expect(read(event("Port Elara", location: "Mirrow MAD", notes: "Flight ZZ 631")).mode == .flight)
        // The title's own number wins whatever it says.
        #expect(read(event("Hotel transfer, flight ZZ 631", location: "Mirrow MAD")).mode == .flight)
    }

    @Test("the user's own travel in the first person is theirs, leaving from the location")
    func firstPersonTravel() {
        let reading = read(event("I'm flying to Calden (ZZ 631)", location: "Mirrow MAD"))
        #expect(reading.mode == .flight)
        #expect(!reading.isNotUsersTravel)
        #expect(reading.destination?.text == "Calden")
        #expect(reading.origin?.airportCode == "MAD")

        for title in ["I\u{2019}m flying to Calden", "Im flying to Calden", "We're landing in Calden",
                      "We arrive in Port Elara", "I land at JFK"] {
            #expect(!read(event(title)).isNotUsersTravel, "\(title)")
        }
    }

    @Test("someone else arriving is still not the user's travel")
    func guestsStillOthers() {
        #expect(read(event("Mira arrives (ZZ 631)")).isNotUsersTravel)
        #expect(read(event("Guests landing at JFK")).isNotUsersTravel)
    }
}
