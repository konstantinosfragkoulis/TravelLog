//
//  InternetDateTime.swift
//  TravelLog
//
//  The common RFC 3339 timestamp shape read without `ISO8601DateFormatter`,
//  which costs about 0.1 ms per call: a million-point import spent minutes
//  parsing dates. Only strings whose result is known to equal the
//  formatter's are read here; every other string returns nil and the caller
//  asks the formatters exactly as before.
//

import Foundation

nonisolated enum InternetDateTime {

    /// The date `ISO8601DateFormatter` returns for `raw` when `raw` is exactly
    /// `YYYY-MM-DDTHH:MM:SS[.F](Z|±HH:MM)`: the `.withInternetDateTime`
    /// formatter's date without a fraction, the one that adds
    /// `.withFractionalSeconds` with one (each formatter rejects the other
    /// shape). Read here only where the formatter's answer is plain: a year
    /// from 1583 (it reads earlier ones as Julian), a day the month has (it
    /// rolls 30 February over), hours to 23, minutes and seconds to 59, offset
    /// hours to 23, and one to nine fraction digits, which it truncates to
    /// milliseconds (longer fractions overflow inside it). Nil otherwise.
    static func date(_ raw: String) -> Date? {
        var raw = raw
        return raw.withUTF8 { bytes -> Date? in
            let count = bytes.count
            guard count >= 20, count <= 35,
                  bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
                  bytes[10] == UInt8(ascii: "T"), bytes[13] == UInt8(ascii: ":"),
                  bytes[16] == UInt8(ascii: ":"),
                  let century = twoDigits(bytes, 0), let yy = twoDigits(bytes, 2),
                  let month = twoDigits(bytes, 5), let day = twoDigits(bytes, 8),
                  let hour = twoDigits(bytes, 11), let minute = twoDigits(bytes, 14),
                  let second = twoDigits(bytes, 17)
            else { return nil }
            let year = century * 100 + yy
            guard year >= 1583, (1...12).contains(month), day >= 1,
                  day <= daysInMonth(month, year: year),
                  hour <= 23, minute <= 59, second <= 59
            else { return nil }

            var index = 19
            var milliseconds: Int?
            if bytes[index] == UInt8(ascii: ".") {
                index += 1
                var digits = 0, value = 0
                while index < count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
                    if digits < 3 { value = value * 10 + Int(bytes[index] - UInt8(ascii: "0")) }
                    digits += 1
                    index += 1
                }
                guard (1...9).contains(digits) else { return nil }
                for _ in digits..<max(digits, 3) { value *= 10 }
                milliseconds = value
            }

            guard index < count else { return nil }
            var offsetSeconds = 0
            switch bytes[index] {
            case UInt8(ascii: "Z"):
                index += 1
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                guard index + 6 == count, bytes[index + 3] == UInt8(ascii: ":"),
                      let offsetHours = twoDigits(bytes, index + 1),
                      let offsetMinutes = twoDigits(bytes, index + 4),
                      offsetHours <= 23, offsetMinutes <= 59
                else { return nil }
                offsetSeconds = (offsetHours * 3600 + offsetMinutes * 60)
                    * (bytes[index] == UInt8(ascii: "+") ? 1 : -1)
                index += 6
            default:
                return nil
            }
            guard index == count else { return nil }

            let seconds = daysSince1970(year: year, month: month, day: day) * 86_400
                + hour * 3600 + minute * 60 + second - offsetSeconds
            guard let milliseconds else { return Date(timeIntervalSince1970: Double(seconds)) }
            return Date(timeIntervalSince1970: Double(seconds) + Double(milliseconds) / 1000)
        }
    }

    private static func twoDigits(_ bytes: UnsafeBufferPointer<UInt8>, _ at: Int) -> Int? {
        let tens = Int(bytes[at]) - 48, ones = Int(bytes[at + 1]) - 48
        guard (0...9).contains(tens), (0...9).contains(ones) else { return nil }
        return tens * 10 + ones
    }

    private static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Days from 1970-01-01 to a proleptic Gregorian date (Hinnant's days_from_civil).
    static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
