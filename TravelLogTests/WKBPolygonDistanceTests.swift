//
//  WKBPolygonDistanceTests.swift
//  TravelLogTests
//
//  `WKBPolygon.edgeDistanceKm` and `polygonContains`: how far a point is
//  from a shape's outline, which the offshore-island rule reads
//  (`GeocodeResolver.offshoreIslandReachKm`). Synthetic rings with known
//  distances; the shipped islands are exercised in
//  GeocodeResolverIslandFallbackTests.
//

import Testing
import Foundation
@testable import TravelLog

struct WKBPolygonDistanceTests {

    private static func u8(_ v: UInt8, into d: inout Data) { d.append(v) }
    private static func u32(_ v: UInt32, into d: inout Data) {
        withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
    }
    private static func f64(_ v: Double, into d: inout Data) {
        withUnsafeBytes(of: v.bitPattern.littleEndian) { d.append(contentsOf: $0) }
    }
    private static func appendRing(_ points: [(lon: Double, lat: Double)], into d: inout Data) {
        u32(UInt32(points.count), into: &d)
        for p in points { f64(p.lon, into: &d); f64(p.lat, into: &d) }
    }
    private static func multiPolygon(_ polygons: [[[(lon: Double, lat: Double)]]]) -> Data {
        var d = Data()
        u8(0x01, into: &d); u32(6, into: &d); u32(UInt32(polygons.count), into: &d)
        for rings in polygons {
            u8(0x01, into: &d); u32(3, into: &d); u32(UInt32(rings.count), into: &d)
            for ring in rings { appendRing(ring, into: &d) }
        }
        return d
    }
    private static func square(lon: Double, lat: Double, size: Double) -> [(lon: Double, lat: Double)] {
        [(lon, lat), (lon + size, lat), (lon + size, lat + size), (lon, lat + size), (lon, lat)]
    }

    /// Kilometres per degree on the mean-radius sphere.
    private static let kmPerDegree = 6371.0088 * Double.pi / 180

    @Test("a point off a square's side is that side's distance away, scaled by latitude east-west")
    func distanceToASide() throws {
        let poly = try #require(WKBPolygon(data: Self.multiPolygon([[Self.square(lon: 10, lat: 0, size: 0.1)]])))
        // 0.01° north of the top side at the equator.
        #expect(abs(poly.edgeDistanceKm(lon: 10.05, lat: 0.11) - 0.01 * Self.kmPerDegree) < 0.001)
        // 0.01° east of the east side, at 60°N where a degree of longitude is half as long.
        let north = try #require(WKBPolygon(data: Self.multiPolygon([[Self.square(lon: 10, lat: 60, size: 0.1)]])))
        let expected = 0.01 * Self.kmPerDegree * cos(60.05 * .pi / 180)
        #expect(abs(north.edgeDistanceKm(lon: 10.11, lat: 60.05) - expected) < 0.001)
    }

    @Test("past a corner the distance is to the corner, inside it is to the nearest side")
    func cornersAndInside() throws {
        let poly = try #require(WKBPolygon(data: Self.multiPolygon([[Self.square(lon: 0, lat: 0, size: 0.1)]])))
        let corner = (0.003 * 0.003 + 0.004 * 0.004).squareRoot() * Self.kmPerDegree
        #expect(abs(poly.edgeDistanceKm(lon: 0.103, lat: 0.104) - corner) < 0.001)
        #expect(poly.contains(lon: 0.02, lat: 0.05))
        #expect(abs(poly.edgeDistanceKm(lon: 0.02, lat: 0.05) - 0.02 * Self.kmPerDegree) < 0.001)
    }

    @Test("a hole's edge counts, and one polygon of several can be measured alone")
    func holesAndSinglePolygons() throws {
        let outer = Self.square(lon: 0, lat: 0, size: 0.1)
        let hole = Self.square(lon: 0.04, lat: 0.04, size: 0.02)
        let far = Self.square(lon: 1, lat: 0, size: 0.1)
        let poly = try #require(WKBPolygon(data: Self.multiPolygon([[outer, hole], [far]])))
        // In the hole's middle: outside the shape, 0.01° from the hole's sides.
        #expect(!poly.contains(lon: 0.05, lat: 0.05))
        #expect(!poly.polygonContains(0, lon: 0.05, lat: 0.05))
        #expect(abs(poly.edgeDistanceKm(lon: 0.05, lat: 0.05) - 0.01 * Self.kmPerDegree) < 0.001)
        // Just west of the far square: the whole shape is near, the first polygon is not.
        #expect(poly.edgeDistanceKm(lon: 0.99, lat: 0.05) < 1.2)
        #expect(poly.edgeDistanceKm(lon: 0.99, lat: 0.05, polygon: 0) > 90)
        #expect(poly.polygonContains(1, lon: 1.05, lat: 0.05))
        #expect(!poly.polygonContains(0, lon: 1.05, lat: 0.05))
    }

    @Test("a shape across the antimeridian is measured the short way round")
    func acrossTheAntimeridian() throws {
        let ring: [(lon: Double, lat: Double)] = [(179.95, -17), (-179.95, -17), (-179.95, -16.9), (179.95, -16.9), (179.95, -17)]
        let poly = try #require(WKBPolygon(data: Self.multiPolygon([[ring]])))
        let expected = 0.01 * Self.kmPerDegree * cos(16.95 * .pi / 180)
        #expect(abs(poly.edgeDistanceKm(lon: -179.94, lat: -16.95) - expected) < 0.001)
        #expect(abs(poly.edgeDistanceKm(lon: 179.94, lat: -16.95) - expected) < 0.001)
    }
}
