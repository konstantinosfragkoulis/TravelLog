//
//  TravelDayLabelArithmeticTests.swift
//  TravelLogTests
//
//  Day labels, day counts, day steps and label years read as day numbers,
//  against the `Calendar` reading they replace, in every known time zone:
//  from 1582-10-15 (earlier dates stay with `Calendar`, which reads them as
//  Julian) to 3000-01-01.
//

import Foundation
import Testing
@testable import TravelLog

struct TravelDayLabelArithmeticTests {

    // MARK: - The Calendar reading

    private static func calendarLabel(for date: Date, zone: TimeZone) -> Date? {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = zone
        return TravelDays.labelCalendar.date(from: local.dateComponents([.year, .month, .day], from: date))
    }

    private static func calendarInclusiveDays(_ start: Date, _ startZone: TimeZone, _ end: Date, _ endZone: TimeZone) -> Int {
        let first = calendarLabel(for: start, zone: startZone) ?? start
        let last = calendarLabel(for: end, zone: endZone) ?? end
        return max(1, (TravelDays.labelCalendar.dateComponents([.day], from: first, to: last).day ?? 0) + 1)
    }

    /// `TravelDays.labels(spans:)` before the day numbers.
    private static func calendarLabels(_ spans: [TravelDays.Span], now: Date, fallbackZone: TimeZone) -> Set<Date> {
        let calendar = TravelDays.labelCalendar
        var result = Set<Date>()
        for span in spans {
            guard span.start <= now else { continue }
            let end = min(max(span.end ?? now, span.start), now)
            guard var day = calendarLabel(for: span.start, zone: StayTimeZone.resolve(span.firstZone, fallback: fallbackZone)),
                  let endLabel = calendarLabel(for: end, zone: StayTimeZone.resolve(span.lastZone, fallback: fallbackZone))
            else { continue }
            let last = max(day, endLabel)
            if let length = calendar.dateComponents([.day], from: day, to: last).day, length > 3_650,
               let clamped = calendar.date(byAdding: .day, value: -3_650, to: last) {
                day = clamped
            }
            while day <= last {
                result.insert(day)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }
        return result
    }

    private static let cutover: TimeInterval = -13_197_600_000     // 1582-10-15
    private static let limit: TimeInterval = 31_525_372_800         // 3000-01-01

    // MARK: - Tests

    @Test("a day label is the calendar's in every zone, DST changes included")
    func labelMatchesCalendar() {
        var rng = SplitMix64(state: 0xDA75)
        let perZone = TestSupport.soak ? 400 : 30
        var checked = 0
        for identifier in TimeZone.knownTimeZoneIdentifiers {
            guard let zone = TimeZone(identifier: identifier) else { continue }
            for _ in 0..<perZone {
                let unit = Double(rng.next() % 1_000_000_000) / 1_000_000_000
                var time = Self.cutover - 2 * 86_400 + unit * (Self.limit - Self.cutover + 4 * 86_400)
                if rng.next() % 2 == 0 { time = time.rounded(.down) + [0, 0.25, 0.5, 0.999][Int(rng.next() % 4)] }
                let date = Date(timeIntervalSinceReferenceDate: time)
                #expect(TravelDays.label(for: date, zone: zone) == Self.calendarLabel(for: date, zone: zone),
                        "\(identifier) \(time)")
                checked += 1
            }
            var after = Date(timeIntervalSince1970: TestSupport.soak ? -2_208_988_800 : 946_684_800)
            var transitions = 0
            while let next = zone.nextDaylightSavingTimeTransition(after: after),
                  next.timeIntervalSince1970 < (TestSupport.soak ? 4_102_444_800 : 1_893_456_000),
                  transitions < 400 {
                for delta in [-1.0, -0.001, 0, 0.001, 1] {
                    let date = next.addingTimeInterval(delta)
                    #expect(TravelDays.label(for: date, zone: zone) == Self.calendarLabel(for: date, zone: zone),
                            "\(identifier) \(date)")
                    checked += 1
                }
                after = next
                transitions += 1
            }
        }
        #expect(checked > 10_000)
    }

    @Test("labels at the edges of the day-number range, and odd instants, are the calendar's")
    func labelEdges() {
        let zones = ["UTC", "Pacific/Kiritimati", "Pacific/Pago_Pago", "Asia/Kathmandu", "America/St_Johns",
                     "Europe/Amsterdam", "Africa/Monrovia"].compactMap(TimeZone.init(identifier:))
        var times: [TimeInterval] = [-63_145_699_200, 252_423_993_599]
        // Just before and after a local midnight, down to the smallest double.
        for zone in zones {
            let midnight = -Double(zone.secondsFromGMT(for: Date(timeIntervalSinceReferenceDate: 0)))
            for tiny in [-Double.leastNonzeroMagnitude, Double.leastNonzeroMagnitude, -1e-300, -1e-12, -0.0] {
                times.append(midnight + tiny)
            }
            times.append(midnight.nextDown)
        }
        for anchor in [Self.cutover, Self.limit] {
            for step in stride(from: -2.0 * 86_400, through: 2.0 * 86_400, by: 1_799.5) { times.append(anchor + step) }
        }
        for zone in zones {
            for time in times {
                let date = Date(timeIntervalSinceReferenceDate: time)
                #expect(TravelDays.label(for: date, zone: zone) == Self.calendarLabel(for: date, zone: zone),
                        "\(zone.identifier) \(time)")
            }
        }
    }

    @Test("day counts, day steps and label years are the calendar's")
    func labelArithmeticMatchesCalendar() {
        let calendar = TravelDays.labelCalendar
        var labels: [Date] = []
        // Daily over the Gregorian cutover and the upper edge, then a seeded spread.
        for day in -152_800 ... -152_600 { labels.append(Date(timeIntervalSinceReferenceDate: Double(day) * 86_400)) }
        for day in 364_800 ... 365_000 { labels.append(Date(timeIntervalSinceReferenceDate: Double(day) * 86_400)) }
        var rng = SplitMix64(state: 0x1ABE1)
        for _ in 0..<(TestSupport.soak ? 50_000 : 4_000) {
            labels.append(Date(timeIntervalSinceReferenceDate: (Double(rng.next() % 518_000) - 153_000) * 86_400))
        }
        // Not labels: a midday instant and a fraction keep the calendar's answers too.
        labels.append(Date(timeIntervalSinceReferenceDate: 43_200))
        labels.append(Date(timeIntervalSinceReferenceDate: -0.5))
        for (index, label) in labels.enumerated() {
            #expect(TravelDays.year(ofLabel: label) == calendar.component(.year, from: label), "\(label)")
            for days in [1, -1, 3_650, -3_650] {
                #expect(TravelDays.label(label, addingDays: days) == calendar.date(byAdding: .day, value: days, to: label),
                        "\(label) \(days)")
            }
            let other = labels[(index * 7 + 3) % labels.count]
            #expect(TravelDays.days(from: label, to: other) == calendar.dateComponents([.day], from: label, to: other).day,
                    "\(label) \(other)")
        }
    }

    @Test("trip day labels, year counts and inclusive day counts are the calendar's")
    func reducersMatchCalendar() {
        var rng = SplitMix64(state: 0x5_9A45)
        let zones = ["Europe/Athens", "America/Los_Angeles", "Pacific/Apia", "Asia/Kolkata", "Pacific/Chatham",
                     "Australia/Lord_Howe", "Not/AZone"]
        let fallback = TimeZone(identifier: "Europe/Athens")!
        let now = Date(timeIntervalSinceReferenceDate: 820_000_000)
        var spans: [TravelDays.Span] = []
        for index in 0..<(TestSupport.soak ? 5_000 : 400) {
            let start = Date(timeIntervalSinceReferenceDate: -100_000_000 + Double(rng.next() % 950_000_000))
            let length = index % 50 == 0
                ? Double(rng.next() % 5_000) * 86_400 : Double(rng.next() % (40 * 86_400))
            spans.append(TravelDays.Span(
                start: start, end: index % 17 == 0 ? nil : start.addingTimeInterval(length),
                firstZone: rng.next() % 5 == 0 ? nil : zones[Int(rng.next() % UInt64(zones.count))],
                lastZone: rng.next() % 5 == 0 ? nil : zones[Int(rng.next() % UInt64(zones.count))]))
        }
        let labels = TravelDays.labels(spans: spans, now: now, fallbackZone: fallback, checkCancellation: {})
        #expect(labels == Self.calendarLabels(spans, now: now, fallbackZone: fallback))
        #expect(labels.count > 1_000)
        for year in 1997...2027 {
            #expect(TravelDays.count(labels, inYear: year)
                    == labels.count { TravelDays.labelCalendar.component(.year, from: $0) == year })
        }
        for span in spans {
            let startZone = StayTimeZone.resolve(span.firstZone, fallback: fallback)
            let endZone = StayTimeZone.resolve(span.lastZone, fallback: fallback)
            let end = span.end ?? now
            let expected = Self.calendarInclusiveDays(span.start, startZone, end, endZone)
            #expect(TravelDays.inclusiveDays(from: span.start, in: startZone, to: end, in: endZone) == expected)
            #expect(Trip.inclusiveDays(from: span.start, in: startZone, to: end, in: endZone) == expected)
        }
    }
}
