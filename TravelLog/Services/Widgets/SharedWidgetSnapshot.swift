//
//  SharedWidgetSnapshot.swift
//  TravelLog
//
//  Everything the widgets show, as the app last read it from the store. The
//  app writes it as JSON into the App Group after commits that change it
//  (`WidgetSnapshotWriter`); the widget extension reads only this file and
//  never opens the database, which lives in the app's own container: iOS
//  kills a suspended process that holds a lock on a file in a shared
//  container (0xdead10cc).
//
//  Compiled into the app and the widget extension. What depends on the clock
//  (day counts, a temporary home's dates, which planned journey is next) is
//  decided here at render time, from inputs the app read, so the widgets show
//  what they showed when they read the store themselves.
//

import Foundation

nonisolated struct SharedWidgetSnapshot: Codable, Sendable, Equatable {

    /// Bumped on an incompatible layout change: the widgets then read the
    /// file as unavailable until the app rewrites it.
    static let currentFormat = 1
    static let fileName = "WidgetSnapshot.json"

    var format = Self.currentFormat
    /// When the app read the store.
    var builtAt: Date
    /// The app language every title and journey name was resolved in.
    var languageTag: String
    /// Each section is nil when the app's read failed and no earlier value
    /// was kept: that widget renders its redacted placeholder.
    var currentTrip: CurrentTrip?
    var travelStats: TravelStats?
    var upcoming: Upcoming?

    // MARK: - Current Trip widget

    /// The Current Trip widget's candidates. Which one shows is decided at
    /// render time (`card(at:)`): a temporary home counts only inside its dates.
    struct CurrentTrip: Codable, Sendable, Equatable {
        /// The newest ongoing trip. When there is one, nothing else is read.
        var ongoingTrip: TripRecord?
        /// The temporary home that recorded the store's newest home stay
        /// (`Stay.temporaryHomeID`, never the nearest centre), whatever its dates.
        var temporaryHome: TemporaryHomeRecord?
        /// The newest completed trip.
        var completedTrip: TripRecord?
    }

    struct TripRecord: Codable, Sendable, Equatable {
        /// nil for an ongoing trip with no usable name yet; the widget then
        /// shows its own "Traveling" fallback.
        var title: String?
        var countryFlags: String
        var startDate: Date
        /// nil for an ongoing trip.
        var endDate: Date?
        /// A completed trip's `Trip.durationDays`. An ongoing trip's count
        /// is read at render time.
        var durationDays: Int?
        /// The trip's earliest and latest-ending stays' zones
        /// (`TravelDays.boundaryStays`), where its first and last days are read.
        var firstStayTimeZoneIdentifier: String?
        var lastStayTimeZoneIdentifier: String?
    }

    struct TemporaryHomeRecord: Codable, Sendable, Equatable {
        var title: String
        var countryFlags: String
        var startedAt: Date
        var endedAt: Date?
        /// Its stored zone, the one its days are read in.
        var timeZoneIdentifier: String?

        /// `TemporaryHome.isActive(at:)`: both ends inclusive.
        func isActive(at now: Date) -> Bool {
            if let endedAt, now > endedAt { return false }
            return startedAt <= now
        }
    }

    /// What the Current Trip widget shows at one instant.
    struct CurrentTripCard: Sendable, Equatable {
        /// nil for an ongoing trip with no usable name yet.
        let title: String?
        let countryFlags: String
        let startDate: Date
        let endDate: Date?
        let dayCount: Int
        let isOngoing: Bool
        /// An active temporary home the user is at, not a trip: `startDate`
        /// is its start and `dayCount` the day of the stay.
        var isTemporaryHome = false
        /// A temporary home's stored zone, the one its days are read in.
        /// nil for a trip.
        var timeZoneIdentifier: String? = nil
        /// An ongoing trip's last stay's zone, where its day count changes.
        /// Scheduling only: its dates read in the zones below.
        var dayCountTimeZoneIdentifier: String? = nil
        /// A trip's earliest and latest-ending stays' zones, where its first
        /// and last days are read, as `dayCount` reads them. nil for a
        /// temporary home, or a stay with no zone: the device's then.
        var startDayTimeZoneIdentifier: String? = nil
        var endDayTimeZoneIdentifier: String? = nil

        /// The start day as the widget prints it ("Sep 13"): a temporary
        /// home's in its stored zone, a trip's in its first stay's, else in
        /// the device's.
        func startDayText(locale: Locale) -> String {
            var style = Date.FormatStyle(locale: locale).month().day()
            if let zone = timeZoneIdentifier ?? startDayTimeZoneIdentifier {
                style.timeZone = StayTimeZone.resolve(zone)
            }
            return startDate.formatted(style)
        }

        /// A finished trip's dates as the widget prints them ("Sep 13 to 18"):
        /// each end's civil day in its stay's zone, so they agree with
        /// `dayCount` wherever the device is. nil for an ongoing one.
        func dateRangeText(locale: Locale) -> String? {
            guard let endDate else { return nil }
            let first = TravelDays.label(for: startDate, zone: StayTimeZone.resolve(startDayTimeZoneIdentifier)) ?? startDate
            let last = TravelDays.label(for: endDate, zone: StayTimeZone.resolve(endDayTimeZoneIdentifier)) ?? endDate
            var style = Date.IntervalFormatStyle(locale: locale).month().day()
            style.timeZone = TravelDays.labelCalendar.timeZone
            return DateRangeText.format(first..<max(first, last), style)
        }

        /// When the day count next changes: a minute past the next midnight
        /// of the device's calendar, or of the zone the count is read in
        /// (a temporary home's stored zone, an ongoing trip's last stay's)
        /// when its midnight comes first. A temporary home's end is the last
        /// second of a day in that zone, so this catches it too.
        func nextDayBoundary(after date: Date, deviceCalendar: Calendar = .current) -> Date {
            var calendars = [deviceCalendar]
            if let countingZone = dayCountTimeZoneIdentifier ?? timeZoneIdentifier {
                var stored = Calendar(identifier: .gregorian)
                stored.timeZone = StayTimeZone.resolve(countingZone, fallback: deviceCalendar.timeZone)
                calendars.append(stored)
            }
            let midnights = calendars.compactMap {
                $0.nextDate(after: date, matching: DateComponents(hour: 0, minute: 0, second: 0),
                            matchingPolicy: .nextTime)
            }
            return (midnights.min() ?? date.addingTimeInterval(12 * 3600 - 60)).addingTimeInterval(60)
        }
    }

    // MARK: - Travel Stats and Travel Counter widgets

    /// `Stay.widgetTravelStats`: both stats widgets read it.
    struct TravelStats: Codable, Sendable, Equatable {
        /// Tracked countries only (visited stays and completed trips'
        /// summaries), sorted. The widgets union the remembered ones
        /// (`RememberedCountriesMirror`).
        var countryCodes: [String]
        var cityCount: Int
        var tripCount: Int
        var hexCount: Int
    }

    // MARK: - Upcoming Trip widget

    /// The journey `PlannedTripChainer.nextJourney` names, worked out by the
    /// app for every instant from its read on. Between two reads the answer
    /// changes only when a leg stops counting as current, a temporary home
    /// ends or a journey starts, so the app chains the legs again at each of
    /// those instants and records where the journey named changes.
    struct Upcoming: Codable, Sendable, Equatable {
        /// The journey named at the read; nil for none.
        var journey: Journey?
        /// Later instants where the journey named changes, in order.
        var changes: [Change]

        struct Journey: Codable, Sendable, Equatable {
            /// `PlannedJourney.displayName(locale:)` in the snapshot's language.
            var name: String
            var startDate: Date
            /// The upper bound of `PlannedJourney.displayDateRange()`: an
            /// all-day leg's exclusive midnight reads as the day before.
            var displayEndDate: Date
        }

        struct Change: Codable, Sendable, Equatable {
            var date: Date
            var journey: Journey?
        }

        /// The journey named at `now`.
        func journey(at now: Date) -> Journey? {
            var named = journey
            for change in changes where change.date <= now {
                named = change.journey
            }
            return named
        }
    }
}

