//
//  CurrentTripWidgetTemporaryHomeTests.swift
//  TravelLogTests
//
//  The Current Trip widget shows the newest ongoing trip, else an active
//  temporary home the user is at, else the newest finished trip. "At" means
//  the newest home stay in the store is one that temporary home owns; a
//  newer stay of another category changes nothing. The card carries the
//  temporary home's stored zone and its start day is read in it. Driven
//  through the writer's section read and the card the widget picks.
//  Without a temporary home the widget reads and shows what it did before.
//  A failed read throws; it never falls through to the finished trip.
//

import Foundation
import os
import Testing
@testable import TravelLog

#if DEBUG
@MainActor
@Suite("Current Trip widget at a temporary home")
struct CurrentTripWidgetTemporaryHomeTests {

    private typealias Place = (latitude: Double, longitude: Double, h3: String)

    private let placeville: Place = (35.8, 23.9, "863f7291fffffff")
    private let elara: Place = (46.438, 2.524, "86186db2fffffff")
    /// Inside Port Elara, a few hundred metres from the declared centre.
    private let elaraFlat: Place = (46.435, 2.525, "86186db2fffffff")
    private let kostavo: Place = (46.704, 3.304, "861f94157ffffff")
    private let valdoria: Place = (34.466, -10.233, "8639a02c7ffffff")
    private let northport: Place = (44.467, 0.668, "863964037ffffff")
    private let marenza: Place = (37.619, 10.085, "86386c4e7ffffff")

    private let frenchFlag = "\u{1F1EB}\u{1F1F7}"
    private let spanishFlag = "\u{1F1EA}\u{1F1F8}"
    private let italianFlag = "\u{1F1EE}\u{1F1F9}"

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    /// Noon UTC on 8 June 2027: day 42 of a stay that began on 28 April.
    private var now: Date { date(2027, 6, 8) }

    /// Records every checked read and fails `target` when one is given.
    private func reads(
        failing target: WidgetStoreRead? = nil
    ) -> (hook: @Sendable (WidgetStoreRead) throws -> Void, log: OSAllocatedUnfairLock<[WidgetStoreRead]>) {
        let log = OSAllocatedUnfairLock(initialState: [WidgetStoreRead]())
        let hook: @Sendable (WidgetStoreRead) throws -> Void = { read in
            log.withLock { $0.append(read) }
            if read == target { throw CocoaError(.fileReadUnknown) }
        }
        return (hook, log)
    }

    /// `owner` is the temporary home its home writer recorded, as the
    /// classifier stamps a stay it makes home inside a temporary home's dates.
    @discardableResult
    private func stay(
        _ context: ModelContext, _ category: StayCategory, at place: Place,
        start: Date, trip: Trip? = nil, by owner: TemporaryHome? = nil
    ) -> Stay {
        let stay = Stay(
            startTime: start, endTime: start.addingTimeInterval(4 * 3_600),
            centroidLatitude: place.latitude, centroidLongitude: place.longitude,
            h3IndexRes6: place.h3, pingCount: 4, distanceFromHomeKm: 0, pingIDs: [],
            timeZoneIdentifier: "UTC")
        context.insert(stay)
        stay.category = category
        stay.temporaryHomeID = owner?.id
        stay.trip = trip
        return stay
    }

    @discardableResult
    private func temporaryHome(
        _ context: ModelContext, at place: Place? = nil, from start: Date, to end: Date? = nil,
        label: String = "Semester", zone: String = "Europe/Paris"
    ) -> TemporaryHome {
        let place = place ?? elara
        let row = TemporaryHome(
            label: label, latitude: place.latitude, longitude: place.longitude,
            startedAt: start, endedAt: end)
        row.locality = "Port Elara"
        row.isoCountryCode = "FR"
        row.timeZoneIdentifier = zone
        context.insert(row)
        return row
    }

    /// Placeville is home since 2020, and a Northport trip ran from 28 to 31 March 2027.
    private func seededContext() throws -> ModelContext {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        context.insert(Home(
            label: "Home", latitude: placeville.latitude, longitude: placeville.longitude,
            startedAt: date(2020, 1, 1)))
        let finished = Trip(startDate: date(2027, 3, 28))
        finished.isComplete = true
        finished.endDate = date(2027, 3, 31)
        finished.customName = "Northport"
        finished.countryCodes = "ES"
        context.insert(finished)
        stay(context, .destination, at: northport, start: date(2027, 3, 28), trip: finished)
        return context
    }

