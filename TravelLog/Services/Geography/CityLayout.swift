//
//  CityLayout.swift
//  TravelLog
//
//  The bundled geocoder's cities come in two layouts. The original keeps
//  them in `city` with a `city_rtree` R*Tree of their points; the compact one
//  (`scripts/geocoder_city_layout.py`, applied by the ship trim) keeps one
//  `city_v2` table clustered by 0.1-degree latitude cell and longitude, about
//  17 MB smaller. Readers ask `isCompact` and prepare the matching SQL; both
//  return the same rows in the same order.
//

import Foundation
import SQLite3

nonisolated enum CityLayout {

    /// True when the geocoder at `db` stores its cities compactly. Registers
    /// `rtree_min` on the connection, which the compact statements call.
    static func isCompact(_ db: OpaquePointer?) -> Bool {
        var statement: OpaquePointer?
        let found = sqlite3_prepare_v2(
            db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'city_v2'", -1, &statement, nil
        ) == SQLITE_OK && sqlite3_step(statement) == SQLITE_ROW
        // Finalized before registering: replacing a function while a
        // statement is active fails with SQLITE_BUSY (a second call).
        sqlite3_finalize(statement)
        guard found else { return false }
        return sqlite3_create_function_v2(
            db, "rtree_min", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, rtreeMinFunction, nil, nil, nil
        ) == SQLITE_OK
    }

    /// The compact form of
    /// `SELECT <columns> FROM city_rtree JOIN city ON city.geoname_id = city_rtree.geoname_id
    /// WHERE city_rtree.min_lat BETWEEN ?1 - <half> AND ?1 + <half> AND city_rtree.min_lon BETWEEN ?2 AND ?3`:
    /// the same rows in the same order. `columns` names `city_v2` columns
    /// (a coordinate as `city_v2.lat_e5 / 100000.0`).
    ///
    /// It seeks each 0.1-degree cell in the window and the longitude range,
    /// both 10 grid units wider, then applies the R*Tree's own test: the
    /// float32 it stored for each point's minimum (`rtreeMin`), compared with
    /// the query's doubles. Rows come in the R*Tree's leaf order (`ord`),
    /// so a "first row read wins" tie-break picks the same city.
    static func windowSQL(columns: String, half: String) -> String {
        windowTemplate
            .replacingOccurrences(of: "{columns}", with: columns)
            .replacingOccurrences(of: "{half}", with: half)
    }

    /// Read by `scripts/geocoder_city_layout.py`, so the trim verifier runs
    /// exactly this text: keep it free of backslashes and other braces.
    static let windowTemplate = """
        WITH RECURSIVE band(cell) AS (
            SELECT (CAST(round((?1 - {half}) * 100000) AS INTEGER) - 10 + 9000000) / 10000
            UNION ALL
            SELECT cell + 1 FROM band
            WHERE cell < (CAST(round((?1 + {half}) * 100000) AS INTEGER) + 10 + 9000000) / 10000
        )
        SELECT {columns}
        FROM band CROSS JOIN city_v2 ON city_v2.cell = band.cell
        WHERE city_v2.lon_e5 BETWEEN CAST(round(?2 * 100000) AS INTEGER) - 10
                                 AND CAST(round(?3 * 100000) AS INTEGER) + 10
          AND rtree_min(city_v2.lat_e5 / 100000.0, city_v2.lat_low) BETWEEN ?1 - {half} AND ?1 + {half}
          AND rtree_min(city_v2.lon_e5 / 100000.0, city_v2.lon_low) BETWEEN ?2 AND ?3
        ORDER BY city_v2.ord
        """

    /// The float32 the R*Tree stored for a minimum, as a double: the
    /// largest float32 not above `value`, one step lower again when `lowered`
    /// is 1. (SQLite versions round a minimum down by different rules; the
    /// pack records which value each point's R*Tree held.)
    static func rtreeMin(_ value: Double, lowered: Int64) -> Double {
        var rounded = Float(value)
        if Double(rounded) > value { rounded = rounded.nextDown }
        if lowered != 0 { rounded = rounded.nextDown }
        return Double(rounded)
    }
}

private nonisolated let rtreeMinFunction: @convention(c) (
    OpaquePointer?, Int32, UnsafeMutablePointer<OpaquePointer?>?
) -> Void = { context, count, values in
    guard count == 2, let value = values?[0], let lowered = values?[1],
          sqlite3_value_type(value) != SQLITE_NULL, sqlite3_value_type(lowered) != SQLITE_NULL else {
        sqlite3_result_null(context)
        return
    }
    sqlite3_result_double(context, CityLayout.rtreeMin(sqlite3_value_double(value), lowered: sqlite3_value_int64(lowered)))
}
