//
//  OnThisDayEngineTests.swift
//  TravelLogTests
//
//  Pure-function tests for OnThisDayEngine: calendar (month, day) matching
//  across past years, interval overlap (multi-day and New-Year-spanning
//  stays), Feb-29 leap-year handling, current-year exclusion, and the
//  per-year / per-trip grouping with place dedup. No container needed —
//  the engine consumes Sendable value snapshots.
//

import Testing
import Foundation
@testable import TravelLog

struct OnThisDayEngineTests {

    /// Deterministic UTC calendar — the engine takes the calendar as a
    /// parameter precisely so tests don't depend on the host timezone.
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        Self.utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func stay(
        trip: UUID? = UUID(),
        place: String? = "Kyoto",
        start: Date,
        end: Date,
        weather: String? = nil,
        temp: Double? = nil
    ) -> OnThisDayStay {
        OnThisDayStay(
            stayID: UUID(), tripID: trip, place: place,
            startTime: start, endTime: end,
            weatherConditionRaw: weather, avgTemperatureC: temp
        )
    }

    // MARK: - Matching

    @Test("a stay ending exactly at midnight belongs to the previous day only (half-open)")
    func exactMidnightEndIsPreviousDayOnly() {
        // Ends 2023-06-10 00:00:00 — the user occupied June 9, not June 10.
        // Pre-fix `endTime >= dayStart` counted it for BOTH days.
        let s = stay(start: date(2023, 6, 9, 18), end: date(2023, 6, 10, 0))
        let onTenth = OnThisDayEngine.yearGroups(on: date(2026, 6, 10), stays: [s], calendar: Self.utc)
        #expect(onTenth.isEmpty)
        let onNinth = OnThisDayEngine.yearGroups(on: date(2026, 6, 9), stays: [s], calendar: Self.utc)
        #expect(onNinth.count == 1)
    }

    @Test("a different month/day does not match")
    func differentDayNoMatch() {
        let groups = OnThisDayEngine.yearGroups(
            on: date(2026, 6, 10),
            stays: [stay(start: date(2023, 6, 11), end: date(2023, 6, 12))],
            calendar: Self.utc
        )
        #expect(groups.isEmpty)
    }

    @Test("Feb 29 matches only in actual leap years — no Mar 1 aliasing")
    func feb29OnlyInLeapYears() {
        // 2024 is a leap year; 2023 is not. A stay on Mar 1, 2023 must NOT
        // surface for a Feb 29 query (Calendar auto-corrects Feb 29 2023 to
        // Mar 1 — the engine rejects that).
        let leapStay = stay(place: "Quito", start: date(2024, 2, 29), end: date(2024, 2, 29, 20))
        let marchStay = stay(place: "Lima", start: date(2023, 3, 1), end: date(2023, 3, 1, 20))

        let groups = OnThisDayEngine.yearGroups(
            on: date(2028, 2, 29),   // 2028 is a leap year
            stays: [leapStay, marchStay],
            calendar: Self.utc
        )
        #expect(groups.count == 1)
        #expect(groups.first?.year == 2024)
        #expect(groups.first?.trips.first?.places == ["Quito"])
    }

    // MARK: - Grouping

    @Test("repeated valid and invalid years preserve matches and cancellation checks")
    func repeatedYearIntervalsPreserveCancellation() {
        let trip = UUID()
        let invalid = stay(trip: trip, start: date(2023, 3, 1), end: date(2023, 3, 1, 20))
        let valid = stay(trip: trip, start: date(2024, 2, 29), end: date(2024, 2, 29, 20))
        let stays = [invalid, invalid, valid, valid]
        let groups = OnThisDayEngine.yearGroups(on: date(2028, 2, 29), stays: stays, calendar: Self.utc)
        #expect(groups.map(\.year) == [2024])
        #expect(groups.first?.trips.first?.stayCount == 2)
        for stopAt in [5, 9] {
            var calls = 0
            #expect(throws: CancellationError.self) {
                try OnThisDayEngine.yearGroups(on: date(2028, 2, 29), stays: stays, calendar: Self.utc) {
                    calls += 1
                    if calls == stopAt { throw CancellationError() }
                }
            }
            #expect(calls == stopAt)
        }
    }

    @Test("repeated place names within one trip dedupe; nil-trip stays form their own groups")
    func placeDedupAndNilTrips() {
        let trip = UUID()
        let stays = [
            stay(trip: trip, place: "Syros", start: date(2024, 12, 2, 8), end: date(2024, 12, 2, 10)),
            stay(trip: trip, place: "Syros", start: date(2024, 12, 2, 12), end: date(2024, 12, 2, 16)),
            stay(trip: nil, place: "Livadeiá", start: date(2024, 12, 2, 9), end: date(2024, 12, 2, 11)),
            stay(trip: nil, place: "Athens", start: date(2024, 12, 2, 13), end: date(2024, 12, 2, 15))
        ]

        let groups = OnThisDayEngine.yearGroups(on: date(2026, 12, 2), stays: stays, calendar: Self.utc)

        #expect(groups.count == 1)
        let tripGroups = groups[0].trips
        #expect(tripGroups.count == 3)
        #expect(tripGroups[0].places == ["Syros"])
        #expect(tripGroups[0].stayCount == 2)
        // Each nil-trip stay stands alone.
        #expect(tripGroups[1].places == ["Livadeiá"])
        #expect(tripGroups[2].places == ["Athens"])
    }
}

// MARK: - OnThisDayView.tripLookup

/// The view builds its trip lookup ONCE per body evaluation via this pure
/// static helper. The load-bearing rule: duplicate Trip.ids (possible under
/// CloudKit — no uniqueness constraint, no Trip deduplicator) collapse
/// first-wins instead of trapping `Dictionary(uniqueKeysWithValues:)`.
@MainActor
struct OnThisDayTripLookupTests {

    @Test("deleted Trips are omitted from the lookup")
    func deletedTripsAreOmitted() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)

        let trip = Trip(startDate: .now)
        ctx.insert(trip)
        try ctx.save()
        let tripID = trip.id

        // A pending deletion is what the `isDeleted` guard detects: a saved
        // deletion detaches the object and `isDeleted` reads false again.
        ctx.delete(trip)
        #expect(trip.isDeleted)

        let lookup = OnThisDayView.tripLookup([trip])
        #expect(lookup[tripID] == nil)
    }
}