    /// What the widget showed for the seeded Northport trip before temporary homes.
    private var finishedTrip: SharedWidgetSnapshot.CurrentTripCard {
        SharedWidgetSnapshot.CurrentTripCard(
            title: "Northport", countryFlags: spanishFlag, startDate: date(2027, 3, 28),
            endDate: date(2027, 3, 31), dayCount: 4, isOngoing: false,
            startDayTimeZoneIdentifier: "UTC", endDayTimeZoneIdentifier: "UTC")
    }

    /// Reads the saved store through a fresh context into the widget
    /// snapshot's section, as the writer does, then picks the card the
    /// widget shows at `now`.
    private func snapshot(in context: ModelContext, now: Date) throws -> SharedWidgetSnapshot.CurrentTripCard? {
        try WidgetSnapshotWriter.currentTripSection(in: ModelContext(context.container), languageTag: "en")
            .card(at: now)
    }

    // MARK: - No temporary home

    @Test("with no temporary home an ongoing trip shows as before and no new read runs")
    func noTemporaryHomeOngoingTrip() throws {
        let context = try seededContext()
        let current = Trip(startDate: date(2027, 6, 6))
        current.customName = "Marenza"
        current.countryCodes = "IT"
        context.insert(current)
        stay(context, .destination, at: marenza, start: date(2027, 6, 6), trip: current)
        try context.save()

        let checked = reads()
        let found = try WidgetStoreRead.$failureForTesting.withValue(checked.hook) {
            try snapshot(in: context, now: now)
        }
        #expect(found == SharedWidgetSnapshot.CurrentTripCard(
            title: "Marenza", countryFlags: italianFlag, startDate: date(2027, 6, 6),
            endDate: nil, dayCount: 3, isOngoing: true, dayCountTimeZoneIdentifier: "UTC",
            startDayTimeZoneIdentifier: "UTC"))
        #expect(checked.log.withLock { $0 } == [.ongoingTrip])
    }

    @Test("an ongoing trip with only transit stays shows their country, not an empty flag row")
    func ongoingAllTransitTripShowsTransitFlag() throws {
        let context = try seededContext()
        let current = Trip(startDate: date(2027, 6, 6))
        context.insert(current)
        stay(context, .transit, at: marenza, start: date(2027, 6, 6), trip: current).isoCountryCode = "IT"
        try context.save()

        let found = try snapshot(in: context, now: now)
        #expect(found?.isOngoing == true)
        #expect(found?.countryFlags == italianFlag)
    }

    @Test("with no temporary home the finished trip shows as before, after one temporary-home read")
    func noTemporaryHomeFinishedTrip() throws {
        let context = try seededContext()
        // A home stay in Port Elara is the latest stay; nothing declares Port Elara.
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6))
        try context.save()

        let checked = reads()
        let found = try WidgetStoreRead.$failureForTesting.withValue(checked.hook) {
            try snapshot(in: context, now: now)
        }
        #expect(found == finishedTrip)
        #expect(checked.log.withLock { $0 } == [.ongoingTrip, .temporaryHomes, .completedTrip])
    }

    @Test("an empty store still shows nothing")
    func emptyStore() throws {
        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        #expect(try snapshot(in: context, now: now) == nil)
    }

    // MARK: - At the temporary home

    @Test("at an active temporary home with no open trip, its label, flag, day number and stored zone show",
          arguments: [nil, 150.0, 41.0] as [Double?])
    func activeTemporaryHome(endAfterDays: Double?) throws {
        let context = try seededContext()
        let start = date(2027, 4, 28)
        // 41 days after the start is `now`: the end date itself is still inside.
        let base = temporaryHome(context, from: start, to: endAfterDays.map { start.addingTimeInterval($0 * 86_400) })
        // Inserted out of order: the Port Elara stay is the latest by start time.
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        stay(context, .home, at: placeville, start: date(2027, 5, 17))
        try context.save()

        #expect(try snapshot(in: context, now: now) == SharedWidgetSnapshot.CurrentTripCard(
            title: "Semester", countryFlags: frenchFlag, startDate: start, endDate: nil,
            dayCount: 42, isOngoing: true, isTemporaryHome: true,
            timeZoneIdentifier: "Europe/Paris"))
    }

    @Test("a temporary home without a label shows its place name")
    func unlabeledTemporaryHomeShowsPlaceName() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28), label: "")
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        let found = try #require(try snapshot(in: context, now: now))
        #expect(found.title == "Port Elara")
        #expect(found.isTemporaryHome)
    }

    @Test("the day number is counted in the temporary home's stored time zone",
          arguments: [("Europe/Paris", 43), ("UTC", 42)])
    func dayNumberUsesStoredZone(zone: String, expected: Int) throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28), zone: zone)
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        // 22:30 UTC on 8 June is 00:30 on 9 June in Port Elara.
        let lateEvening = date(2027, 6, 8, hour: 22, minute: 30)
        let found = try #require(try snapshot(in: context, now: lateEvening))
        #expect(found.isTemporaryHome)
        #expect(found.dayCount == expected)
        #expect(found.timeZoneIdentifier == zone)
    }

    // MARK: - Start day

    @Test("a temporary home that starts at midnight in its own zone shows that day, in the store's own snapshot")
    func storedStartDayReadsInStoredZone() throws {
        let context = try seededContext()
        // Midnight on 10 May in Tokyo is 15:00 UTC on 9 May.
        let base = temporaryHome(context, from: date(2027, 5, 9, hour: 15), zone: "Asia/Tokyo")
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        let found = try #require(try snapshot(in: context, now: now))
        #expect(found.timeZoneIdentifier == "Asia/Tokyo")
        #expect(found.startDayText(locale: Locale(identifier: "en_US")) == "May 10")
    }

    @Test("an ongoing trip's snapshot carries no stored zone; its start day reads in its first stay's")
    func ongoingTripCarriesNoZone() throws {
        let context = try seededContext()
        let current = Trip(startDate: date(2027, 6, 6))
        current.customName = "Marenza"
        context.insert(current)
        stay(context, .destination, at: marenza, start: date(2027, 6, 6), trip: current)
        try context.save()

        let found = try #require(try snapshot(in: context, now: now))
        #expect(found.timeZoneIdentifier == nil)
        #expect(found.startDayTimeZoneIdentifier == "UTC")
        var style = Date.FormatStyle(locale: Locale(identifier: "en_US")).month().day()
        style.timeZone = TimeZone(identifier: "UTC")!
        #expect(found.startDayText(locale: Locale(identifier: "en_US")) == date(2027, 6, 6).formatted(style))
    }

    @Test("of two home stays that start at the same instant, the one with the larger id is the newest",
          arguments: [true, false])
    func latestStayTieBreaksByID(baseHasLargerID: Bool) throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        let atBase = stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        let elsewhere = stay(context, .home, at: placeville, start: date(2027, 6, 6))
        let smaller = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let larger = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        atBase.id = baseHasLargerID ? larger : smaller
        elsewhere.id = baseHasLargerID ? smaller : larger
        try context.save()

        let found = try #require(try snapshot(in: context, now: now))
        #expect(found.isTemporaryHome == baseHasLargerID)
        #expect(found.title == (baseHasLargerID ? "Semester" : "Northport"))
    }

    // MARK: - Not at the temporary home

    @Test("an open trip wins over an active temporary home the latest stay is at")
    func openTripWins() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        let current = Trip(startDate: date(2027, 6, 4))
        current.customName = "Kostavo"
        current.countryCodes = "FR"
        context.insert(current)
        stay(context, .destination, at: kostavo, start: date(2027, 6, 4), trip: current)
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        #expect(try snapshot(in: context, now: now) == SharedWidgetSnapshot.CurrentTripCard(
            title: "Kostavo", countryFlags: frenchFlag, startDate: date(2027, 6, 4),
            endDate: nil, dayCount: 5, isOngoing: true, dayCountTimeZoneIdentifier: "UTC",
            startDayTimeZoneIdentifier: "UTC"))
    }

    @Test("back at the real Home during an active temporary home, the finished trip shows")
    func latestStayAtRealHome() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        stay(context, .home, at: placeville, start: date(2027, 6, 7))
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    @Test("a newer stay that is not a home stay, with the newest home stay at the temporary home, still shows the temporary home",
          arguments: ["routine", "unclassified", "destination"])
    func latestStayNotHomeClass(categoryRaw: String) throws {
        let category = try #require(StayCategory(rawValue: categoryRaw))
        let context = try seededContext()
        let start = date(2027, 4, 28)
        let base = temporaryHome(context, from: start)
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        // The university, or an outing that made no trip: newer, near the base, not home.
        stay(context, category, at: kostavo, start: date(2027, 6, 7))
        try context.save()

        #expect(try snapshot(in: context, now: now) == SharedWidgetSnapshot.CurrentTripCard(
            title: "Semester", countryFlags: frenchFlag, startDate: start, endDate: nil,
            dayCount: 42, isOngoing: true, isTemporaryHome: true,
            timeZoneIdentifier: "Europe/Paris"))
    }

    @Test("with the newest home stay at the real Home, a newer routine stay near the temporary home still shows the finished trip")
    func newestHomeStayAtRealHomeWithNewerRoutineStay() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 5), by: base)
        stay(context, .home, at: placeville, start: date(2027, 6, 6))
        stay(context, .routine, at: kostavo, start: date(2027, 6, 7))
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    /// Days relative to `now`: ended yesterday, or starting tomorrow.
    @Test("an ended or not yet started temporary home shows the finished trip",
          arguments: [(-60.0, -1.0), (1.0, 90.0)])
    func inactiveTemporaryHome(startOffsetDays: Double, endOffsetDays: Double) throws {
        let context = try seededContext()
        let base = temporaryHome(
            context, from: now.addingTimeInterval(startOffsetDays * 86_400),
            to: now.addingTimeInterval(endOffsetDays * 86_400))
        // Recorded only when the dates cover it: the one that ended yesterday.
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6),
             by: base.isActive(at: date(2027, 6, 6)) ? base : nil)
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    @Test("a latest stay owned by an ended temporary home does not show another active one")
    func latestStayOwnedByEndedTemporaryHome() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28), to: date(2027, 6, 7))
        let next = temporaryHome(context, at: valdoria, from: date(2027, 6, 7, hour: 13), label: "Valdoria")
        next.locality = "Valdoria"
        next.isoCountryCode = "PT"
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    // MARK: - Recorded owner

    @Test("at the temporary home the widget reads no Home rows, only the newest home stay's record")
    func atTemporaryHomeReadsNoHomes() throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        let checked = reads()
        let found = try WidgetStoreRead.$failureForTesting.withValue(checked.hook) {
            try snapshot(in: context, now: now)
        }
        #expect(found?.isTemporaryHome == true)
        // The completed trip is read too: which candidate shows is decided at render time.
        #expect(checked.log.withLock { $0 } == [.ongoingTrip, .temporaryHomes, .latestHomeStay, .completedTrip])
    }

    /// Nothing recorded means a real Home made the stay home, however near
    /// the declared centre it lies; the nearest centre would hand it to the
    /// temporary home.
    @Test("a newest home stay at the temporary home's centre that nothing recorded is the real Home's")
    func unrecordedStayAtTheCentreIsTheRealHomes() throws {
        let context = try seededContext()
        temporaryHome(context, from: date(2027, 4, 28))
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6))
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    @Test("a newest home stay the temporary home recorded is its own wherever its centroid lies")
    func recordedStayFarFromTheCentreIsTheTemporaryHomes() throws {
        let context = try seededContext()
        let start = date(2027, 4, 28)
        let base = temporaryHome(context, from: start)
        // Recorded inside the declared area; its centroid sits nearer Placeville.
        stay(context, .home, at: placeville, start: date(2027, 6, 6), by: base)
        try context.save()

        #expect(try snapshot(in: context, now: now) == SharedWidgetSnapshot.CurrentTripCard(
            title: "Semester", countryFlags: frenchFlag, startDate: start, endDate: nil,
            dayCount: 42, isOngoing: true, isTemporaryHome: true,
            timeZoneIdentifier: "Europe/Paris"))
    }

    @Test("a newest home stay recorded by a removed or unsynced temporary home shows the finished trip, not another active one",
          arguments: [true, false])
    func removedOrUnsyncedOwnerShowsTheFinishedTrip(removed: Bool) throws {
        let context = try seededContext()
        temporaryHome(context, from: date(2027, 4, 28))
        let gone = temporaryHome(context, from: date(2027, 4, 28), label: "Gone")
        let stamp = stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: gone)
        if removed {
            gone.removedAt = date(2027, 6, 7)
        } else {
            context.delete(gone)
            stamp.temporaryHomeID = UUID()
        }
        try context.save()

        #expect(try snapshot(in: context, now: now) == finishedTrip)
    }

    // MARK: - Failed reads

    @Test("a failed temporary-home or newest-home-stay read throws and never shows the finished trip",
          arguments: [WidgetStoreRead.temporaryHomes, .latestHomeStay])
    func newReadFailureThrows(read: WidgetStoreRead) throws {
        let context = try seededContext()
        let base = temporaryHome(context, from: date(2027, 4, 28))
        stay(context, .home, at: elaraFlat, start: date(2027, 6, 6), by: base)
        try context.save()

        let injected = reads(failing: read)
        #expect(throws: CocoaError.self) {
            try WidgetStoreRead.$failureForTesting.withValue(injected.hook) {
                try snapshot(in: context, now: now)
            }
        }
        let checked = injected.log.withLock { $0 }
        #expect(checked.last == read)
        #expect(!checked.contains(.completedTrip))
    }
}
#endif

