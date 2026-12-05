//
//  GeocoderFuaNearbyPlanTests.swift
//  TravelLogTests
//
//  The nearby-FUA (gravity) statement lets the R*Tree window drive its plan
//  (`+fua.stay_iso`) and orders by `efua_id`. Against the bundled database it
//  must return exactly the rows, in exactly the order, of the statement it
//  replaced, whose plan the `stay_iso` index drove. Round-coordinate grids over
//  large and small countries.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

struct GeocoderFuaNearbyPlanTests {

    private static let select = """
        SELECT fua.name, fua.uc_pop_2015,
               (fua_rtree.min_lat + fua_rtree.max_lat) * 0.5 AS cy,
               (fua_rtree.min_lon + fua_rtree.max_lon) * 0.5 AS cx,
               fua.iso_country
        FROM fua_rtree
        JOIN fua ON fua.efua_id = fua_rtree.efua_id
        WHERE fua_rtree.min_lat <= ?1 + 0.5 AND fua_rtree.max_lat >= ?1 - 0.5
          AND fua_rtree.min_lon <= ?3 AND fua_rtree.max_lon >= ?2

        """
    /// The statement before the plan fix: the `stay_iso` index drives.
    private static let indexDriven = select + "  AND fua.stay_iso = ?4"
    /// `GeocodeResolver`'s `stmtFuaNearby`.
    private static let windowDriven = select + "  AND +fua.stay_iso = ?4\nORDER BY fua.efua_id"

    private struct Row: Equatable {
        let name: String?
        let population: Int64
        let cy: Double
        let cx: Double
        let iso: String?
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(stmt, column).map { String(cString: $0) }
    }

    private static func rows(
        _ stmt: OpaquePointer, latitude: Double, longitude: Double, iso: String
    ) -> [Row] {
        sqlite3_reset(stmt)
        let halfWidth = GeoMath.longitudeWindowHalfWidth(equatorDegrees: 0.5, atLatitude: latitude)
        sqlite3_bind_double(stmt, 1, latitude)
        sqlite3_bind_double(stmt, 2, longitude - halfWidth)
        sqlite3_bind_double(stmt, 3, longitude + halfWidth)
        sqlite3_bind_text(stmt, 4, iso, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var out: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Row(
                name: text(stmt, 0), population: sqlite3_column_int64(stmt, 1),
                cy: sqlite3_column_double(stmt, 2), cx: sqlite3_column_double(stmt, 3),
                iso: text(stmt, 4)))
        }
        return out
    }

    @Test("the window-driven statement returns the index-driven rows in the same order")
    func sameRowsInSameOrder() throws {
        let url = try #require(Bundle.main.url(forResource: "Geocoder", withExtension: "sqlite"))
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var old: OpaquePointer?, new: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, Self.indexDriven, -1, &old, nil) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(db, Self.windowDriven, -1, &new, nil) == SQLITE_OK)
        defer { sqlite3_finalize(old); sqlite3_finalize(new) }
        let oldStmt = try #require(old), newStmt = try #require(new)

        // (country, latitudes, longitudes): half-degree grids over large and small countries.
        let grids: [(String, ClosedRange<Double>, ClosedRange<Double>)] = [
            ("IN", 10...30, 72...88), ("CN", 22...40, 104...122), ("US", 30...45, -122...(-72)),
            ("BR", -30...(-5), -55...(-35)), ("GR", 35...41.5, 20...26.5), ("DE", 47.5...54.5, 6...15),
            ("JP", 31...43, 130...145), ("NZ", -46...(-35), 167...178),
        ]
        var windows = 0, returned = 0
        for (iso, lats, lons) in grids {
            for latitude in stride(from: lats.lowerBound, through: lats.upperBound, by: 0.5) {
                for longitude in stride(from: lons.lowerBound, through: lons.upperBound, by: 0.5) {
                    let a = Self.rows(oldStmt, latitude: latitude, longitude: longitude, iso: iso)
                    let b = Self.rows(newStmt, latitude: latitude, longitude: longitude, iso: iso)
                    #expect(a == b, "\(iso) \(latitude), \(longitude)")
                    windows += 1
                    returned += b.count
                }
            }
        }
        #expect(windows > 2_000)
        #expect(returned > 1_000)
    }

    @Test("the R*Tree window drives the nearby-FUA plan, not the stay_iso index")
    func windowDrivesThePlan() throws {
        let url = try #require(Bundle.main.url(forResource: "Geocoder", withExtension: "sqlite"))
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + Self.windowDriven, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        var plan: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW { plan.append(Self.text(try #require(stmt), 3) ?? "") }
        #expect(plan.first?.hasPrefix("SCAN fua_rtree") == true, "\(plan)")
        #expect(!plan.contains { $0.contains("fua_stay_iso_idx") }, "\(plan)")
    }
}
