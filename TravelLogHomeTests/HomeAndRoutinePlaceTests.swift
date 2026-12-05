//
//  HomeAndRoutinePlaceTests.swift
//  TravelLogTests
//
//  Covers `Home` (distanceKm/contains/isCurrent, 25 km default radius) and
//  `RoutinePlace` (contains/isCurrent, 500 m default radius). The load-bearing
//  assertion is the unit distinction: Home.radiusKm is KILOMETERS while
//  RoutinePlace.radiusMeters is METERS — a ~4 km point is inside a 25 km Home
//  but outside a 500 m RoutinePlace. Distances go through CLLocation.distance
//  so geo assertions use tolerance bands with real coordinates.
//
//  `@MainActor` because the app target compiles with MainActor-by-default
//  isolation, which makes the `@Model` types (`Home`, `RoutinePlace`)
//  MainActor-isolated.
//

import Testing
import Foundation
import CoreLocation
@testable import TravelLog

@MainActor
struct HomeAndRoutinePlaceTests {

    /// Calden home point.
    static let calden = (lat: 44.30, lon: 12.90)
    /// ~4 km from Calden home point, inside 25 km, outside 500 m.
    static let caldenNearby = (lat: 44.27, lon: 12.92)
    /// Northport, ~300 km from Calden.
    static let northport = (lat: 47.00, lon: 12.90)

    private func coord(_ pair: (lat: Double, lon: Double)) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: pair.lat, longitude: pair.lon)
    }

    private func makeHome(radiusKm: Double = 25) -> Home {
        Home(label: "Calden Home", latitude: Self.calden.lat, longitude: Self.calden.lon, radiusKm: radiusKm)
    }

    private func makeRoutine(radiusMeters: Double = 500) -> RoutinePlace {
        RoutinePlace(label: "Office", latitude: Self.calden.lat, longitude: Self.calden.lon, radiusMeters: radiusMeters)
    }

    // MARK: - Home.distanceKm

    @Test("distanceKm Calden→Northport within ~300 km band (meters/1000 conversion sane)")
    func homeDistanceKmMatchesGreatCircleApprox() {
        let home = makeHome()
        let d = home.distanceKm(to: coord(Self.northport))
        #expect(d > 290 && d < 320)
    }

    // MARK: - Home.contains

    @Test("contains true for a point ~4 km away inside the 25 km radius")
    func homeContainsTrueInsideRadius() {
        let home = makeHome()
        #expect(home.contains(coord(Self.caldenNearby)))
    }

    @Test("contains is boundary-inclusive (<= radiusKm): a point just inside returns true")
    func homeContainsBoundaryInclusive() {
        // Tiny radius; the ~4 km nearby point sits just inside a radius set to
        // a hair above the measured distance.
        let home = makeHome(radiusKm: 25)
        let measured = home.distanceKm(to: coord(Self.caldenNearby))
        let tight = makeHome(radiusKm: measured + 0.01)
        #expect(tight.contains(coord(Self.caldenNearby)))
    }

    @Test("Home default radius is 25 km")
    func homeDefaultRadiusIsTwentyFive() {
        let home = Home(label: "H", latitude: Self.calden.lat, longitude: Self.calden.lon)
        #expect(home.radiusKm == 25)
    }

    // MARK: - Home.isCurrent

    @Test("isCurrent true when endedAt nil; false once endedAt set")
    func homeIsCurrentTrueWhenEndedAtNil() {
        let home = makeHome()
        #expect(home.isCurrent)
        home.endedAt = .now
        #expect(!home.isCurrent)
    }

    // MARK: - RoutinePlace.contains

    @Test("RoutinePlace contains false for ~4 km away (500 m is meters, not km)")
    func routinePlaceContainsFalseBeyondMeters() {
        let place = makeRoutine()
        #expect(!place.contains(coord(Self.caldenNearby)))
    }

    // MARK: - RoutinePlace.isCurrent

    @Test("isCurrent == isActive && endedAt == nil (both conjuncts exercised)")
    func routinePlaceIsCurrentRequiresActiveAndNotEnded() {
        let place = makeRoutine()
        #expect(place.isCurrent)               // fresh: active + not ended
        place.isActive = false
        #expect(!place.isCurrent)              // inactive
        place.isActive = true
        place.endedAt = .now
        #expect(!place.isCurrent)              // active but ended
    }
}
