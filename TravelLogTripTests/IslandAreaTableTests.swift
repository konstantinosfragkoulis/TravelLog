//
//  IslandAreaTableTests.swift
//  TravelLogTests
//
//  `IslandAreaTable`: nothing is read before `prepare()` (the off-main
//  index build calls it), then a stored name finds its island by display
//  name or by the Latin form of a non-ASCII one, the one the stay stands on
//  when several share it. A throwaway database with invented square islands.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

struct IslandAreaTableTests {

    private static func square(lon: Double, lat: Double, size: Double) -> Data {
        var data = Data([0x01])
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func f64(_ value: Double) { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        u32(3); u32(1); u32(5)
        for (x, y) in [(lon, lat), (lon + size, lat), (lon + size, lat + size), (lon, lat + size), (lon, lat)] {
            f64(x); f64(y)
        }
        return data
    }

    /// Islands: 1 "Big Isle" (1°), 2 "Big Isle" (0.1°), 3 local-only "Κάλος" (0.2°).
    private func makeTable() throws -> (IslandAreaTable, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("islands-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
            CREATE TABLE island (osm_id INTEGER PRIMARY KEY, name TEXT NOT NULL, name_en TEXT, wkb BLOB NOT NULL)
            """, nil, nil, nil) == SQLITE_OK)
        let rows: [(Int64, String, String?, Data)] = [
            (1, "Big Isle", "Big Isle", Self.square(lon: 12.0, lat: 44.0, size: 1)),
            (2, "Megalo", "Big Isle", Self.square(lon: 13.0, lat: 44.0, size: 0.1)),
            (3, "Κάλος", nil, Self.square(lon: 14.0, lat: 44.0, size: 0.2)),
        ]
        for (id, name, english, wkb) in rows {
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(db, "INSERT INTO island VALUES (?1, ?2, ?3, ?4)", -1, &statement, nil)
                == SQLITE_OK)
            let transient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
            sqlite3_bind_int64(statement, 1, id)
            sqlite3_bind_text(statement, 2, name, -1, transient)
            if let english { sqlite3_bind_text(statement, 3, english, -1, transient) } else { sqlite3_bind_null(statement, 3) }
            _ = wkb.withUnsafeBytes { sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32(wkb.count), transient) }
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            sqlite3_finalize(statement)
        }
        // The ground lookup: island 1 at (44.5, 12.5), island 2 at (44.05, 13.05).
        let table = IslandAreaTable(url: url) { _, longitude in [12.5: 1, 13.05: 2][longitude] }
        return (table, url)
    }

    @Test("before prepare nothing is known; after it names find their island, a shared one where the stay stands")
    func lookups() throws {
        let (table, url) = try makeTable()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(!table.isPrepared)
        #expect(table.areaKm2(named: "Big Isle", latitude: 44.5, longitude: 12.5) == nil)
        table.prepare()
        #expect(table.isPrepared)
        let big = try #require(table.areaKm2(named: "Big Isle", latitude: 44.5, longitude: 12.5))
        #expect(big > 8_000 && big < 9_500)
        let islet = try #require(table.areaKm2(named: "Big Isle", latitude: 44.05, longitude: 13.05))
        #expect(islet > 80 && islet < 100)
        // A stay on neither island of a shared name: unknown, not the largest.
        #expect(table.areaKm2(named: "Big Isle", latitude: 44.3, longitude: 12.9) == nil)
        let small = try #require(table.areaKm2(named: "Κάλος", latitude: 44.3, longitude: 12.9))
        #expect(small > 300 && small < 400)
        // A stay stores a non-ASCII name in Latin letters.
        #expect(table.areaKm2(named: "Kalos", latitude: 44.3, longitude: 12.9) == small)
        #expect(table.areaKm2(named: "Megalo", latitude: 44.05, longitude: 13.05) == nil)
        #expect(table.areaKm2(named: "Nowhere Isle", latitude: 44.3, longitude: 12.9) == nil)
    }

    @Test("a missing database prepares to an empty table")
    func missingDatabase() {
        let table = IslandAreaTable(url: URL(fileURLWithPath: "/nonexistent/islands.sqlite"))
        table.prepare()
        #expect(table.isPrepared)
        #expect(table.areaKm2(named: "Big Isle", latitude: 44.5, longitude: 12.5) == nil)
    }

    // MARK: - Persistent Latin forms

    private static func temporaryCacheURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("island-latin-\(UUID().uuidString).bin")
    }

    private static func environment(_ url: URL) -> String {
        ShippedNameTransformCache.environment(transform: "island-latin", source: url)
    }

    @Test("every island name in the shipped database: the persisted Latin forms and table equal fresh transliteration")
    func shippedDatabaseLatinFormsMatch() throws {
        let shipped = try #require(Bundle.main.url(forResource: "Geocoder", withExtension: "sqlite"))
        // The table as `prepare()` built it before the cache: every
        // non-ASCII display name transliterated now.
        var db: OpaquePointer?
        try #require(sqlite3_open_v2("file:\(shipped.path)?immutable=1", &db,
                                     SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(db, "SELECT osm_id, name, name_en FROM island", -1, &statement, nil)
            == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var expected: [String: [Int64]] = [:]
        var nonASCII: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            let local = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let english = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
            let display = english.isEmpty ? local : english
            guard !display.isEmpty else { continue }
            expected[display, default: []].append(id)
            if !display.utf8.allSatisfy({ $0 < 0x80 }) {
                nonASCII.append(display)
                let latin = display.toLatinAscii
                if latin != display { expected[latin, default: []].append(id) }
            }
        }
        #expect(nonASCII.count > 1_000)

        let cacheURL = Self.temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        // First launch: transliterates and writes the file.
        let cold = IslandAreaTable(url: shipped, latinCacheURL: cacheURL) { _, _ in nil }
        cold.prepare()
        #expect(cold.namesForTesting == expected)
        // Every name's stored form is the fresh one, byte for byte.
        let cache = ShippedNameTransformCache(fileURL: cacheURL, environment: Self.environment(shipped))
        #expect(cache.loadedFromDisk)
        for name in nonASCII {
            let stored = cache.value(name) { _ in ("<missing>", false) }
            #expect(Array(stored.utf8) == Array(name.toLatinAscii.utf8), "\(name)")
        }
        #expect(cache.misses == 0)
        // A later launch reads the file and builds the same table.
        let warm = IslandAreaTable(url: shipped, latinCacheURL: cacheURL) { _, _ in nil }
        warm.prepare()
        #expect(warm.namesForTesting == expected)
    }

    @Test("a later launch reads the stored forms; a corrupt, truncated or foreign file is rebuilt")
    func cacheFileLifecycle() throws {
        let (plain, url) = try makeTable()
        defer { try? FileManager.default.removeItem(at: url) }
        plain.prepare()
        let expected = plain.namesForTesting
        #expect(expected["Kalos"] == [3])
        let cacheURL = Self.temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        func prepared() -> [String: [Int64]] {
            let table = IslandAreaTable(url: url, latinCacheURL: cacheURL) { _, _ in nil }
            table.prepare()
            return table.namesForTesting
        }
        let environment = Array(Self.environment(url).utf8)

        // Missing: built and written.
        #expect(prepared() == expected)
        let written = try Data(contentsOf: cacheURL)
        #expect(ShippedNameTransformCache.parse(written, environment: environment) == [Array("Κάλος".utf8): "Kalos"])

        // Present and matching: read, not transliterated (a planted form shows).
        try ShippedNameTransformCache.serialize([Array("Κάλος".utf8): "Planted"], environment: environment)
            .write(to: cacheURL)
        #expect(prepared()["Planted"] == [3])

        // Another environment, garbage, a flipped byte or a cut file: rebuilt.
        let foreign = ShippedNameTransformCache.serialize(
            [Array("Κάλος".utf8): "Planted"], environment: Array("another OS".utf8))
        var flipped = written
        flipped[flipped.count / 2] ^= 0x20
        for bad in [foreign, Data("garbage".utf8), flipped, written.prefix(written.count - 3), Data()] {
            try bad.write(to: cacheURL)
            #expect(prepared() == expected)
            let rebuilt = try Data(contentsOf: cacheURL)
            #expect(ShippedNameTransformCache.parse(rebuilt, environment: environment)
                == [Array("Κάλος".utf8): "Kalos"])
        }
    }

    @Test("stored forms are keyed by exact bytes and a failed transform is never kept")
    func cacheKeysAndFailures() throws {
        let cacheURL = Self.temporaryCacheURL()
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let precomposed = "Cr\u{E8}te", decomposed = "Cre\u{300}te"
        #expect(precomposed == decomposed)
        let cache = ShippedNameTransformCache(fileURL: cacheURL, environment: "test")
        #expect(cache.value(precomposed) { _ in ("A", true) } == "A")
        #expect(cache.value(decomposed) { _ in ("B", true) } == "B")
        #expect(cache.value("Ψαρά") { _ in ("fallback", false) } == "fallback")
        cache.saveIfNeeded()
        let reread = ShippedNameTransformCache(fileURL: cacheURL, environment: "test")
        #expect(reread.loadedFromDisk)
        #expect(reread.value(precomposed) { _ in ("X", true) } == "A")
        #expect(reread.value(decomposed) { _ in ("X", true) } == "B")
        #expect(reread.misses == 0)
        #expect(reread.value("Ψαρά") { _ in ("Psara", true) } == "Psara")
        #expect(reread.misses == 1)
        #expect(!ShippedNameTransformCache(fileURL: cacheURL, environment: "other").loadedFromDisk)
    }
}
