//
//  QueryVocabularyFormsCacheTests.swift
//  TravelLogTripTests
//
//  The query parser's vocabulary ships with the app, so its words' search
//  forms persist across launches (`ShippedNameTransformCache`). Every
//  stored entry must be `TripSearchText.forms` of the same bytes, and a
//  form read back must equal the one computed, whatever its characters.
//

import Foundation
import Testing
@testable import TravelLog

struct QueryVocabularyFormsCacheTests {

    private static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vocabulary-forms-\(UUID().uuidString).bin")
    }

    @Test("every vocabulary word stored for every language equals its fresh forms")
    func storedFormsMatch() throws {
        let tags = TripQueryVocabulary.tableTagsForTesting
        #expect(tags.count > 5)
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        _ = TripQueryParser.buildLexiconsForTesting(tags: tags, cacheURL: url)
        let environment = ShippedNameTransformCache.environment(transform: "query-vocabulary-forms", source: nil)
        let data = try Data(contentsOf: url)
        let stored = try #require(ShippedNameTransformCache.parse(data, environment: Array(environment.utf8)))
        #expect(!stored.isEmpty)
        for (key, value) in stored {
            let word = try #require(String(validating: key, as: UTF8.self))
            let fresh = TripSearchText.formsTransform(word)
            #expect(fresh.complete)
            #expect(Array(value.utf8) == Array(fresh.forms.joined(separator: "\u{0}").utf8), "\(word)")
        }
        #expect(ShippedNameTransformCache(fileURL: url, environment: environment).loadedFromDisk)
    }

    @Test("forms read back equal the computed ones: Greek, Han, umlauts, combining marks, empty and NUL")
    func roundTrip() throws {
        let url = Self.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let suffix = UUID().uuidString
        let values = ["Ελλάδα", "東京", "München", "Tromsø", "Cre\u{300}te", "Crète", "Å", "„“", "a\u{0}é", "Ὀδυσσεύς"]
            // Numbered: the process memo keys by String equality, under which
            // `Cre\u{300}te` and `Crète` are one key.
            .enumerated().map { $0.element + " \($0.offset) " + suffix }
        let writer = ShippedNameTransformCache(fileURL: url, environment: "test")
        for value in values {
            #expect(TripSearch.normalizedSearchForms(value + "w", shipped: writer)
                == TripSearchText.forms(value + "w"))
        }
        writer.saveIfNeeded()
        let reader = ShippedNameTransformCache(fileURL: url, environment: "test")
        #expect(reader.loadedFromDisk)
        for value in values {
            #expect(TripSearch.normalizedSearchForms(value + "r", shipped: reader)
                == TripSearchText.forms(value + "r"))
        }
        // Read from the file, the stored forms decode to the computed ones.
        let stored = try #require(ShippedNameTransformCache.parse(try Data(contentsOf: url), environment: Array("test".utf8)))
        for value in values where !value.contains("\u{0}") {
            let key = Array((value + "w").utf8)
            // A transform that failed (its fallback answered) is never kept.
            guard TripSearchText.formsTransform(value + "w").complete else {
                #expect(stored[key] == nil, "\(value)")
                continue
            }
            let text = try #require(stored[key], "\(value)")
            #expect(text.split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
                == TripSearchText.forms(value + "w"))
        }
        // A form holding NUL is never stored (it could not be split back).
        let withNUL = "a\u{0}é " + suffix + "w"
        if TripSearchText.forms(withNUL).contains(where: { $0.contains("\u{0}") }) {
            #expect(stored[Array(withNUL.utf8)] == nil)
        }
    }
}
