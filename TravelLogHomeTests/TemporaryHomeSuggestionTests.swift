//
//  TemporaryHomeSuggestionTests.swift
//  TravelLogTests
//
//  "Living in Port Elara for now?": which trips ask, what the question
//  prefills, and that Not Now is remembered on this device without changing
//  which trips are candidates. Everything is in UTC unless a stay names its
//  own zone, and expected values are written out by hand. The per-trip
//  suggestion cache (its key, the stays and declarations fingerprints, hits
//  and misses) is covered at the end.
//

import CoreLocation
import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Temporary home suggestion")
struct TemporaryHomeSuggestionTests {

    private typealias Place = (lat: Double, lon: Double)
    private typealias TripStay = TemporaryHomeFormSheet.Prefill.TripStay

    private let elara: Place = (46.536, 2.521)
    /// About 341 m from `elara`.
    private let flat: Place = (46.538, 2.524)
    /// About 2.6 km from `elara`, in the same city.
    private let campus: Place = (46.515, 2.538)
    private let kostavo: Place = (46.704, 3.304)
    private let marenza: Place = (37.651, 10.118)
    private let northport: Place = (44.472, 0.741)

    private let utc = TimeZone(secondsFromGMT: 0)!

    private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func label(_ year: Int, _ month: Int, _ day: Int) -> Date {
        TravelDays.labelCalendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func tripStay(
        at place: Place, from start: Date, to end: Date, city: String? = nil, country: String? = nil,
        zone: String? = "UTC", id: UUID = UUID(), destination: Bool = true, airport: Bool = false
    ) -> TripStay {
        TripStay(
            id: id, start: start, end: end, latitude: place.lat, longitude: place.lon,
            isDestination: destination, isAirport: airport,
            locality: city, isoCountryCode: country, timeZoneIdentifier: zone)
    }

    /// A semester begun on 22 December: a night in Marenza on the way, then
    /// Port Elara from 23 December, at the flat from 2 January.
    private var semesterStays: [TripStay] {
        [
            tripStay(at: marenza, from: at(2025, 12, 22, 8), to: at(2025, 12, 23, 8), city: "Marenza", country: "IT"),
            tripStay(at: elara, from: at(2025, 12, 23, 10), to: at(2025, 12, 30, 18), city: "Port Elara", country: "FR"),
            tripStay(at: flat, from: at(2026, 1, 2, 21), to: at(2026, 1, 10, 8), city: "Port Elara", country: "FR"),
        ]
    }

    private func anchor(from start: Date, to end: Date? = nil) -> HomeAnchor {
        HomeAnchor(
            id: UUID(), kind: .temporary, label: "", latitude: elara.lat, longitude: elara.lon,
            radiusKm: 25, locality: nil, isoCountryCode: nil, startedAt: start, endedAt: end)
    }

    private func candidate(
        name: String? = nil, start: Date, end: Date? = nil, complete: Bool = false,
        stays: [TripStay], declarations: [HomeAnchor] = [], now: Date
    ) -> TemporaryHomeSuggestion.Candidate? {
        TemporaryHomeSuggestion.candidate(
            tripID: UUID(), customName: name, startDate: start, endDate: end, isComplete: complete,
            stays: stays, temporaryHomes: declarations, now: now, timeZone: utc)
    }

    // MARK: - Ongoing trips

    @Test("an open trip of 20 days that lives in Port Elara asks about Port Elara, prefilled from the arrival there with the end open")
    func openSemesterIsACandidate() throws {
        let found = try #require(candidate(
            name: "Semester", start: at(2025, 12, 22, 8), stays: semesterStays, now: at(2026, 1, 10, 12)))
        #expect(found.placeName == "Port Elara")
        #expect(found.isOngoing)
        #expect(found.prefill.name == "Semester")
        // The arrival in Port Elara, not the night in Marenza on the way.
        #expect(found.prefill.since == at(2025, 12, 23, 10))
        #expect(found.prefill.until == nil)
        // The strongest 1 km cluster in the city: the first stay and the flat, 341 m apart.
        let pin = try #require(found.prefill.coordinate)
        #expect(abs(pin.latitude - (elara.lat + flat.lat) / 2) < 1e-6)
    }

    @Test("an open trip asks from its 14th civil day, not on its 13th")
    func openTripNeedsFourteenDays() {
        let start = at(2025, 12, 22, 8)
        // 22 December to 3 January is 13 civil days; to 4 January is 14.
        #expect(candidate(start: start, stays: semesterStays, now: at(2026, 1, 3, 23)) == nil)
        #expect(candidate(start: start, stays: semesterStays, now: at(2026, 1, 4, 0)) != nil)
    }

    @Test("a live temporary home that covers the open trip's start or today means no question")
    func coveringDeclarationSilencesAnOpenTrip() {
        let start = at(2025, 12, 22, 8)
        let now = at(2026, 1, 10, 12)
        #expect(candidate(start: start, stays: semesterStays,
                          declarations: [anchor(from: at(2025, 12, 22, 0), to: at(2025, 12, 26, 23))], now: now) == nil)
        #expect(candidate(start: start, stays: semesterStays,
                          declarations: [anchor(from: at(2026, 1, 8, 0))], now: now) == nil)
        // One that covers neither, a past one, changes nothing.
        #expect(candidate(start: start, stays: semesterStays,
                          declarations: [anchor(from: at(2025, 6, 21, 0), to: at(2025, 10, 20, 23))], now: now) != nil)
    }

    // MARK: - Completed trips

    @Test("a completed trip asks from 28 civil days, prefilled from the arrival to the last stay in the place")
    func completedTripNeedsTwentyEightDays() throws {
        let start = at(2025, 12, 22, 8)
        let stays = semesterStays
        // 22 December to 17 January is 27 civil days.
        #expect(candidate(start: start, end: at(2026, 1, 17, 20), complete: true,
                          stays: stays, now: at(2026, 2, 19)) == nil)
        let found = try #require(candidate(start: start, end: at(2026, 1, 18, 9), complete: true,
                                           stays: stays, now: at(2026, 2, 19)))
        #expect(!found.isOngoing)
        #expect(found.prefill.since == at(2025, 12, 23, 10))
        #expect(found.prefill.until == at(2026, 1, 10, 8))
    }

    @Test("a temporary home that covers the middle of a completed trip means no question")
    func coveringDeclarationSilencesACompletedTrip() {
        let start = at(2025, 12, 22, 8)
        let end = at(2026, 2, 20, 8)
        #expect(candidate(start: start, end: end, complete: true, stays: semesterStays,
                          declarations: [anchor(from: at(2026, 1, 10, 0), to: at(2026, 1, 25, 23))],
                          now: at(2026, 2, 25)) == nil)
        // Covering only its first days: the middle, 21 January, is not covered.
        #expect(candidate(start: start, end: end, complete: true, stays: semesterStays,
                          declarations: [anchor(from: at(2025, 12, 22, 0), to: at(2025, 12, 31, 23))],
                          now: at(2026, 2, 25)) != nil)
    }

    // MARK: - Evidence

    @Test("a dorm and a campus 2.6 kilometres apart are one city that outweighs a longer hotel stay elsewhere, and the pin is the dorm")
    func cityGroupsSeveralClusters() throws {
        var stays: [TripStay] = []
        for day in [2, 4, 6, 8] {
            // Nights at the dorm: 12 hours each, 48 in all.
            stays.append(tripStay(at: elara, from: at(2025, 12, 22, 20).addingTimeInterval(Double(day - 1) * 86_400), to: at(2025, 12, 22, 8).addingTimeInterval(Double(day + 1 - 1) * 86_400),
                                  city: "Port Elara", country: "FR"))
            // Days on campus: 9 hours each, 36 in all.
            stays.append(tripStay(at: campus, from: at(2025, 12, 22, 9).addingTimeInterval(Double(day + 1 - 1) * 86_400), to: at(2025, 12, 22, 18).addingTimeInterval(Double(day + 1 - 1) * 86_400),
                                  city: "Port Elara", country: "FR"))
        }
        // One 60-hour hotel stay in Kostavo: more than either cluster alone.
        stays.append(tripStay(at: kostavo, from: at(2025, 12, 31, 12), to: at(2026, 1, 3, 0), city: "Kostavo", country: "FR"))

        let found = try #require(candidate(start: at(2025, 12, 22, 8), stays: stays, now: at(2026, 1, 10)))
        #expect(found.placeName == "Port Elara")
        let pin = try #require(found.prefill.coordinate)
        #expect(abs(pin.latitude - elara.lat) < 1e-6)
        #expect(abs(pin.longitude - elara.lon) < 1e-6)
        // "Set Up a Temporary Home…" reads the same place.
        let prefill = TemporaryHomeFormSheet.Prefill.forTrip(
            customName: nil, startDate: at(2025, 12, 22, 8), endDate: nil, isComplete: false, stays: stays)
        #expect(prefill.coordinate?.latitude == pin.latitude)
        #expect(prefill.since == at(2025, 12, 23, 20))

        // Without the city the same stays group by 1 km clusters, and Kostavo's hotel wins.
        let unplaced = stays.map {
            TripStay(id: $0.id, start: $0.start, end: $0.end, latitude: $0.latitude, longitude: $0.longitude,
                     isDestination: true, isAirport: false)
        }
        let place = try #require(TemporaryHomeSuggestion.dominantPlace(unplaced))
        #expect(place.locality == nil)
        #expect(abs(place.pin.latitude - kostavo.lat) < 1e-6)
    }

    @Test("stays with no city still ask, by 1 km cluster, about \"here\"")
    func unplacedStaysAskAboutHere() throws {
        let stays = semesterStays.map {
            TripStay(id: $0.id, start: $0.start, end: $0.end, latitude: $0.latitude, longitude: $0.longitude,
                     isDestination: true, isAirport: false)
        }
        let found = try #require(candidate(start: at(2025, 12, 22, 8), stays: stays, now: at(2026, 1, 10, 12)))
        #expect(found.placeName == nil)
        #expect(found.prefill.since == at(2025, 12, 23, 10))
    }

    // MARK: - Stored trips and Not Now

    @Test("a stored open trip asks; a removed temporary home over it does not silence it; a live one does; Not Now is remembered and leaves it a candidate")
    func storedTripAndDismissal() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let trip = Trip(startDate: at(2025, 12, 22, 8))
        trip.customName = "Semester"
        context.insert(trip)
        for row in semesterStays {
            let stay = Stay(
                startTime: row.start, endTime: row.end,
                centroidLatitude: row.latitude, centroidLongitude: row.longitude,
                h3IndexRes6: "", pingCount: 4, distanceFromHomeKm: 0, pingIDs: [],
                timeZoneIdentifier: row.timeZoneIdentifier)
            stay.category = .destination
            stay.locality = row.locality
            stay.isoCountryCode = row.isoCountryCode
            context.insert(stay)
            stay.trip = trip
        }
        let removed = TemporaryHome(label: "", latitude: elara.lat, longitude: elara.lon,
                                    startedAt: at(2025, 12, 22, 0))
        removed.removedAt = at(2025, 12, 31)
        context.insert(removed)
        try context.save()
        let now = at(2026, 1, 10, 12)

        let rows = try context.fetch(FetchDescriptor<TemporaryHome>())
        let found = try #require(TemporaryHomeSuggestion.candidate(for: trip, temporaryHomes: rows, now: now))
        #expect(found.tripID == trip.id)
        #expect(found.placeName == "Port Elara")
        #expect(found.prefill.name == "Semester")
        #expect(found.prefill.since == at(2025, 12, 23, 10))

        let suite = "TemporaryHomeSuggestionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!TemporaryHomeSuggestion.isDismissed(trip.id, defaults: defaults))
        TemporaryHomeSuggestion.dismiss(trip.id, defaults: defaults)
        #expect(TemporaryHomeSuggestion.isDismissed(trip.id, defaults: defaults))
        // Not Now hides the line; the trip stays a candidate (no demotion tip for it).
        #expect(TemporaryHomeSuggestion.candidate(for: trip, temporaryHomes: rows, now: now) == found)

        let live = TemporaryHome(label: "", latitude: elara.lat, longitude: elara.lon,
                                 startedAt: at(2025, 12, 22, 0))
        context.insert(live)
        try context.save()
        let withLive = try context.fetch(FetchDescriptor<TemporaryHome>())
        #expect(TemporaryHomeSuggestion.candidate(for: trip, temporaryHomes: withLive, now: now) == nil)
    }

    @Test("Not Now keeps the latest 200 trips on this device and forgets the oldest")
    func dismissalsArePruned() throws {
        let suite = "TemporaryHomeSuggestionTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ids = (0..<201).map { _ in UUID() }
        for id in ids { TemporaryHomeSuggestion.dismiss(id, defaults: defaults) }
        #expect(!TemporaryHomeSuggestion.isDismissed(ids[0], defaults: defaults))
        #expect(ids.dropFirst().allSatisfy { TemporaryHomeSuggestion.isDismissed($0, defaults: defaults) })
        #expect(defaults.stringArray(forKey: TemporaryHomeSuggestion.dismissalsKey)?.count == 200)
        // Answering again moves a trip to the newest end.
        TemporaryHomeSuggestion.dismiss(ids[1], defaults: defaults)
        TemporaryHomeSuggestion.dismiss(UUID(), defaults: defaults)
        #expect(TemporaryHomeSuggestion.isDismissed(ids[1], defaults: defaults))
        #expect(!TemporaryHomeSuggestion.isDismissed(ids[2], defaults: defaults))
    }
}

