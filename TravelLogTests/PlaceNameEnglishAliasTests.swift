//
//  PlaceNameEnglishAliasTests.swift
//  TravelLogTests
//
//  A city is found by its common English name through the place-name
//  table's English keys ("Seville" for Sevilla), which
//  `scripts/build-place-names.py --alias-only` adds without translations:
//  bare, beside its country, and never in place of the namesake a
//  qualifier picks; a country's name never becomes a city's. Runs against
//  the bundled Geocoder.sqlite and PlaceNames.sqlite (cities these tests
//  are about), plus an invented table for the lookup-only key.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

@MainActor
@Suite("English city names", .serialized, IsolatedCalendarDefaults())
struct PlaceNameEnglishAliasTests {

    /// GeoNames' Sevilla, ES, and Nazrēt, ET ("Adama" in English).
    private static let sevilla: Int64 = 2_510_911
    private static let adama: Int64 = 330_186

    private var geocoder: ForwardGeocoder { ForwardGeocoder.shared }

    private func offlinePlace(_ text: String) async -> ForwardGeocodedPlace? {
        guard case .resolved(let place) = await geocoder.resolveOutcome(text, allowNetwork: false) else {
            return nil
        }
        return place
    }

    // MARK: - Bundled tables

    @Test("the bundled table keys Sevilla by its English name, whatever the case")
    func bundledTableKeysSeville() {
        for name in ["Seville", "seville", " SEVILLE "] {
            #expect(PlaceNameTable.shared.cityIDs(named: name).contains(Self.sevilla), "\(name)")
        }
    }

    @Test("a bare English name finds the city, not a small namesake")
    func bareEnglishNameFindsTheCity() async throws {
        let hit = try #require(await GeocodeResolver.shared.resolveCityName("Seville"))
        #expect(hit.isoCountryCode == "ES")
        #expect(abs(hit.latitude - 37.38) < 0.1)

        let place = try #require(await offlinePlace("Seville"))
        #expect(place.isoCountryCode == "ES")
        #expect(place.locality == "Sevilla")
    }

    @Test("its country binds the English name to the city")
    func englishNameWithItsCountry() async throws {
        let place = try #require(await offlinePlace("Seville, Spain"))
        #expect(place.isoCountryCode == "ES")
        #expect(abs(place.latitude - 37.38) < 0.1)
        let hit = try #require(await GeocodeResolver.shared.resolveCityName("Seville", isoCountryCode: "ES"))
        #expect(hit.name == "Sevilla")
    }

    @Test("a US qualifier still picks the US namesake", arguments: ["Seville, Ohio", "Seville, USA"])
    func usQualifierKeepsTheNamesake(text: String) async throws {
        let place = try #require(await offlinePlace(text))
        #expect(place.isoCountryCode == "US")
        #expect(abs(place.latitude - 41.01) < 0.2)
    }

    @Test("names the table already knew still find their cities")
    func existingEnglishNamesStillWork() async throws {
        // The city table spells Rhodes "Ródos"; "Λονδίνο" is a stored Greek name.
        for (name, iso, latitude) in [("Rhodes", "GR", 36.44), ("Λονδίνο", "GB", 51.51), ("Munich", "DE", 48.14)] {
            guard let hit = await GeocodeResolver.shared.resolveCityName(name) else {
                Issue.record("\(name) did not resolve offline")
                continue
            }
            #expect(hit.isoCountryCode == iso, "\(name)")
            #expect(abs(hit.latitude - latitude) < 0.1, "\(name)")
        }
    }

    @Test("a country's name never stands for a city English calls so")
    func countryNameTakesNoAlias() async {
        // English calls Mexico City "Mexico" too.
        #expect(await GeocodeResolver.shared.resolveCityName("Mexico")?.isoCountryCode != "MX")
        #expect(await geocoder.resolveOutcome("Mexico", allowNetwork: false) == .unavailable)
    }

    @Test("a city keyed only by its English name keeps its canonical spelling in titles")
    func lookupOnlyKeyHasNoTranslation() {
        #expect(PlaceNameTable.shared.cityIDs(named: "Adama").contains(Self.adama))
        for languageTag in ["de", "fr", "ja"] {
            #expect(PlaceNameTable.shared.name(for: "Adama", isoCountryCode: "ET", languageTag: languageTag) == nil)
        }
        #expect(PlaceNameTable.shared.names(for: "Adama", isoCountryCode: "ET").isEmpty)
    }

    @Test("forward-geocode entries cached before the English keys are discarded")
    func v6CacheIsDiscarded() async throws {
        let defaults = IsolatedCalendarDefaults.current
        let stale = #"{"seville":{"place":{"latitude":41.01,"longitude":-81.86,"locality":"Seville","country":"United States","isoCountryCode":"US"},"cachedAt":780000000}}"#
        defaults.set(Data(stale.utf8), forKey: "forwardGeocodeCache_v6")

        let place = try #require(await offlinePlace("Seville"))
        #expect(place.isoCountryCode == "ES")
        #expect(defaults.data(forKey: "forwardGeocodeCache_v6") == nil)
        #expect(defaults.data(forKey: "forwardGeocodeCache_v7") != nil)
    }

    // MARK: - Invented table

    @Test("a key without names finds its city and names it nowhere")
    func keyWithoutNames() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaceNames-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, """
            CREATE TABLE place (name_key TEXT NOT NULL, iso_country TEXT NOT NULL, layer TEXT NOT NULL,
                geoname_id INTEGER NOT NULL, PRIMARY KEY (name_key, iso_country, layer)) WITHOUT ROWID;
            CREATE TABLE name (geoname_id INTEGER NOT NULL, language TEXT NOT NULL,
                name TEXT NOT NULL, PRIMARY KEY (geoname_id, language)) WITHOUT ROWID;
            INSERT INTO place VALUES ('velmora', 'QX', 'city', 1), ('velmoran', 'QX', 'city', 1),
                ('ostrel harbour', 'QX', 'city', 2);
            INSERT INTO name VALUES (1, 'de', 'Welmorn');
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let table = PlaceNameTable(url: url)

        #expect(table.cityIDs(named: "Ostrel Harbour") == [2])
        #expect(table.cityIDs(named: "OSTREL  harbour ") == [2])
        #expect(table.name(for: "Ostrel Harbour", isoCountryCode: "QX", languageTag: "de") == nil)
        #expect(table.names(for: "Ostrel Harbour", isoCountryCode: "QX").isEmpty)
        // An English key of a city with names reads them like its stored name.
        #expect(table.cityIDs(named: "Velmoran") == [1])
        #expect(table.name(for: "Velmoran", isoCountryCode: "QX", languageTag: "de") == "Welmorn")
    }
}
