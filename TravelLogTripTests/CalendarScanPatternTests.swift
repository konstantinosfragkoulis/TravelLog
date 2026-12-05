//
//  CalendarScanPatternTests.swift
//  TravelLogTripTests
//
//  The calendar scan's cheaper matching against what it replaced: the
//  return phrases as one alternation instead of one pattern per phrase, the
//  byte prefilter in front of the detector's keyword search, and regexes
//  stored once and read from several tasks at a time. Fictional text only.
//

import Foundation
import Testing
@testable import TravelLog

struct CalendarScanPatternTests {

    /// `saysReturnHome`'s phrase test before the alternation: one
    /// `range(of:options: .regularExpression)` per phrase.
    private static func perPhrase(_ title: String) -> Bool {
        let lower = title.lowercased()
        return CalendarLegReader.returnPhrases.contains { phrase in
            phrase.unicodeScalars.first.map(CalendarLegReader.isCJKOrArabic) == true
                ? lower.contains(phrase)
                : lower.range(of: "(^|[^\\p{L}])" + NSRegularExpression.escapedPattern(for: phrase) + "($|[^\\p{L}])",
                              options: .regularExpression) != nil
        }
    }

    /// The same phrase test through the shipped function, minus its
    /// "<mode> home" word rule (that rule runs first and is unchanged).
    private static func viaReader(_ title: String) -> Bool {
        CalendarLegReader.saysReturnHome(title)
    }

    private static let contexts: [String] = [
        "", " ", "x", "-", "(", ")", ".", "1", "\u{301}", "\u{308}", "e\u{301}", "ß", "Ω", "😀", "東",
        "\u{200B}", "\u{A0}", "\n", "é", "İ",
    ]

    /// Every phrase between the contexts above (every left context in a soak
    /// run, three otherwise), then random runs of phrases and contexts,
    /// upper-cased too.
    private static func corpus(seed: UInt64, count: Int) -> [String] {
        var rng = SplitMix64(state: seed)
        let phrases = CalendarLegReader.returnPhrases + ["retours", "backhome", "flight", "home", "return"]
        func pick<T>(_ items: [T]) -> T { items[Int(rng.next() % UInt64(items.count))] }
        var out: [String] = []
        for phrase in phrases {
            for left in TestSupport.soak ? contexts : ["", "x", "\u{301}"] {
                for right in contexts { out.append(left + phrase + right) }
            }
        }
        for _ in 0..<count {
            var text = pick(contexts)
            for _ in 0..<(1 + Int(rng.next() % 3)) { text += pick(phrases) + pick(contexts) + pick(contexts) }
            out.append(rng.next() % 4 == 0 ? text.uppercased() : text)
        }
        return out
    }

    @Test("the return-phrase alternation matches exactly when one phrase's own pattern does")
    func returnPhraseAlternationMatchesPerPhrase() {
        // The "<mode> home" rule returns true before either phrase test runs, so a
        // title it accepts says nothing about the phrases; compare the rest.
        var compared = 0, positives = 0
        for title in Self.corpus(seed: 0xCA1E_0DA4, count: TestSupport.soak ? 200_000 : 3_000) {
            let words = title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if let last = words.last, ["home", "homeward", "homebound"].contains(String(last)) { continue }
            let old = Self.perPhrase(title)
            #expect(Self.viaReader(title) == old, "\(title.debugDescription)")
            compared += 1
            if old { positives += 1 }
        }
        #expect(compared > 5_000)
        #expect(positives > 1_000)
    }

    @Test("a phrase followed by a combining mark is no match, but a later clean phrase still is")
    func combiningMarkThenCleanPhrase() {
        #expect(!CalendarLegReader.saysReturnHome("vol retour\u{301}"))
        #expect(CalendarLegReader.saysReturnHome("retour\u{301} then vol retour"))
        #expect(CalendarLegReader.saysReturnHome("Rückflug\u{301}, return flight"))
        #expect(!Self.perPhrase("vol retour\u{301}"))
        #expect(Self.perPhrase("retour\u{301} then vol retour"))
    }