// MARK: - Current trip at an instant

extension SharedWidgetSnapshot.CurrentTrip {

    /// The newest ongoing trip, else the temporary home while `now` lies
    /// inside its dates, else the newest completed trip, else nil (the
    /// widget's empty state).
    func card(at now: Date) -> SharedWidgetSnapshot.CurrentTripCard? {
        if let trip = ongoingTrip {
            let dayCount = min(3_651, TravelDays.inclusiveDays(
                from: trip.startDate, in: StayTimeZone.resolve(trip.firstStayTimeZoneIdentifier),
                to: now, in: StayTimeZone.resolve(trip.lastStayTimeZoneIdentifier)))
            return SharedWidgetSnapshot.CurrentTripCard(
                title: trip.title,
                countryFlags: trip.countryFlags,
                startDate: trip.startDate,
                endDate: nil,
                dayCount: dayCount,
                isOngoing: true,
                dayCountTimeZoneIdentifier: trip.lastStayTimeZoneIdentifier,
                startDayTimeZoneIdentifier: trip.firstStayTimeZoneIdentifier
            )
        }
        if let home = temporaryHome, home.isActive(at: now) {
            let zone = StayTimeZone.resolve(home.timeZoneIdentifier)
            return SharedWidgetSnapshot.CurrentTripCard(
                title: home.title,
                countryFlags: home.countryFlags,
                startDate: home.startedAt,
                endDate: nil,
                dayCount: min(3_651, TravelDays.inclusiveDays(from: home.startedAt, in: zone, to: now, in: zone)),
                isOngoing: true,
                isTemporaryHome: true,
                timeZoneIdentifier: home.timeZoneIdentifier
            )
        }
        if let trip = completedTrip {
            return SharedWidgetSnapshot.CurrentTripCard(
                title: trip.title,
                countryFlags: trip.countryFlags,
                startDate: trip.startDate,
                endDate: trip.endDate,
                dayCount: trip.durationDays ?? 1,
                isOngoing: false,
                startDayTimeZoneIdentifier: trip.firstStayTimeZoneIdentifier,
                endDayTimeZoneIdentifier: trip.lastStayTimeZoneIdentifier
            )
        }
        return nil
    }
}

// MARK: - File

extension SharedWidgetSnapshot {

    enum ReadError: Error, Equatable {
        case unsupportedFormat(Int)
    }

    /// `Library/Application Support/WidgetSnapshot.json` in the App Group
    /// container; nil when the group is not provisioned.
    static func fileURL(appGroupIdentifier: String) -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appending(path: "Library/Application Support", directoryHint: .isDirectory)
            .appending(path: fileName, directoryHint: .notDirectory)
    }

    /// nil when the app has not written one yet. Throws on a file that does
    /// not decode or is of another format.
    static func read(from url: URL) throws -> SharedWidgetSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        guard header.format == currentFormat else { throw ReadError.unsupportedFormat(header.format) }
        return try decoder.decode(SharedWidgetSnapshot.self, from: data)
    }

    /// Replaces the file in one rename, so a reader never sees half of it.
    func write(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Dates encode as their exact `timeIntervalSinceReferenceDate`.
        try encoder.encode(self).write(
            to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private struct Header: Decodable {
        let format: Int
    }
}
