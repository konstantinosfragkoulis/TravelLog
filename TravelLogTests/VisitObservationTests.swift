//
//  VisitObservationTests.swift
//  TravelLogTests
//
//  Pins for the production CLVisit value seam. The adapter records the raw
//  scalar payload while normalizing only Core Location's documented open-
//  interval sentinels.
//

import CoreLocation
import Foundation
import Testing
@testable import TravelLog

@Suite("Visit observation adapter")
struct VisitObservationTests {

    private struct StubVisit: VisitEventSource {
        let coordinate: CLLocationCoordinate2D
        let horizontalAccuracy: CLLocationAccuracy
        let arrivalDate: Date
        let departureDate: Date
    }

    @Test func adapterCopiesInvalidValuesWithoutAdjudicatingThem() {
        let observation = VisitObservation(
            source: StubVisit(
                coordinate: CLLocationCoordinate2D(
                    latitude: .nan, longitude: .infinity),
                horizontalAccuracy: -7.5,
                arrivalDate: Date(timeIntervalSinceReferenceDate: 100),
                departureDate: Date(timeIntervalSinceReferenceDate: 200)),
            receivedAt: Date(timeIntervalSinceReferenceDate: 300))

        #expect(observation.latitude.isNaN)
        #expect(observation.longitude == .infinity)
        #expect(observation.horizontalAccuracy == -7.5)
    }
}
