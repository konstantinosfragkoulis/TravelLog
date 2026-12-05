//
//  InternetDateTimeTests.swift
//  TravelLogDataTests
//
//  The importers' formatter-free timestamp reader (`InternetDateTime`)
//  against the `ISO8601DateFormatter`s it stands in front of: every string
//  it reads gets the formatter's exact date, and every string whose
//  formatter answer is irregular is left to the formatter.
//

import Foundation
import Testing
@testable import TravelLog

struct InternetDateTimeTests {

    private static func formatters() -> (plain: ISO8601DateFormatter, fractional: ISO8601DateFormatter) {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (ISO8601DateFormatter(), fractional)
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    /// Whether the fast reader agrees with the formatters on `raw`: when it
    /// reads a date, the formatter for that shape returns the same date and
    /// the other formatter none (so the parsers' formatter order is moot).
    private static func agrees(
        _ raw: String, _ f: (plain: ISO8601DateFormatter, fractional: ISO8601DateFormatter)
    ) -> Bool {
        guard let fast = InternetDateTime.date(raw) else { return true }
        let hasFraction = raw.contains(".")
        let reference = hasFraction ? f.fractional.date(from: raw) : f.plain.date(from: raw)
        let other = hasFraction ? f.plain.date(from: raw) : f.fractional.date(from: raw)
        return fast == reference && other == nil
    }

    @Test("random stamps from 1583 on read exactly as the formatters read them")
    func fuzzMatchesFormatters() {
        let f = Self.formatters()
        var rng = SplitMix64(state: 0x150_8601)
        func next(_ bound: Int) -> Int { Int(rng.next() % UInt64(bound)) }
        var read = 0
        for _ in 0..<(TestSupport.soak ? 200_000 : 20_000) {
            let year = next(3) == 0 ? 1900 + next(250) : 1583 + next(8_417)
            var raw = "\(Self.pad(year, 4))-\(Self.pad(1 + next(12), 2))-\(Self.pad(1 + next(31), 2))"
                + "T\(Self.pad(next(24), 2)):\(Self.pad(next(60), 2)):\(Self.pad(next(60), 2))"
            let digits = next(11)
            if digits > 0 { raw += "." + (0..<digits).map { _ in String(next(10)) }.joined() }
            raw += next(3) == 0
                ? "Z" : (next(2) == 0 ? "+" : "-") + Self.pad(next(24), 2) + ":" + Self.pad(next(60), 2)
            #expect(Self.agrees(raw, f), "\(raw)")
            if InternetDateTime.date(raw) != nil { read += 1 }
        }
        #expect(read > (TestSupport.soak ? 150_000 : 15_000))
    }

    @Test("every offset, and every day of edge years, reads as the formatters read it")
    func offsetsAndCalendarEdges() {
        let f = Self.formatters()
        for sign in ["+", "-"] {
            for hour in 0..<24 {
                for minute in 0..<60 {
                    let offset = sign + Self.pad(hour, 2) + ":" + Self.pad(minute, 2)
                    for raw in ["2024-02-29T12:34:56" + offset, "2024-02-29T12:34:56.7" + offset] {
                        #expect(InternetDateTime.date(raw) != nil, "\(raw)")
                        #expect(Self.agrees(raw, f), "\(raw)")
                    }
                }
            }
        }
        for year in [1583, 1600, 1700, 1899, 1900, 1969, 1970, 2000, 2038, 2100, 2400, 9999] {
            for month in 1...12 {
                for day in 1...31 {
                    let date = "\(year)-\(Self.pad(month, 2))-\(Self.pad(day, 2))"
                    for raw in [date + "T00:00:00Z", date + "T23:59:59.999Z", date + "T00:00:00.1-05:30"] {
                        #expect(Self.agrees(raw, f), "\(raw)")
                    }
                }
            }
        }
    }

    @Test("fractions keep milliseconds, truncated, as the formatter keeps them")
    func fractionDigits() {
        let f = Self.formatters()
        for digits in 1...9 {
            let raw = "2023-01-01T10:00:00." + String("987654321".prefix(digits)) + "Z"
            #expect(InternetDateTime.date(raw) != nil)
            #expect(InternetDateTime.date(raw) == f.fractional.date(from: raw), "\(raw)")
        }
        #expect(InternetDateTime.date("1969-12-31T23:59:59.999Z") == f.fractional.date(from: "1969-12-31T23:59:59.999Z"))
    }

    @Test("strings the formatters answer irregularly are left to them")
    func irregularShapesFallBack() {
        let left = [
            "2023-02-30T00:00:00Z", "2023-02-29T00:00:00Z", "1700-02-29T00:00:00Z", "2023-04-31T10:00:00Z",
            "2016-12-31T23:59:60Z", "2023-01-01T24:00:00Z", "2023-01-01t10:00:00z",
            "2023-01-01T10:00:00+0200", "2023-01-01T10:00:00+24:00", "2023-01-01T10:00:00+12:60",
            "1582-10-15T00:00:00Z", "1582-10-14T00:00:00Z", "0001-01-01T00:00:00Z",
            "2023-01-01T10:00:00.Z", "2023-01-01T10:00:00.1234567890Z", "2023-01-01T10:00:00,5Z",
            "2023-01-01 10:00:00Z", " 2023-01-01T10:00:00Z", "2023-01-01T10:00:00Z ",
            "\u{FF12}023-01-01T10:00:00Z", "2023-00-10T00:00:00Z", "2023-13-10T00:00:00Z",
            "2023-01-00T00:00:00Z", "12023-01-01T10:00:00Z", "2023-01-01T10:00Z", "2023-01-01", "",
            "1700000000000",
        ]
        for raw in left { #expect(InternetDateTime.date(raw) == nil, "\(raw)") }
    }
}
