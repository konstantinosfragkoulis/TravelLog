//
//  StayAreaNameCacheTests.swift
//  TravelLogTripTests
//
//  `StayAreaTable` keeps the region names' normalized forms on disk
//  (`ShippedNameTransformCache`). For every region in the shipped geocoder
//  the keys must equal those built by transforming each name afresh, on the
//  launch that writes the file and on one that reads it.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

struct StayAreaNameCacheTests {

    @Test("every region name in the shipped database: the persisted forms and keys equal fresh normalization")
    func shippedRegionKeysMatch() throws {
        let shipped = try #require(Bundle.main.url(forResource: "Geocoder", withExtension: "sqlite"))
        var db: OpaquePointer?
        try #require(sqlite3_open_v2("file:\(shipped.path)?immutable=1", &db,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "SELECT iso_country, admin1_code, name FROM admin1_name", -1,
                                        &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        // As `prepare()` built the keys before the cache.
        var names: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let iso = sqlite3_column_text(statement, 0), let code = sqlite3_column_text(statement, 1),
                  let name = sqlite3_column_text(statement, 2) else { continue }
            names[String(cString: iso) + "|" + String(cString: code)] = String(cString: name)
        }
        let expected = Set(names.map { key, name in
            String(key.prefix { $0 != "|" }) + "|" + TripTitleStore.normalizedPlaceName(name)
        })
        let nonASCII = names.values.filter { !$0.utf8.allSatisfy { $0 < 0x80 } }
        #expect(nonASCII.count > 100)

        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("region-place-names-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cold = StayAreaTable(url: shipped, nameCacheURL: cacheURL)
        cold.prepare()
        #expect(cold.regionKeysForTesting == expected)
        let cache = ShippedNameTransformCache(
            fileURL: cacheURL,
            environment: ShippedNameTransformCache.environment(transform: "region-place-names", source: shipped))
        #expect(cache.loadedFromDisk)
        for name in nonASCII {
            let stored = cache.value(name) { _ in ("<missing>", false) }
            #expect(Array(stored.utf8) == Array(TripTitleStore.normalizedPlaceName(name).utf8), "\(name)")
        }
        #expect(cache.misses == 0)
        let warm = StayAreaTable(url: shipped, nameCacheURL: cacheURL)
        warm.prepare()
        #expect(warm.regionKeysForTesting == expected)
        // Without a cache file location the table transforms as before.
        let plain = StayAreaTable(url: shipped)
        plain.prepare()
        #expect(plain.regionKeysForTesting == expected)
    }
}
