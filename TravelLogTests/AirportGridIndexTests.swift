//
//  AirportGridIndexTests.swift
//  TravelLogTests
//
//  `AirportDetector` narrows its latitude-band scan with a one-degree grid
//  and keeps wide answers. Every answer must equal the plain band scan's
//  over the bundled airports: the same airport, the same list in the same
//  order, at the poles, across the antimeridian, at every radius the app
//  asks with and at odd ones. The reference below is the scan as it was.
//

import CoreLocation
import Foundation
import Testing
@testable import TravelLog

@MainActor
struct AirportGridIndexTests {

    /// The band scan before the grid, over the latitude-sorted airports.
    @MainActor
    private struct Reference {
        let airports: [AirportRecord]

        func band(_ latitude: Double, _ radiusMeters: Double) -> Range<Int> {
            guard radiusMeters >= 0, latitude.isFinite else { return 0..<0 }
            let latitudeDelta = radiusMeters / 111_320
            let minimum = latitude - latitudeDelta
            let maximum = latitude + latitudeDelta
            var low = 0, high = airports.count
            while low < high {
                let middle = low + (high - low) / 2
                if airports[middle].lat < minimum { low = middle + 1 } else { high = middle }
            }
            let lowerBound = low
            high = airports.count
            while low < high {
                let middle = low + (high - low) / 2
                if airports[middle].lat <= maximum { low = middle + 1 } else { high = middle }
            }
            return lowerBound..<low
        }

        func distanceSquared(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
            let metersPerDegreeLat = 111_320.0
            let avgLatRad = (lat1 + lat2) * 0.5 * .pi / 180
            let metersPerDegreeLon = metersPerDegreeLat * cos(avgLatRad)
            let dx = GeoMath.wrappedLongitudeDelta(lon1, lon2) * metersPerDegreeLon
            let dy = (lat1 - lat2) * metersPerDegreeLat
            return dx * dx + dy * dy
        }

        func nearest(_ c: CLLocationCoordinate2D, _ radiusMeters: Double?, _ scheduledOnly: Bool) -> AirportRecord? {
            var best: (record: AirportRecord, distanceSq: Double)?
            for airport in airports[band(c.latitude, radiusMeters ?? AirportRecord.maxRingMeters)] {
                let radius = radiusMeters ?? airport.ringMeters
                guard abs(airport.lat - c.latitude) * 111_320 <= radius else { continue }
                if scheduledOnly, airport.svc == false { continue }
                let d = distanceSquared(c.latitude, c.longitude, airport.lat, airport.lon)
                guard d <= radius * radius else { continue }
                if let current = best {
                    if d < current.distanceSq || (d == current.distanceSq && airport.code < current.record.code) {
                        best = (airport, d)
                    }
                } else {
                    best = (airport, d)
                }
            }
            return best?.record
        }

        func all(_ c: CLLocationCoordinate2D, _ radiusMeters: Double, _ scheduledOnly: Bool) -> [AirportRecord] {
            var result: [AirportRecord] = []
            for airport in airports[band(c.latitude, radiusMeters)] {
                guard abs(airport.lat - c.latitude) * 111_320 <= radiusMeters else { continue }
                if scheduledOnly, airport.svc == false { continue }
                if distanceSquared(c.latitude, c.longitude, airport.lat, airport.lon) <= radiusMeters * radiusMeters {
                    result.append(airport)
                }
            }
            return result
        }

        func isNear(_ c: CLLocationCoordinate2D, _ radiusMeters: Double?, _ scheduledOnly: Bool) -> Bool {
            for airport in airports[band(c.latitude, radiusMeters ?? AirportRecord.maxRingMeters)] {
                let radius = radiusMeters ?? airport.ringMeters
                guard abs(airport.lat - c.latitude) * 111_320 <= radius else { continue }
                if scheduledOnly, airport.svc == false { continue }
                if distanceSquared(c.latitude, c.longitude, airport.lat, airport.lon) <= radius * radius { return true }
            }
            return false
        }
    }

    private static func same(_ a: AirportRecord?, _ b: AirportRecord?) -> Bool {
        a?.code == b?.code && a?.lat == b?.lat && a?.lon == b?.lon && a?.name == b?.name
    }

