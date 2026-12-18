//
//  CityLayoutTests.swift
//  TravelLogTests
//
//  The compact city layout (`CityLayout`, `scripts/geocoder_city_layout.py`)
//  must answer every city window exactly as the R*Tree it replaces, rows and
//  order, on the iOS SQLite the app runs. Builds both layouts in one
//  in-memory database from synthetic cities (exact-coordinate ties, both
//  hemispheres, the dateline, the poles), packing them as the script does,
//  and compares the windows the resolver, the stay areas and the airport
//  reach ask.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

struct CityLayoutTests {

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Rows of `sql` bound to `doubles`, each column as text.
    private static func rows(_ db: OpaquePointer?, _ sql: String, _ doubles: [Double] = []) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in doubles.enumerated() { sqlite3_bind_double(statement, Int32(index + 1), value) }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL: "null"
                case SQLITE_FLOAT: "\(sqlite3_column_double(statement, column).bitPattern)"
                default: sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
                }
            })
        }
        return result
    }

    /// Synthetic cities on the 1e-5 grid, a seventh of them exact ties.
    private static func cities() -> [(id: Int, lat: Double, lon: Double)] {
        var generator = SplitMix64(state: 11)
        var cities: [(id: Int, lat: Double, lon: Double)] = []
        for index in 0..<3_000 {
            let lat: Double, lon: Double
            if index % 7 == 0, let tied = cities.randomElement(using: &generator) {
                (lat, lon) = (tied.lat, tied.lon)
            } else if index % 11 == 0 {
                lat = Double(Int.random(in: -9_000_000...9_000_000, using: &generator)) / 100_000
                lon = [-180.0, 180.0, 179.99999, -179.99999].randomElement(using: &generator)!
            } else if index % 13 == 0 {
                lat = [90.0, -90.0, 89.99999, -89.99999].randomElement(using: &generator)!
                lon = Double(Int.random(in: -18_000_000...18_000_000, using: &generator)) / 100_000
            } else {
                let center = [(44.3, 12.9), (-33.9, -70.6), (0.0, 179.9)].randomElement(using: &generator)!
                lat = Double(Int((center.0 * 100_000).rounded()) + Int.random(in: -40_000...40_000, using: &generator))
                    / 100_000
                var e5 = Int((center.1 * 100_000).rounded()) + Int.random(in: -40_000...40_000, using: &generator)
                if e5 > 18_000_000 { e5 -= 36_000_000 }
                lon = Double(e5) / 100_000
            }
            cities.append((100 + index, lat, lon))
        }
        return cities
    }

    /// Both layouts in one database: `city` + `city_rtree` as the master
    /// keeps them, `city_v2` as `geocoder_city_layout.pack` writes it.
    private static func database() throws -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else { throw StoreError(message: "open") }
        try exec(db, """
            CREATE TABLE city (geoname_id INTEGER PRIMARY KEY, name TEXT NOT NULL, iso_country TEXT NOT NULL,
                               admin1_code TEXT, population INTEGER NOT NULL, lat REAL NOT NULL, lon REAL NOT NULL);
            CREATE VIRTUAL TABLE city_rtree USING rtree(geoname_id, min_lat, max_lat, min_lon, max_lon);
            CREATE TABLE city_v2 (
                cell INTEGER NOT NULL, lon_e5 INTEGER NOT NULL, geoname_id INTEGER NOT NULL,
                lat_e5 INTEGER NOT NULL, ord INTEGER NOT NULL, lat_low INTEGER NOT NULL, lon_low INTEGER NOT NULL,
                name TEXT NOT NULL, iso_country TEXT NOT NULL, admin1_code TEXT, population INTEGER NOT NULL,
                PRIMARY KEY (cell, lon_e5, geoname_id)) WITHOUT ROWID;
            """)
        for city in cities() {
            let admin = city.id % 5 == 0 ? "NULL" : "'0\(city.id % 3)'"
            try exec(db, """
                INSERT INTO city VALUES (\(city.id), 'C\(city.id % 17)', '\(city.id % 2 == 0 ? "AA" : "BB")', \(admin),
                                         \(city.id % 4 * 1_000), \(city.lat), \(city.lon));
                INSERT INTO city_rtree VALUES (\(city.id), \(city.lat), \(city.lat), \(city.lon), \(city.lon));
                """)
        }
        // The pack: leaf order, the stored minima as 0/1 steps, integer coordinates.
        let packed = try rows(db, """
            SELECT r.geoname_id, r.min_lat, r.min_lon, c.lat, c.lon, c.name, c.iso_country, c.admin1_code, c.population
            FROM city_rtree r JOIN city c ON c.geoname_id = r.geoname_id
            """)
        for (order, row) in packed.enumerated() {
            let storedLat = Double(bitPattern: UInt64(row[1])!), storedLon = Double(bitPattern: UInt64(row[2])!)
            let lat = Double(bitPattern: UInt64(row[3])!), lon = Double(bitPattern: UInt64(row[4])!)
            func low(_ value: Double, _ stored: Double) throws -> Int {
                if CityLayout.rtreeMin(value, lowered: 0) == stored { return 0 }
                if CityLayout.rtreeMin(value, lowered: 1) == stored { return 1 }
                throw StoreError(message: "R*Tree minimum \(stored) of \(value) is neither step")
            }
            let latE5 = Int((lat * 100_000).rounded()), lonE5 = Int((lon * 100_000).rounded())
            let admin = row[7] == "null" ? "NULL" : "'\(row[7])'"
            try exec(db, """
                INSERT INTO city_v2 VALUES (\((latE5 + 9_000_000) / 10_000), \(lonE5), \(row[0]), \(latE5), \(order),
                    \(try low(lat, storedLat)), \(try low(lon, storedLon)), '\(row[5])', '\(row[6])', \(admin), \(row[8]))
                """)
        }
        return db
    }

    @Test("every reader's compact window returns the R*Tree's rows in its order")
    func windowsMatchTheRTree() throws {
        let db = try Self.database()
        defer { sqlite3_close(db) }
        #expect(CityLayout.isCompact(db))
        // Asking again re-registers `rtree_min`: still compact, not a
        // busy registration read as the R*Tree layout.
        #expect(CityLayout.isCompact(db))
        let legacyColumns = "city.geoname_id, city.name, city.iso_country, city.admin1_code, city.population, city.lat, city.lon"
        let compactColumns = "city_v2.geoname_id, city_v2.name, city_v2.iso_country, city_v2.admin1_code, "
            + "city_v2.population, city_v2.lat_e5 / 100000.0, city_v2.lon_e5 / 100000.0"
        var generator = SplitMix64(state: 5)
        let cities = Self.cities()
        var compared = 0, returned = 0
        for index in 0..<1_500 {
            var lat: Double, lon: Double
            if index % 4 == 3 {
                lat = Double.random(in: -89.9...89.9, using: &generator)
                lon = Double.random(in: -180...180, using: &generator)
            } else {
                let city = cities.randomElement(using: &generator)!
                lat = city.lat + Double.random(in: -0.06...0.06, using: &generator)
                lon = city.lon + Double.random(in: -0.06...0.06, using: &generator)
            }
            // The resolver and airport reach bind a 0.05 half height in the
            // text, the stay areas 0.05 or 0.25 as ?4.
            let half = index % 3 == 0 ? 0.25 : 0.05
            let width = half / max(abs(cos(lat * .pi / 180)), 0.01)
            for segment in GeoMath.longitudeSegments(center: lon, halfWidth: min(width, 180)) {
                let bounds = [lat, segment.min, segment.max]
                let legacyLiteral = """
                    SELECT \(legacyColumns) FROM city_rtree JOIN city ON city.geoname_id = city_rtree.geoname_id
                    WHERE city_rtree.min_lat BETWEEN ?1 - \(half) AND ?1 + \(half) AND city_rtree.min_lon BETWEEN ?2 AND ?3
                    """
                let expected = try Self.rows(db, legacyLiteral, bounds)
                #expect(try Self.rows(db, CityLayout.windowSQL(columns: compactColumns, half: "\(half)"), bounds)
                        == expected, "\(bounds) ± \(half)")
                #expect(try Self.rows(db, CityLayout.windowSQL(columns: compactColumns, half: "?4"), bounds + [half])
                        == expected, "\(bounds) ± ?4 \(half)")
                compared += 1
                returned += expected.count
            }
        }
        #expect(compared >= 1_500)
        #expect(returned > 3_000, "the windows prove little: \(returned) rows")
    }

    @Test("rtreeMin rebuilds the minimum this SQLite's R*Tree stores, in no more than one extra step")
    func rtreeMinMatchesSQLite() throws {
        var db: OpaquePointer?
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else { throw StoreError(message: "open") }
        defer { sqlite3_close(db) }
        try Self.exec(db, "CREATE VIRTUAL TABLE t USING rtree(id, a, b)")
        var generator = SplitMix64(state: 9)
        var values = (0..<4_000).map { _ in Double.random(in: -180...180, using: &generator) }
        values += (0..<4_000).map { _ in Double(Int.random(in: -18_000_000...18_000_000, using: &generator)) / 100_000 }
        values += [0, 90, -90, 180, -180, 0.0746, -0.0746]
        for (index, value) in values.enumerated() {
            try Self.exec(db, "INSERT INTO t VALUES (\(index), \(value), \(value))")
        }
        for row in try Self.rows(db, "SELECT id, a FROM t") {
            let value = values[Int(row[0])!], stored = Double(bitPattern: UInt64(row[1])!)
            #expect(stored == CityLayout.rtreeMin(value, lowered: 0) || stored == CityLayout.rtreeMin(value, lowered: 1),
                    "\(value) stored as \(stored)")
            #expect(value - stored >= 0 && value - stored < 5e-5)
        }
    }
}
