//
//  TravelDayLabels.swift
//  TravelLog
//
//  The civil-day labels every trip day count reads. Foundation only, so the
//  widget extension compiles it too (the store-reading reducers live in
//  `TravelDays.swift`, app only).
//

import Foundation

/// Inclusive trip-span civil dates, shared by Stats, Passport, Siri and Wrapped.
/// Keys encode Gregorian date labels at UTC midnight, not the instant of local
/// midnight. Consumers must bucket them with `labelCalendar` even west of UTC.
nonisolated enum TravelDays {
    /// Fixed, so built once: day loops read it for every label.
    static let labelCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    static func label(for date: Date, zone: TimeZone) -> Date? {
        // A local date in the plain range is its day number: the same label
        // `Calendar` builds, without building a calendar per call.
        let localTime = date.timeIntervalSinceReferenceDate + Double(zone.secondsFromGMT(for: date))
        let dayNumber = (localTime / secondsPerDay).rounded(.down)
        // A negative time so small its quotient underflows to zero is the day before.
        if isPlain(localTime), !(dayNumber == 0 && localTime < 0) {
            return Date(timeIntervalSinceReferenceDate: dayNumber * secondsPerDay)
        }
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        return labelCalendar.date(from: local.dateComponents([.year, .month, .day], from: date))
    }

    /// Whole days from one label to another, as `labelCalendar` counts them.
    static func days(from first: Date, to last: Date) -> Int? {
        if isPlainLabel(first), isPlainLabel(last) {
            return Int((last.timeIntervalSinceReferenceDate - first.timeIntervalSinceReferenceDate) / secondsPerDay)
        }
        return labelCalendar.dateComponents([.day], from: first, to: last).day
    }

    /// The label `days` days after `label` (before it when negative), as
    /// `labelCalendar` adds them.
    static func label(_ label: Date, addingDays days: Int) -> Date? {
        let moved = label.timeIntervalSinceReferenceDate + Double(days) * secondsPerDay
        if isPlainLabel(label), isPlain(moved) { return Date(timeIntervalSinceReferenceDate: moved) }
        return labelCalendar.date(byAdding: .day, value: days, to: label)
    }

    /// The calendar year of a label, as `labelCalendar` reads it.
    static func year(ofLabel label: Date) -> Int {
        guard isPlainLabel(label) else { return labelCalendar.component(.year, from: label) }
        // Days since 1970-01-01, then Hinnant's civil_from_days (proleptic Gregorian).
        let z = Int(label.timeIntervalSinceReferenceDate / secondsPerDay) + 11_323 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        return yearOfEra + era * 400 + (monthIndex >= 10 ? 1 : 0)
    }

    private static let secondsPerDay: TimeInterval = 86_400

    /// Where day numbers and `labelCalendar` agree, checked against it in every
    /// zone: from 1582-10-15, the first Gregorian day (`Calendar` reads earlier
    /// dates as Julian), to 3000-01-01, both UTC midnights after 2001-01-01.
    private static let plainRange: Range<TimeInterval> = -13_197_600_000 ..< 31_525_372_800

    private static func isPlain(_ localTime: TimeInterval) -> Bool { plainRange.contains(localTime) }

    /// A UTC-midnight label in the plain range.
    private static func isPlainLabel(_ label: Date) -> Bool {
        let time = label.timeIntervalSinceReferenceDate
        return isPlain(time) && time.truncatingRemainder(dividingBy: secondsPerDay) == 0
    }

    /// Inclusive calendar-day span between two instants, each read in its
    /// own zone, never under one day: `Trip.inclusiveDays`, for the widget.
    static func inclusiveDays(
        from start: Date, in startZone: TimeZone,
        to end: Date, in endZone: TimeZone
    ) -> Int {
        let first = label(for: start, zone: startZone) ?? start
        let last = label(for: end, zone: endZone) ?? end
        let days = Self.days(from: first, to: last) ?? 0
        return max(1, days + 1)
    }
}