    /// Query points: every airport itself and nudged off it, a seeded spread
    /// over the globe, the poles, the antimeridian and points off the map.
    private static func points(_ airports: [AirportRecord]) -> [CLLocationCoordinate2D] {
        var points: [CLLocationCoordinate2D] = []
        for (index, airport) in airports.enumerated() where index.isMultiple(of: 7) {
            points.append(CLLocationCoordinate2D(latitude: airport.lat, longitude: airport.lon))
            points.append(CLLocationCoordinate2D(latitude: airport.lat + 0.02, longitude: airport.lon - 0.03))
        }
        var random = SplitMix64(state: 20_261_204)
        for _ in 0..<1_500 {
            let lat = Double(random.next() % 18_001) / 100 - 90
            let lon = Double(random.next() % 36_001) / 100 - 180
            points.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
        }
        for lat in [-90.0, -89.99, -89.5, -60, 0, 60, 64.5, 89.5, 89.99, 90] {
            for lon in [-180.0, -179.99, -179.5, 0, 179.5, 179.99, 180] {
                points.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
        // Fiji and the Aleutians straddle the antimeridian.
        points += [(-17.75, 179.99), (-17.75, -179.99), (51.9, 179.0), (51.9, -179.5), (52.0, -176.6)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        points += [(91, 0), (-95, 10), (10, 200), (10, -181), (.nan, 0), (0, .nan), (.infinity, 0), (0, -.infinity)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        return points
    }

    @Test("ring, serving, candidate and odd radii: the same answers as the plain band scan, twice")
    func matchesBandScan() throws {
        let detector = AirportDetector.shared
        let airports = detector.allAirports
        try #require(airports.count > 5_000)
        let reference = Reference(airports: airports)
        let radii: [Double?] = [nil, 0, 1_500, AirportRecord.maxRingMeters, 25_000,
                                FlightJudge.servingRadiusKm * 1_000, (AccessAirport.majorReachKm + 5) * 1_000,
                                2_000_000, 25_000_000, 1e30, .greatestFiniteMagnitude, -1, .nan]
        var nonEmpty = 0
        for (offset, point) in Self.points(airports).enumerated() {
            // Continental radii scan most of the table: a sample of points.
            for radius in radii where (radius ?? 0) < 1_000_000 || offset.isMultiple(of: 25) {
                for scheduledOnly in [false, true] {
                    // The second call answers from the memo for a wide radius.
                    for _ in 0..<2 {
                        let nearest = detector.nearestAirport(point, radiusMeters: radius, scheduledOnly: scheduledOnly)
                        #expect(Self.same(nearest, reference.nearest(point, radius, scheduledOnly)),
                                "\(point.latitude),\(point.longitude) r=\(String(describing: radius))")
                        #expect(detector.isNearAirport(point, radiusMeters: radius, scheduledOnly: scheduledOnly)
                            == reference.isNear(point, radius, scheduledOnly))
                        guard let radius else { continue }
                        let all = detector.airports(near: point, radiusMeters: radius, scheduledOnly: scheduledOnly)
                        let expected = reference.all(point, radius, scheduledOnly)
                        #expect(all.count == expected.count)
                        #expect(zip(all, expected).allSatisfy { Self.same($0, $1) },
                                "\(point.latitude),\(point.longitude) r=\(radius)")
                        if !all.isEmpty { nonEmpty += 1 }
                    }
                }
            }
        }
        #expect(nonEmpty > 1_000)
    }

    @Test("the grid's candidates hold every airport in range, in position order")
    func candidatesAreASuperset() throws {
        let airports = AirportDetector.shared.allAirports
        let grid = try #require(AirportGrid(airports))
        let reference = Reference(airports: airports)
        for (offset, point) in Self.points(airports).enumerated()
        where abs(point.latitude) <= 90 && abs(point.longitude) <= 180 {
            for radius in [AirportRecord.maxRingMeters, 100_000, 155_000, 3_000_000]
            where radius < 1_000_000 || offset.isMultiple(of: 25) {
                let candidates = try #require(grid.candidates(
                    latitude: point.latitude, longitude: point.longitude, radiusMeters: radius))
                #expect(candidates == candidates.sorted())
                let held = Set(candidates)
                for index in reference.band(point.latitude, radius) {
                    let airport = airports[index]
                    guard reference.distanceSquared(point.latitude, point.longitude, airport.lat, airport.lon)
                        <= radius * radius else { continue }
                    #expect(held.contains(index), "\(airport.code) from \(point.latitude),\(point.longitude)")
                }
            }
        }
        // Off the map: no grid answer, so the band scan runs.
        #expect(grid.candidates(latitude: 91, longitude: 0, radiusMeters: 1_000) == nil)
        #expect(grid.candidates(latitude: 0, longitude: .nan, radiusMeters: 1_000) == nil)
        // Radii past any `Int` in degrees: every airport.
        #expect(grid.candidates(latitude: 0, longitude: 0, radiusMeters: 1e30)?.count == airports.count)
        #expect(AirportGrid([AirportRecord(code: "XXX", lat: .nan, lon: 0, name: nil, city: nil, iso: nil, svc: nil)])
            == nil)
    }
}