// MARK: - Suggestion cache and fingerprints

extension TemporaryHomeSuggestionTests {

    private typealias Suggestion = TemporaryHomeSuggestion

    /// A 2025 date in UTC, moved 273 days later unless `shiftDates` is false.
    private func fixtureDate(_ month: Int, _ day: Int, _ hour: Int = 12, shiftDates: Bool = true) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar.date(from: DateComponents(year: 2025, month: month, day: day, hour: hour))!
            .addingTimeInterval(shiftDates ? 23_587_200 : 0)
    }

    private func declarationAnchor(id: UUID = UUID(), from start: Date, to end: Date? = nil) -> HomeAnchor {
        HomeAnchor(
            id: id, kind: .temporary, label: "", latitude: 46.463, longitude: 2.5,
            radiusKm: 25, locality: nil, isoCountryCode: nil, startedAt: start, endedAt: end)
    }

    /// A cache-fixture destination stay in Port Elara (unlabeled id, unlike
    /// `tripStay(at:from:to:)` above); each argument is one field the evaluation reads.
    private func tripStay(
        _ id: UUID, start: Date? = nil, end: Date? = nil, latitude: Double = 46.463,
        longitude: Double = 2.5, isDestination: Bool = true, isAirport: Bool = false,
        locality: String? = "Port Elara", country: String? = "FR", zone: String? = "Europe/Paris"
    ) -> TripStay {
        TripStay(id: id, start: start ?? fixtureDate(9, 2, 8), end: end ?? fixtureDate(9, 9, 8),
                 latitude: latitude, longitude: longitude, isDestination: isDestination,
                 isAirport: isAirport, locality: locality, isoCountryCode: country,
                 timeZoneIdentifier: zone)
    }

    /// `stays` is a `staysFingerprint` value.
    private func key(
        tripID: UUID, name: String? = nil, end: Date? = nil, complete: Bool = false,
        stays: Int = 0, declarations: Int = 0, now: Date? = nil, zone: TimeZone? = nil,
        shiftDates: Bool = true
    ) -> Suggestion.CacheKey {
        Suggestion.cacheKey(
            tripID: tripID, customName: name, startDate: fixtureDate(9, 1, 8, shiftDates: shiftDates), endDate: end,
            isComplete: complete, declarations: declarations,
            now: now ?? fixtureDate(9, 20, 12, shiftDates: shiftDates), timeZone: zone ?? utc, staysFingerprint: stays)
    }

    @Test("the cache key holds through the day and moves with the trip, its stays, the declarations and the civil day in the given zone")
    func cacheKeyFollowsItsInputs() throws {
        let trip = UUID()
        let base = key(tripID: trip, shiftDates: false)
        #expect(key(tripID: trip, now: fixtureDate(9, 20, 0, shiftDates: false), shiftDates: false) == base)
        #expect(key(tripID: trip, now: fixtureDate(9, 20, 23, shiftDates: false), shiftDates: false) == base)
        #expect(key(tripID: trip, now: fixtureDate(9, 21, 0, shiftDates: false), shiftDates: false) != base)
        // These September UTC times share a day in UTC and cross midnight in Port Elara.
        let elara = try #require(TimeZone(identifier: "Europe/Paris"))
        #expect(key(tripID: trip, now: fixtureDate(9, 20, 23, shiftDates: false), shiftDates: false) == key(tripID: trip, now: fixtureDate(9, 20, 21, shiftDates: false), shiftDates: false))
        #expect(key(tripID: trip, now: fixtureDate(9, 20, 23, shiftDates: false), zone: elara, shiftDates: false)
                != key(tripID: trip, now: fixtureDate(9, 20, 21, shiftDates: false), zone: elara, shiftDates: false))
        #expect(key(tripID: UUID(), shiftDates: false) != base)
        #expect(key(tripID: trip, name: "Semester", shiftDates: false) != base)
        #expect(key(tripID: trip, end: fixtureDate(9, 30, shiftDates: false), complete: true, shiftDates: false) != base)
        #expect(key(tripID: trip, declarations: 1, shiftDates: false) != base)

        // Its stays through their fingerprint: another stay, one fewer
        // destination, a later end.
        let ids = [UUID(), UUID(), UUID()]
        let three = ids.map { tripStay($0) }
        func keyOf(_ stays: [TripStay]) -> Suggestion.CacheKey {
            key(tripID: trip, stays: Suggestion.staysFingerprint(stays), shiftDates: false)
        }
        #expect(keyOf(three.reversed()) == keyOf(three))
        #expect(keyOf(three + [tripStay(UUID())]) != keyOf(three))
        #expect(keyOf([tripStay(ids[0], isDestination: false), three[1], three[2]]) != keyOf(three))
        #expect(keyOf([three[0], three[1], tripStay(ids[2], end: fixtureDate(9, 20, 9))]) != keyOf(three))
    }

    @Test("a zone change that keeps today's midnight is still a miss: a stay with no zone of its own reads its overnights in the evaluation's zone")
    func cacheKeyFollowsTheZone() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let laPaz = try #require(TimeZone(identifier: "America/La_Paz"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        func on(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: hour, minute: minute)))
        }
        let now = try on(10, 6, 12)
        let tripID = UUID()
        let start = try on(1, 1, 0)
        let end = try on(2, 15, 0)
        // 06:45 to 07:15 UTC holds 03:00 in La Paz (UTC-4) but not in New
        // York (UTC-5 in January); both zones start 6 October at 04:00 UTC.
        let stays = try [2, 10, 18].map { day in
            TripStay(id: UUID(), start: try on(1, day, 6, 45), end: try on(1, day, 7, 15),
                     latitude: 46.463, longitude: 2.5, isDestination: true, isAirport: false,
                     locality: "Port Elara", isoCountryCode: "FR", timeZoneIdentifier: nil)
        }
        func cacheKey(_ zone: TimeZone) -> Suggestion.CacheKey {
            Suggestion.cacheKey(
                tripID: tripID, customName: nil, startDate: start, endDate: end, isComplete: true,
                declarations: 0, now: now, timeZone: zone,
                staysFingerprint: Suggestion.staysFingerprint(stays))
        }
        #expect(cacheKey(newYork).day == cacheKey(laPaz).day)

        var cache = Suggestion.Cache()
        func ask(in zone: TimeZone) -> Suggestion.Candidate? {
            cache.candidate(for: cacheKey(zone)) {
                Suggestion.candidate(
                    tripID: tripID, customName: nil, startDate: start, endDate: end, isComplete: true,
                    stays: stays, temporaryHomes: [], now: now, timeZone: zone)
            }
        }
        #expect(ask(in: newYork) == nil)
        #expect(ask(in: laPaz)?.placeName == "Port Elara")
        #expect(ask(in: newYork) == nil)
    }

    @Test("the stays fingerprint ignores order, of two copies of one stay too, and moves with every stay field the evaluation reads, so a synced move or rename of a stay is a cache miss")
    func staysFingerprintFollowsWhatTheEvaluationReads() {
        let (a, b) = (UUID(), UUID())
        let base = Suggestion.staysFingerprint([tripStay(a), tripStay(b)])
        #expect(Suggestion.staysFingerprint([tripStay(b), tripStay(a)]) == base)
        // One stay per field the evaluation reads, each `a` but for that field.
        let changed: [TripStay] = [
            tripStay(UUID()), tripStay(a, start: fixtureDate(9, 2, 9)), tripStay(a, end: fixtureDate(9, 9, 9)),
            tripStay(a, latitude: 46.473), tripStay(a, longitude: 2.509),
            tripStay(a, isDestination: false), tripStay(a, isAirport: true),
            tripStay(a, locality: "Mirrow"), tripStay(a, locality: nil), tripStay(a, country: "NL"),
            tripStay(a, zone: nil),
        ]
        for stay in changed {
            #expect(Suggestion.staysFingerprint([stay, tripStay(b)]) != base)
        }
        // Two copies of `a` give one value in either order, whatever field tells them apart.
        for copy in changed where copy.id == a {
            #expect(Suggestion.staysFingerprint([tripStay(a), copy])
                    == Suggestion.staysFingerprint([copy, tripStay(a)]))
        }
    }

    @Test("the declarations fingerprint ignores order and follows ids and dates, never Homes")
    func declarationsFingerprint() {
        let a = declarationAnchor(from: fixtureDate(9, 1))
        let b = declarationAnchor(from: fixtureDate(2, 1), to: fixtureDate(6, 30))
        #expect(Suggestion.declarationsFingerprint([a, b]) == Suggestion.declarationsFingerprint([b, a]))
        #expect(Suggestion.declarationsFingerprint([a]) != Suggestion.declarationsFingerprint([a, b]))
        let ended = declarationAnchor(id: a.id, from: fixtureDate(9, 1), to: fixtureDate(12, 20))
        #expect(Suggestion.declarationsFingerprint([ended]) != Suggestion.declarationsFingerprint([a]))
        let home = HomeAnchor(
            id: UUID(), kind: .home, label: "", latitude: 35.796, longitude: 23.902, radiusKm: 25,
            locality: nil, isoCountryCode: nil, startedAt: fixtureDate(1, 1), endedAt: nil)
        #expect(Suggestion.declarationsFingerprint([a, home]) == Suggestion.declarationsFingerprint([a]))
    }

    @Test("a stored trip whose stays change is evaluated again: a base stay set to transit ends the question")
    func storedTripReevaluatesOnChange() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let trip = Trip(startDate: fixtureDate(9, 1, 8))
        context.insert(trip)
        var stays: [Stay] = []
        for (start, end) in [(fixtureDate(9, 2, 10), fixtureDate(9, 9, 18)), (fixtureDate(9, 12, 21), fixtureDate(9, 20, 8))] {
            let stay = Stay(
                startTime: start, endTime: end, centroidLatitude: 46.464, centroidLongitude: 2.502,
                h3IndexRes6: "", pingCount: 4, distanceFromHomeKm: 0, pingIDs: [],
                timeZoneIdentifier: "UTC")
            stay.category = .destination
            stay.locality = "Port Elara"
            stay.isoCountryCode = "FR"
            context.insert(stay)
            stay.trip = trip
            stays.append(stay)
        }
        try context.save()
        let now = fixtureDate(9, 20, 12)
        #expect(Suggestion.candidate(for: trip, temporaryHomes: [], now: now)?.placeName == "Port Elara")
        #expect(Suggestion.candidate(for: trip, temporaryHomes: [], now: now)?.placeName == "Port Elara")
        for stay in stays { stay.category = .transit }
        try context.save()
        #expect(Suggestion.candidate(for: trip, temporaryHomes: [], now: now) == nil)
    }
}
