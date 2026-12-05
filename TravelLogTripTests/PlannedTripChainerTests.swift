//
//  PlannedTripChainerTests.swift
//  TravelLogTests
//
//  Three stay events and three ferry legs form one journey.
//  The return to Agios Dimitrios is excluded from the destination list,
//  leaving the journey named "Cephalonia → Lefkada". A leg names only what
//  its text states and its forward-geocode confirmed.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct PlannedTripChainerTests {

    private let day: TimeInterval = 24 * 3600
    private let base = Date(timeIntervalSince1970: 1_784_880_000)

    private func leg(
        _ title: String,
        startDay: Double,
        endDay: Double,
        confidence: PlannedTripConfidence = .high,
        uuid: String? = nil,
        location: String? = nil,
        locality: String? = nil,
        iso: String? = "GR"
    ) -> PlannedTripChainer.Leg {
        PlannedTripChainer.Leg(
            id: uuid.flatMap(UUID.init(uuidString:)) ?? UUID(),
            title: title,
            startDate: base.addingTimeInterval(startDay * day),
            endDate: base.addingTimeInterval(endDay * day),
            confidence: confidence,
            locationText: location,
            resolvedLocality: locality,
            resolvedISOCountryCode: iso
        )
    }

    private let english = Locale(identifier: "en")

    private func name(_ legs: [PlannedTripChainer.Leg], homeNames: PlannedTripChainer.HomeNames = []) -> String? {
        PlannedTripChainer.journeys(from: legs, homeNames: homeNames).first?.displayName(locale: english)
    }

    @Test("journey display dates exclude the following midnight and preserve timed endpoints")
    func displayDateRangeUsesLastCoveredDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Athens")!
        let start = calendar.date(from: DateComponents(year: 2031, month: 3, day: 4))!
        let midnight = calendar.date(from: DateComponents(year: 2031, month: 3, day: 8))!
        func journey(ending end: Date) -> PlannedJourney {
            PlannedJourney(id: UUID(), legIDs: [], destinations: [], fallbackTitle: "Trip",
                           startDate: start, endDate: end, confidence: .high)
        }
        let allDay = journey(ending: midnight).displayDateRange(calendar: calendar)
        #expect(allDay.lowerBound == start)
        #expect(allDay.upperBound == midnight.addingTimeInterval(-1))
        #expect(calendar.component(.day, from: allDay.upperBound) == 7)
        let timedEnd = midnight.addingTimeInterval(3600)
        #expect(journey(ending: timedEnd).displayDateRange(calendar: calendar).upperBound == timedEnd)
        #expect(journey(ending: start).displayDateRange(calendar: calendar) == (start..<start))
        #expect(journey(ending: start.addingTimeInterval(-3600)).displayDateRange(calendar: calendar) == (start..<start))
    }

    // MARK: - The island chain

    /// Agios Dimitrios → Cephalonia → Lefkada → Agios Dimitrios. Three stay events + three ferry
    /// legs. One carries a multiword vessel name in its "from" slot.
    private var islandHop: [PlannedTripChainer.Leg] {
        [
            leg("Boat: APOKORONAS LINES from Agios Dimitrios to Cephalonia", startDay: 0, endDay: 0.2, confidence: .medium),
            leg("Trip to Cephalonia", startDay: 0, endDay: 4),
            leg("Boat: KASSANDRA LINES from Cephalonia to Lefkada", startDay: 4, endDay: 4.1, confidence: .medium),
            leg("Trip to Lefkada", startDay: 4, endDay: 8),
            leg("Boat: SKOUROS LINES from LAVREOTIKI AKROTIRAKI to Agios Dimitrios", startDay: 8, endDay: 8.2, confidence: .medium),
            leg("Trip to Agios Dimitrios", startDay: 8, endDay: 8.5),
        ]
    }

    // MARK: - Confirmed names

    @Test func aCountryStaysOnlyWhenNoNamedPlaceLiesInIt() {
        let rome = leg("Trip to Rome", startDay: 0, endDay: 3, locality: "Rome", iso: "IT")
        let hotel = leg("Hotel booking", startDay: 0, endDay: 3, location: "Via Nazionale 22", locality: "Roma", iso: "IT")
        #expect(name([rome, hotel]) == "Rome")
        let paris = leg("Hotel booking", startDay: 3.5, endDay: 5, location: "Rue de Rivoli 1", locality: "Paris", iso: "FR")
        #expect(name([rome, paris]) == "Rome → France")
    }

    @Test func aLocalityAtHomeNamesNothing() {
        let legs = [leg("Dinner in Athens", startDay: 0, endDay: 1, location: "Plaka", locality: "Athens")]
        #expect(name(legs, homeNames: ["Athens"]) == "Upcoming Trip")
        #expect(name(legs) == "Athens")
    }

    /// A return flight whose title names no place resolves, through its
    /// airport, to home: it must not fall back to naming home's country.
    @Test func aReturnLegResolvingHomeNamesNoCountry() {
        let outbound = leg("Flight: AZ 123 from London to Rome", startDay: 0, endDay: 0.2,
                           locality: "Rome", iso: "IT")
        let back = leg("Flight: BA 456", startDay: 1.5, endDay: 1.7,
                       location: "Heathrow Airport", locality: "London", iso: "GB")
        let journeys = PlannedTripChainer.journeys(from: [outbound, back], homeNames: ["London"])
        #expect(journeys.count == 1)
        #expect(journeys.first?.titlePlaces == [.place("Rome")])
        // The chain's origin marks the return without Home data too.
        #expect(name([outbound, back]) == "Rome")
        // The location alone stating home is a return as well.
        let byLocation = leg("Flight: BA 456", startDay: 1.5, endDay: 1.7,
                             location: "London", locality: nil, iso: "GB")
        #expect(name([outbound, byLocation], homeNames: ["London"]) == "Rome")
    }

    // MARK: - Language

    /// A region that picks no shipped variant of the language keeps the
    /// language instead of falling back to English.
    @Test func displayNameKeepsALanguageWhoseRegionPicksNoVariant() {
        let unnamed = PlannedTripChainer.journeys(from: [leg("Sarah's Wedding", startDay: 0, endDay: 2, iso: nil)],
                                                  homeNames: [])[0]
        let named = PlannedTripChainer.journeys(from: [
            leg("Hotel booking", startDay: 0, endDay: 2, location: "Unter den Linden 1", locality: "Berlin", iso: "DE"),
        ], homeNames: [])[0]
        let portugueseUS = Locale(identifier: "pt_US")
        #expect(PlannedJourney.languageTag(for: portugueseUS).hasPrefix("pt-"))
        #expect(unnamed.displayName(locale: portugueseUS) == "Próxima viagem")
        #expect(named.displayName(locale: portugueseUS) == "Alemanha")
        #expect(PlannedJourney.languageTag(for: Locale(identifier: "zh_US")).hasPrefix("zh-"))
        // The widget's explicit app locale, and supported pairings, as before.
        let widgetLocale = AppLanguagePreference.locale(for: "pt-PT", regionalLocale: Locale(identifier: "en_US"))
        #expect(unnamed.displayName(locale: widgetLocale) == "Próxima viagem")
        #expect(unnamed.displayName(locale: Locale(identifier: "el_US")) == "Επερχόμενο ταξίδι")
        #expect(named.displayName(locale: english) == "Germany")
        #expect(PlannedJourney.languageTag(for: Locale(identifier: "pt_BR")) == "pt-BR")
    }

    @Test func duplicateDestinationsCollapseCaseAndDiacriticInsensitively() {
        let legs = [
            leg("Trip to Cephalónia", startDay: 0, endDay: 2),
            leg("Ferry to cephalonia", startDay: 2, endDay: 2.1),
            leg("Trip to Lefkada", startDay: 2, endDay: 5),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: [])
        #expect(journeys[0].displayName == "Cephalónia → Lefkada")
    }

    @Test func journeysAreDeterministicUnderInputShuffle() {
        // Same leg instances (same ids), different input order.
        let legs = islandHop
        let forward = PlannedTripChainer.journeys(from: legs, homeNames: [])
        let shuffled = PlannedTripChainer.journeys(from: legs.reversed(), homeNames: [])
        #expect(forward == shuffled)
    }

    @Test func confidenceIsMaxOfLegs() {
        let legs = [
            leg("Boat: KASSANDRA LINES from Cephalonia to Lefkada", startDay: 0, endDay: 0.1, confidence: .low),
            leg("Hotel: Lefkada Palace", startDay: 0, endDay: 3, confidence: .medium),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: [])
        #expect(journeys[0].confidence == .medium)
    }

    // MARK: - Chain boundaries

    /// The island hop must STILL merge with Home names set: the return
    /// ferry closes the chain, but the trailing "Trip to <home>" stay is
    /// itself home-referencing and belongs to the same journey.
    @Test func islandHopStaysOneJourneyWithHomeNames() {
        let journeys = PlannedTripChainer.journeys(from: islandHop, homeNames: ["Agios Dimitrios"])
        #expect(journeys.count == 1)
        #expect(journeys[0].displayName == "Cephalonia → Lefkada")
        #expect(journeys[0].legCount == 6)
    }

    /// Leaving from home toward a place the chain never mentioned starts a
    /// new journey even when no return event was booked.
    @Test func departingHomeAnewSplitsWithoutReturnEvent() {
        let legs = [
            leg("Trip to Portugal", startDay: 0, endDay: 5),
            leg("Drive from London to Cotswolds", startDay: 6, endDay: 6.5),
        ]
        let journeys = PlannedTripChainer.journeys(from: legs, homeNames: ["London"])
        #expect(journeys.count == 2)
        #expect(journeys[1].displayName == "Cotswolds")
    }

    // MARK: - Widget start transition

    /// A timed first leg departing before the widget's next midnight
    /// refresh gets its own "On trip" timeline entry at departure.
    @Test func startTransitionDateFallsBetweenNowAndRefresh() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func at(_ day: Int, _ hour: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 1, day: day + 6, hour: hour, second: second))!
        }
        let now = at(19, 9)
        let refresh = at(20, 0, 60)

        #expect(PlannedTripChainer.startTransitionDate(journeyStart: at(19, 14), now: now, refresh: refresh) == at(19, 14))
        #expect(PlannedTripChainer.startTransitionDate(journeyStart: now, now: now, refresh: refresh) == nil)
        #expect(PlannedTripChainer.startTransitionDate(journeyStart: at(19, 8), now: now, refresh: refresh) == nil)
        #expect(PlannedTripChainer.startTransitionDate(journeyStart: at(20, 0, 30), now: now, refresh: refresh) == at(20, 0, 30))
        #expect(PlannedTripChainer.startTransitionDate(journeyStart: at(21, 0), now: now, refresh: refresh) == nil)
    }

    // MARK: - Route extraction

    @Test func extractRouteParsesCommonShapes() {
        #expect(PlannedTripChainer.extractRoute(title: "Trip to Cephalonia").destination == "Cephalonia")
        #expect(PlannedTripChainer.extractRoute(title: "Flight to Rome!").destination == "Rome")

        let boat = PlannedTripChainer.extractRoute(title: "Boat: APOKORONAS LINES from Agios Dimitrios to Cephalonia")
        #expect(boat.origin == "Agios Dimitrios")
        #expect(boat.destination == "Cephalonia")

        // The vessel-name-in-the-from-slot case: destination still correct.
        let vessel = PlannedTripChainer.extractRoute(title: "Boat: SKOUROS LINES from LAVREOTIKI AKROTIRAKI to Agios Dimitrios")
        #expect(vessel.origin == "LAVREOTIKI AKROTIRAKI")
        #expect(vessel.destination == "Agios Dimitrios")

        // The place ends where booking detail begins.
        #expect(PlannedTripChainer.extractRoute(title: "Flight to Rome FCO A3 650").destination == "Rome")
        #expect(PlannedTripChainer.extractRoute(title: "Trip to Paris for the conference").destination == "Paris")
        #expect(PlannedTripChainer.extractRoute(title: "Trip to Lisbon (work)").destination == "Lisbon")
        #expect(PlannedTripChainer.extractRoute(title: "Train to Milano Centrale 08:15").destination == "Milano Centrale")
        #expect(PlannedTripChainer.extractRoute(title: "Flight to Rome via Munich").destination == "Rome")
        #expect(PlannedTripChainer.extractRoute(title: "Trip to Portland, Maine").destination == "Portland, Maine")
        #expect(PlannedTripChainer.extractRoute(title: "Trip to NYC").destination == "NYC")
        #expect(PlannedTripChainer.extractRoute(title: "Flight from Athens ATH to London LHR - BA 641").origin == "Athens")

        let none = PlannedTripChainer.extractRoute(title: "Team standup")
        #expect(none.origin == nil)
        #expect(none.destination == nil)
    }

    @Test func transitLegDetection() {
        #expect(PlannedTripChainer.isTransitLeg(title: "Boat: KASSANDRA LINES from Cephalonia to Lefkada"))
        #expect(PlannedTripChainer.isTransitLeg(title: "Ferry from Athens to Aegina"))
        #expect(!PlannedTripChainer.isTransitLeg(title: "Trip to Cephalonia"))
        #expect(!PlannedTripChainer.isTransitLeg(title: "Hotel: Lefkada Palace"))
    }
}
