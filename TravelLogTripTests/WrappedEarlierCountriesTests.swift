//
//  WrappedEarlierCountriesTests.swift
//  TravelLogTripTests
//
//  A country visited before Travel Log is no first visit: Wrapped drops it
//  from the First Visits card and the narrative when shown.
//

import Foundation
import Testing
@testable import TravelLog

@Suite("Wrapped first visits without earlier countries")
struct WrappedEarlierCountriesTests {

    private func stats(firsts: [String]) -> WrappedStats {
        var stats = WrappedStats()
        stats.newCountryCodes = firsts
        stats.narrativeInputs = NarrativeInputs(
            year: 2030, tripDisplayNames: ["Spring"], tripStartDates: [Date(timeIntervalSince1970: 0)],
            longestTripName: "Spring", longestTripDays: 5, farthestPlaceName: nil, farthestDistanceKm: nil,
            firstTimeCountryISOCodes: firsts)
        return stats
    }

    @Test("earlier countries leave the first visits, the rest stay in order")
    func earlierCountriesAreNoFirsts() {
        let shown = stats(firsts: ["KE", "CL", "NZ"]).excludingFirstVisits(to: ["KE", "MN"])
        #expect(shown.newCountryCodes == ["CL", "NZ"])
        #expect(shown.narrativeInputs?.firstTimeCountryISOCodes == ["CL", "NZ"])
        #expect(shown.narrativeInputs?.tripDisplayNames == ["Spring"])
        #expect(shown.narrativeInputs?.longestTripDays == 5)
    }

    @Test("no earlier countries changes nothing")
    func noEarlierCountries() {
        let shown = stats(firsts: ["KE"]).excludingFirstVisits(to: [])
        #expect(shown.newCountryCodes == ["KE"])
        #expect(shown.narrativeInputs?.firstTimeCountryISOCodes == ["KE"])
    }

    @Test("every first visit earlier: no first visits left")
    func allEarlier() {
        let shown = stats(firsts: ["KE"]).excludingFirstVisits(to: ["KE"])
        #expect(shown.newCountryCodes.isEmpty)
        #expect(shown.narrativeInputs?.firstTimeCountryISOCodes.isEmpty == true)
    }
}