    @Test("the byte prefilter never hides a keyword the search would find")
    func keywordPrefilterIsExact() {
        let needles = PlannedTripDetector.bookingKeywords + PlannedTripDetector.holidayEventPhrases
        let fillers = ["", " ", "x", "\u{301}", "\u{37E}", "\u{1FEF}", "\u{212A}", "K", "İ", "é", "ß", "😀",
                       "\u{200B}", "\u{AD}", "-", ".", "東"]
        var rng = SplitMix64(state: 0xB00C)
        func pick<T>(_ items: [T]) -> T { items[Int(rng.next() % UInt64(items.count))] }
        var checked = 0
        for _ in 0..<(TestSupport.soak ? 100_000 : 10_000) {
            var text = ""
            for _ in 0..<(1 + Int(rng.next() % 4)) {
                var piece = pick(needles)
                if rng.next() % 3 == 0, !piece.isEmpty {
                    // Something inside the keyword, or the keyword upper-cased.
                    let cut = piece.index(piece.startIndex, offsetBy: Int(rng.next() % UInt64(piece.count)))
                    piece.insert(contentsOf: pick(fillers), at: cut)
                }
                text += pick(fillers) + (rng.next() % 2 == 0 ? piece.uppercased() : piece) + pick(fillers)
            }
            let lowercased = text.lowercased()
            for needle in needles {
                let found = lowercased.contains(needle)
                #expect((PlannedTripDetector.mayContain(lowercased, needle) && found) == found,
                        "\(text.debugDescription) \(needle)")
                checked += 1
            }
        }
        #expect(checked > 100_000)
        // Needles the prefilter cannot vouch for go straight to the search.
        #expect(PlannedTripDetector.mayContain("a\u{37E}b", "a;b"))
        #expect(PlannedTripDetector.mayContain("a\u{1FEF}b", "a`b"))
        #expect(PlannedTripDetector.mayContain("ξενοδοχείο", "ξενο"))
        #expect("a\u{37E}b".contains("a;b"))
    }

    @Test("stored regexes read the same from several tasks at once")
    func storedRegexesAreSharedSafely() async {
        let start = Date(timeIntervalSince1970: 1_830_240_000)
        let titles = [
            "Flight ZZ 631 from Port Elara to Calden", "MAD-CDG", "ZZ 631 Port Elara – Calden", "Trip to Mirrow",
            "Train Port Elara to Calden", "Conference in Lantern Bay", "Mirrow 旅行", "パリ行き", "Calden uçuşu",
            "(FRA) - (JFK)", "Return flight home", "vol retour", "Booking.com reservation: Harbour Inn",
            "Public holiday", "ZZ 631 check-in",
        ]
        let codes: Set<String> = ["FRA", "JFK", "CDG", "MAD"]
        let snapshots = titles.enumerated().map { index, title in
            CalendarEventSnapshot(
                externalIdentifier: "ext\(index)", localIdentifier: "local\(index)", title: title,
                notes: "Flight ZZ \(index) departs from gate 4", locationText: nil, startDate: start,
                endDate: start.addingTimeInterval(Double(index % 3) * 86_400 + 3_600),
                isAllDay: index % 4 == 0, hasRecurrenceRules: false, isDetached: false,
                calendarTitle: "Test", calendarKind: .icloud)
        }
        let readAll: @Sendable () -> [CalendarLegReading] = { snapshots.map { CalendarLegReader.read($0, isAirportCode: { codes.contains($0) }) } }
        let detectAll: @Sendable () -> [PlannedTripDetection] = { PlannedTripDetector.detect(in: snapshots) }
        let routeAll: @Sendable () -> [String] = { titles.map { PlannedTripChainer.extractRoute(title: $0) }.map { "\($0)" } }
        // The tasks run before the serial reference, so when this test is the
        // process's first user of the stored regexes, they compile them concurrently.
        let concurrent = await withTaskGroup(of: [(readings: [CalendarLegReading], detections: [PlannedTripDetection], routes: [String])].self) { group in
            for _ in 0..<8 {
                group.addTask { (0..<25).map { _ in (readAll(), detectAll(), routeAll()) } }
            }
            return await group.reduce(into: []) { $0.append(contentsOf: $1) }
        }
        let serial = (readings: readAll(), detections: detectAll(), routes: routeAll())
        #expect(concurrent.count == 200)
        #expect(concurrent.allSatisfy {
            $0.readings == serial.readings && $0.detections == serial.detections && $0.routes == serial.routes
        })
    }
}
