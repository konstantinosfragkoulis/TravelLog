//
//  TripsListDerivationTests.swift
//  TravelLogTests
//
//  Pure static seams behind the trips-list filter-chip pickers. These used to
//  be instance computed properties re-derived on every `@Query` republish; the
//  perf pass moved them into cached @State fed by `TripsListView.computeAvailable*`
//  (mirrors the `visibleCards` pure-seam pattern). Testing the pure functions
//  pins the picker semantics (dedup, sort order, per-trip country counting)
//  without a view host.
//

import Testing
import Foundation
@testable import TravelLog

@MainActor
struct TripsListDerivationTests {

    private func date(_ year: Int, _ month: Int = 6, _ day: Int = 15) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: year, month: month, day: day))!
    }

    // MARK: - availableYears

    @Test func availableYearsEmptyInputIsEmpty() {
        #expect(TripsListView.computeAvailableYears(startDates: []).isEmpty)
    }

    @Test("the Gregorian year filter keeps 2019 trips from both sides of the Heisei/Reiwa change")
    func yearFilterKeepsGregorianYearAcrossEraChange() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let heisei = Trip(startDate: date(2019, 4, 15))
        let reiwa = Trip(startDate: date(2019, 6, 15))
        let other = Trip(startDate: date(2020))
        for trip in [heisei, reiwa, other] { context.insert(trip) }
        var filters = TripFilters()
        filters.years = [2019]

        let kept = filters.apply(to: [heisei, reiwa, other], photoService: .shared)
        #expect(kept.map(\.id) == [heisei, reiwa].map(\.id))
    }

    // MARK: - availableCountries

    @Test func availableCountriesCountsTripsNotOccurrences() {
        // GR appears in 3 trips; the trip visiting GR twice ("GR,GR") counts once.
        let result = TripsListView.computeAvailableCountries(countryCodeStrings: [
            "GR,GR", "GR,IT", "GR", "IT", "FR",
        ])
        let asDict = Dictionary(uniqueKeysWithValues: result.map { ($0.code, $0.count) })
        #expect(asDict["GR"] == 3)
        #expect(asDict["IT"] == 2)
        #expect(asDict["FR"] == 1)
    }

    @Test func availableCountriesSortedByCountThenCode() {
        let result = TripsListView.computeAvailableCountries(countryCodeStrings: [
            "GR,IT", "GR", "IT", "FR", "ES",
        ])
        // GR=2, IT=2, FR=1, ES=1 → counts desc, then ISO asc within a tie.
        #expect(result.map(\.code) == ["GR", "IT", "ES", "FR"])
    }
}
