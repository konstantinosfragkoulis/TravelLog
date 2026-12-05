//
//  TripQueryVocabularyTests.swift
//  TravelLogTests
//
//  The parser's localized input vocabulary: Calendar-derived month words
//  for every app language, season/weekend/relative tables, the numeric
//  CJK and Vietnamese month patterns, and the place-name screen on filler
//  words. Words are compared the way the parser loads them (apostrophes
//  and hyphens as spaces, then `TripSearch.normalizedSearchForms`).
//

import Testing
import Foundation
@testable import TravelLog

struct TripQueryVocabularyTests {

    private static let tags = TripQueryVocabulary.supportedTags

    /// Native normalized form, prepared like the parser prepares both sides.
    private static func key(_ word: String) -> String {
        let spaced = word
            .replacingOccurrences(of: "'", with: " ")
            .replacingOccurrences(of: "’", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let form = TripSearch.normalizedSearchForms(spaced).first ?? spaced
        return form.split(separator: " ").joined(separator: " ")
    }

    private static func keys(_ words: some Sequence<String>) -> Set<String> {
        Set(words.map(key))
    }

    private static func regexCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    // MARK: - Numeric patterns

    @Test("CJK and Vietnamese numeric patterns never read 11 or 12 as 1")
    func numericPatterns() {
        typealias Pattern = TripQueryVocabulary.NumericPattern
        #expect(Self.regexCapture(Pattern.cjkYear, in: "2024年1月") == "2024")
        #expect(Self.regexCapture(Pattern.cjkYear, in: "2024 년") == "2024")
        #expect(Self.regexCapture(Pattern.cjkMonth, in: "11月") == "11")
        #expect(Self.regexCapture(Pattern.cjkMonth, in: "2024年1月") == "1")
        #expect(Self.regexCapture(Pattern.cjkMonth, in: "1월에") == "1")
        #expect(Self.regexCapture(Pattern.cjkMonth, in: "12월") == "12")
        #expect(Self.regexCapture(Pattern.vietnameseMonth, in: Self.key("tháng 12")) == "12")
        #expect(Self.regexCapture(Pattern.vietnameseMonth, in: Self.key("thg 1")) == "1")
        #expect(Self.regexCapture(Pattern.vietnameseMonth, in: Self.key("tháng 13")) == nil)
    }

    @Test("Chinese month numerals list every longer numeral before its suffix")
    func hanNumeralsLongestFirst() {
        let numerals = TripQueryVocabulary.hanMonthNumerals
        #expect(Set(numerals.map(\.month)) == Set(1...12))
        for (index, entry) in numerals.enumerated() {
            for later in numerals[(index + 1)...] {
                #expect(!later.word.hasSuffix(entry.word), "\(later.word) must precede \(entry.word)")
            }
        }
        let first = numerals.first { "十一月".hasSuffix($0.word) }
        #expect(first?.month == 11)
    }

    // MARK: - Collisions

    @Test("no word has two meanings within English plus the app language", arguments: tags)
    func noCollisionsInActiveSet(tag: String) {
        let active = TripQueryVocabulary.active(languageTag: tag)
        var monthByKey: [String: Int] = [:]
        for (word, month) in active.months {
            let key = Self.key(word)
            if let existing = monthByKey[key] {
                #expect(existing == month, "\(tag) \(word) is month \(existing) and \(month)")
            }
            monthByKey[key] = month
        }
        let months = Set(monthByKey.keys)
        var seasonByKey: [String: Set<Int>] = [:]
        for (word, set) in active.seasons {
            let key = Self.key(word)
            if let existing = seasonByKey[key] {
                #expect(existing == set, "\(tag) \(word) names two seasons")
            }
            seasonByKey[key] = set
        }
        let seasons = Set(seasonByKey.keys)
        let weekend = Self.keys(active.weekendWords)
        let filler = Self.keys(active.filler)
        let ambiguous = Self.keys(active.ambiguousFunctionWords)
        #expect(months.isDisjoint(with: seasons), "\(tag) \(months.intersection(seasons))")
        #expect(months.isDisjoint(with: weekend), "\(tag) \(months.intersection(weekend))")
        #expect(seasons.isDisjoint(with: weekend), "\(tag) \(seasons.intersection(weekend))")
        let dateWords = months.union(seasons).union(weekend)
        #expect(filler.isDisjoint(with: dateWords), "\(tag) \(filler.intersection(dateWords))")
        #expect(ambiguous.isDisjoint(with: dateWords), "\(tag) \(ambiguous.intersection(dateWords))")
        #expect(filler.isDisjoint(with: ambiguous), "\(tag) \(filler.intersection(ambiguous))")
    }

    // MARK: - Filler screen

    /// Words that start or complete real place names (Geocoder.sqlite
    /// screen): never unconditional filler in any active set.
    private static let placeWords = [
        "den", "san", "sankt", "la", "el", "le", "les", "los", "las", "al", "do", "da",
        "ha", "lan", "mai", "van", "de", "del", "di", "des", "bei", "para", "una",
        "mon", "ma", "vis", "var", "vi", "ben", "waren", "ile", "tum", "minh", "cua",
        "tai", "o", "bin", "ho",
    ]

    @Test("screened place words are never unconditional filler", arguments: tags)
    func fillerScreen(tag: String) {
        let filler = Self.keys(TripQueryVocabulary.active(languageTag: tag).filler)
        let legacyEnglish = Self.keys(TripQueryVocabulary.language("en").filler)
        for word in Self.placeWords where !legacyEnglish.contains(word) {
            #expect(!filler.contains(word), "\(tag) drops place word \(word)")
        }
    }

    @Test(
        "screened grammatical words move to the place-first set",
        arguments: [
            ("nl", "van"), ("nl", "de"), ("de", "den"), ("es", "la"), ("es", "el"),
            ("fr", "le"), ("it", "al"), ("pt-BR", "do"), ("pt-PT", "da"), ("da", "vis"),
            ("da", "var"),
            ("sv", "vi"), ("tr", "ile"), ("vi", "mình"), ("vi", "đi"), ("ko", "제"),
            ("de", "bin"), ("it", "ho"),
        ]
    )
    func ambiguousFunctionWords(tag: String, word: String) {
        let language = TripQueryVocabulary.language(tag)
        #expect(language.ambiguousFunctionWords.contains(word))
        #expect(!language.filler.contains(word))
    }

    @Test("every language has trip nouns or filler phrases", arguments: tags)
    func tripNounsPresent(tag: String) {
        let language = TripQueryVocabulary.language(tag)
        #expect(!language.tripNouns.isEmpty || !language.fillerPhrases.isEmpty)
    }

    @Test("English keeps the legacy parser vocabulary exactly")
    func englishLegacyParity() {
        let english = TripQueryVocabulary.language("en")
        #expect(english.filler == [
            "trip", "trips", "travel", "travels", "vacation", "vacations",
            "holiday", "holidays", "getaway", "getaways", "journey", "journeys",
            "visit", "visits", "visited", "went", "go", "show", "me", "all",
            "my", "i", "where", "when", "did", "was", "were",
            "in", "to", "the", "a", "an", "of", "on", "at", "from", "with",
            "during", "and", "or",
        ])
        #expect(Set(english.seasons.keys) == ["spring", "summer", "autumn", "fall", "winter"])
        let legacyMonths = [
            "january": 1, "jan": 1, "february": 2, "feb": 2, "march": 3, "mar": 3,
            "april": 4, "apr": 4, "may": 5, "june": 6, "jun": 6, "july": 7, "jul": 7,
            "august": 8, "aug": 8, "september": 9, "sept": 9, "sep": 9,
            "october": 10, "oct": 10, "november": 11, "nov": 11,
            "december": 12, "dec": 12,
        ]
        var englishMonths: [String: Int] = [:]
        for (word, month) in english.months { englishMonths[Self.key(word)] = month }
        #expect(englishMonths == legacyMonths)
        #expect(english.anchorRequiredSeasonWords.isEmpty)
        #expect(english.apostropheSuffixes == ["s"])
    }

    // MARK: - Frames and relative phrases

    @Test("frame templates split around the slot")
    func frameTemplates() {
        #expect(TripQueryVocabulary.Frame("letzten _") == .init(before: "letzten", after: ""))
        #expect(TripQueryVocabulary.Frame("_ dernier") == .init(before: "", after: "dernier"))
        #expect(TripQueryVocabulary.Frame("la _ scorsa") == .init(before: "la", after: "scorsa"))
        #expect(TripQueryVocabulary.Frame("この_") == .init(before: "この", after: ""))
        let french = TripQueryVocabulary.language("fr")
        #expect(french.lastFrames.contains(.init(before: "", after: "dernier")))
        #expect(french.thisFrames.contains(.init(before: "cet", after: "")))
    }

    @Test("merged vocabulary keeps English first and adds the app language")
    func mergedVocabulary() {
        let active = TripQueryVocabulary.active(languageTag: "de")
        #expect(active.tags == ["en", "de"])
        #expect(active.months["Mai"] == 5)
        #expect(active.months["May"] == 5)
        #expect(active.weekendWords.isSuperset(of: ["weekend", "Wochenende"]))
        #expect(TripQueryVocabulary.active(languageTag: "en") == TripQueryVocabulary.language("en"))
        #expect(TripQueryVocabulary.active(languageTag: "xx") == TripQueryVocabulary.language("en"))
    }

    // MARK: - Durations

    @Test("English number words cover one to thirty")
    func englishNumbers() {
        let words = TripQueryVocabulary.englishNumberWords
        #expect(Set(words.values) == Set(1...30))
        #expect(words["one"] == 1)
        #expect(words["twelve"] == 12)
        #expect(words["twenty-one"] == 21)
        #expect(words["twenty one"] == 21)
        #expect(words["thirty"] == 30)
        #expect(words["a"] == nil)
        #expect(words["an"] == nil)
        #expect(TripQueryVocabulary.englishDurationUnits["fortnight"] == 14)
    }

    // MARK: - Real normalization

    @Test("the vocabulary covers exactly the app languages")
    func supportedTagsMatchApp() {
        #expect(Set(Self.tags) == AppLanguagePreference.supportedTags)
    }
}