extension CurrentTripWidgetTemporaryHomeTests {
    /// 21:30 UTC on 29 May 2027 is 00:30 on 30 May in Placeville and 23:30 on
    /// 29 May in Port Elara: the day number changes at 22:00 UTC, an hour away,
    /// while the device's next midnight is a day away.
    @Test("a temporary home's widget entry is rebuilt at the next midnight of its stored zone when that comes before the device's, and a trip's at the device's")
    func nextDayBoundaryFollowsTheStoredZone() throws {
        var placeville = Calendar(identifier: .gregorian)
        placeville.timeZone = try #require(TimeZone(identifier: "Europe/Athens"))
        let now = date(2027, 5, 29, hour: 21, minute: 30)
        func shown(zone: String?) -> SharedWidgetSnapshot.CurrentTripCard {
            SharedWidgetSnapshot.CurrentTripCard(
                title: "Semester", countryFlags: frenchFlag, startDate: date(2027, 4, 28),
                endDate: nil, dayCount: 32, isOngoing: true,
                isTemporaryHome: zone != nil, timeZoneIdentifier: zone)
        }
        #expect(shown(zone: "Europe/Paris").nextDayBoundary(after: now, deviceCalendar: placeville)
                == date(2027, 5, 29, hour: 22, minute: 1))
        #expect(shown(zone: nil).nextDayBoundary(after: now, deviceCalendar: placeville)
                == date(2027, 5, 30, hour: 21, minute: 1))
    }

    /// An ongoing trip counts today in its last stay's zone, so its entry is
    /// rebuilt a minute after that zone's midnight when it comes before the
    /// device's. Tokyo's midnight on 9 June 2027 is 15:00 UTC, six hours
    /// before Placeville'. Havana skipped midnight on 9 March 2025 (00:00 became
    /// 01:00 EDT, 05:00 UTC): `nextDate` with `.nextTime` returns 01:00, the
    /// first instant of that day, five hours before Honolulu's midnight.
    @Test("an ongoing trip's widget entry is rebuilt at the next midnight of its last stay's zone, where its day count changes",
          arguments: [
            ("Asia/Tokyo", "Europe/Athens", false),
            ("America/Havana", "Pacific/Honolulu", true),
          ])
    func ongoingTripBoundaryFollowsTheLastStaysZone(lastZone: String, deviceZone: String, skipsMidnight: Bool) throws {
        let start = skipsMidnight ? date(2025, 3, 7) : date(2027, 6, 6)
        let now = skipsMidnight ? date(2025, 3, 8, hour: 17) : date(2027, 6, 8)
        let midnight = skipsMidnight ? date(2025, 3, 9, hour: 5) : date(2027, 6, 8, hour: 15)
        let zone = try #require(TimeZone(identifier: lastZone))
        var device = Calendar(identifier: .gregorian)
        device.timeZone = try #require(TimeZone(identifier: deviceZone))
        // The platform behaviours relied on: the zone's day changes at
        // `midnight`, and the device's own midnight comes later.
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        #expect(local.startOfDay(for: midnight) == midnight)
        #expect(local.component(.hour, from: midnight) == (skipsMidnight ? 1 : 0))
        let deviceMidnight = try #require(device.nextDate(
            after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime))
        #expect(deviceMidnight > midnight)

        let context = ModelContext(try TestSupport.makeInMemoryContainer())
        let current = Trip(startDate: start)
        current.customName = "Away"
        context.insert(current)
        stay(context, .destination, at: marenza, start: start, trip: current).timeZoneIdentifier = lastZone
        try context.save()

        let shown = try #require(try snapshot(in: context, now: now))
        #expect(shown.dayCountTimeZoneIdentifier == lastZone)
        // Its start day still reads in the device's zone.
        #expect(shown.timeZoneIdentifier == nil)
        #expect(shown.nextDayBoundary(after: now, deviceCalendar: device) == midnight.addingTimeInterval(60))
        let lastSecond = try #require(try snapshot(in: context, now: midnight.addingTimeInterval(-1)))
        let firstSecond = try #require(try snapshot(in: context, now: midnight))
        #expect(lastSecond.dayCount == shown.dayCount)
        #expect(firstSecond.dayCount == shown.dayCount + 1)
    }
}
