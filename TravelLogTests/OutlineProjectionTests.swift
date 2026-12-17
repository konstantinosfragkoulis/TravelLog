import CoreGraphics
import SwiftUI
import Testing
@testable import TravelLog

/// The offline map's geometry for one flight or a received trip.
nonisolated struct OutlineProjectionTests {
    private let size = CGSize(width: 360, height: 200)
    private let insets = EdgeInsets(top: 28, leading: 32, bottom: 28, trailing: 32)

    private func fit(_ places: [(latitude: Double, longitude: Double)]) -> OutlineProjection {
        .fitting(places, kind: .mercator, size: size, insets: insets, minimumSpanDegrees: 6, repeatsWorld: true)
    }

    @Test("a route across the antimeridian stays in one piece, both ways")
    func routeCrossesTheAntimeridian() {
        for (from, to) in [((35.0, 140.0), (37.0, -122.0)), ((37.0, -122.0), (35.0, 140.0))] {
            let route = OutlineProjection.route(through: [from, to])
            let steps = zip(route.line, route.line.dropFirst()).map { abs($1.longitude - $0.longitude) }
            #expect((steps.max() ?? 360) < 20)
            let longitudes = route.line.map(\.longitude)
            #expect((longitudes.max() ?? 0) - (longitudes.min() ?? 0) < 110)
        }
    }

    @Test("every point of a route is drawn inside the insets, stops on the line")
    func routeFitsTheFrame() {
        let places = [(52.0, 5.0), (25.0, 55.0), (-34.0, 151.0)]
        let route = OutlineProjection.route(through: places)
        let projection = fit(route.line)
        let frame = CGRect(x: 32, y: 28, width: 296, height: 144).insetBy(dx: -0.01, dy: -0.01)
        #expect(route.line.allSatisfy { frame.contains(projection.point(latitude: $0.latitude, longitude: $0.longitude)) })
        #expect(route.stations.count == 3)
        for (station, place) in zip(route.stations, places) {
            #expect(abs(station.latitude - place.0) < 1e-6)
            #expect(abs((station.longitude - place.1).remainder(dividingBy: 360)) < 1e-6)
        }
    }

    @Test("a short hop is not zoomed past the minimum span, and one place or none still frames")
    func smallSetsKeepTheirSurroundings() {
        let hop = fit([(50.0, 4.0), (50.2, 4.3)])
        let sixDegrees = hop.point(latitude: 50, longitude: 10).x - hop.point(latitude: 50, longitude: 4).x
        #expect(sixDegrees <= 296.01)
        let one = fit([(50.0, 4.0)]).point(latitude: 50, longitude: 4)
        #expect(abs(one.x - 180) < 0.01 && abs(one.y - 100) < 0.01)
        #expect(fit([]).scale > 0)
        #expect(OutlineProjection.route(through: []).line.isEmpty)
    }

    @Test("places either side of the antimeridian are framed together")
    func placesAcrossTheAntimeridian() {
        let places = OutlineProjection.unwrapped([(-17.0, 178.0), (-16.0, -179.0), (-18.0, 177.0)])
        #expect(places.map(\.longitude) == [178, 181, 177])
    }
}
