//
//  TripSearchOwnNamesShortcutTests.swift
//  TravelLogTripTests
//
//  `TripSearchDocument.ownNames` skips its block-number pattern unless a
//  name ends in 目, 가 or ᅡ (가 written as ᄀ + ᅡ). Its names must be the
//  ones the pattern alone gave, for Latin, Japanese and Korean names with
//  every kind of space, line break and combining mark around the block.
//

import Foundation
import Testing
@testable import TravelLog

struct TripSearchOwnNamesShortcutTests {

    /// `ownNames` before the shortcut.
    private static func patternOnly(_ name: String) -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let block = trimmed.range(
            of: "([0-9０-９]+|[〇一二三四五六七八九十]+)(丁目|가)$", options: .regularExpression) else { return [trimmed] }
        let stem = String(trimmed[..<block.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.count >= 2 ? [trimmed, stem] : [trimmed]
    }

    @Test("names match the pattern's, with and without a block number")
    func matchesPattern() {
        let fixed = ["Plaka", "", " ", "渋谷一丁目", "渋谷 3丁目 ", "종로1가", "종로1\u{1100}\u{1161}", "目", "가",
                     "渋谷一丁目\u{2028}", "渋谷一丁目\u{301}", "渋谷１２丁目\n", "Placeville 2가", "十丁目"]
        for name in fixed {
            #expect(TripSearchDocument.ownNames(name) == Self.patternOnly(name), "\(name.unicodeScalars.map(\.value))")
        }
        let pieces = ["目", "가", "丁", "丁目", "1", "２", "一", "十", "〇", "渋谷", "종로", " ", "\n", "\u{2028}", "\u{85}",
                      "\u{B}", "\u{C}", "\r\n", "\u{301}", "\u{FE0F}", "a", "\u{1100}\u{1161}", "\u{1161}", "\u{3000}",
                      "\u{200B}", "\t", "😀"]
        var rng = SplitMix64(state: 0x0E_17)
        var stems = 0
        for _ in 0..<(TestSupport.soak ? 600_000 : 20_000) {
            let name = (0..<Int(rng.next() % 9)).map { _ in pieces[Int(rng.next() % UInt64(pieces.count))] }.joined()
            let expected = Self.patternOnly(name)
            if expected.count == 2 { stems += 1 }
            #expect(TripSearchDocument.ownNames(name) == expected, "\(name.unicodeScalars.map(\.value))")
        }
        #expect(stems > 50)
    }
}
