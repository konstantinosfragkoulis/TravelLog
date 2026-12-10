//
//  GlobeCamera.swift
//  TravelLog
//
//  Where the Stats globe looks, and the geometry both of its styles share:
//  a perspective globe seen from `distance` Earth radii, and a flat
//  Mercator map at the same ground scale, so switching style keeps the place
//  and the zoom. Pure math (no UIKit), so the offscreen preview harness
//  compiles it unchanged.
//

import CoreGraphics
import Foundation
import simd

/// The two looks of the Stats map.
nonisolated enum GlobeStyle: Sendable, Equatable {
    case globe
    case flat
}

/// The view's centre and the eye's distance from the Earth's centre, in
/// Earth radii. North stays up.
nonisolated struct GlobeCamera: Sendable, Equatable {
    var latitude: Double
    var longitude: Double
    var distance: Double

    /// The first framing: the whole Earth, Europe and Africa in front.
    static let initial = GlobeCamera(latitude: 20, longitude: 10, distance: GlobeGeometry.fitDistance)
}

/// A drawable's size in pixels.
nonisolated struct GlobeViewport: Sendable, Equatable {
    var width: Double
    var height: Double

    var halfShort: Double { max(min(width, height), 1) / 2 }
    /// Pixels per unit of tangent-plane distance one unit ahead of the eye.
    var focal: Double { halfShort / GlobeGeometry.tanHalfField }
    var isEmpty: Bool { width < 1 || height < 1 }
}

nonisolated enum GlobeGeometry {
    /// Half the field of view, measured on the view's shorter side.
    static let tanHalfField = tan(15 * Double.pi / 180)
    static let earthRadiusKm = 6371.0

    /// The whole Earth fills this share of the shorter side.
    static let fitShare = 0.86
    static let fitDistance = distance(forShare: fitShare)
    /// Zoomed all the way out, the Earth still spans a third of the shorter side.
    static let farthestDistance = distance(forShare: 0.34)
    /// Zoomed all the way in, about 1,500 km across the shorter side.
    static let nearestDistance = 1 + 1500 / (2 * tanHalfField * earthRadiusKm)

    static func distance(forShare share: Double) -> Double {
        1 / sin(atan(share * tanHalfField))
    }

    /// The flat map's whole-world framing: the map's width fills the view,
    /// as a distance on the globe's scale. The square Mercator world is taller
    /// than a wide card, which then pans up and down.
    static func flatFitDistance(_ viewport: GlobeViewport) -> Double {
        let scale = viewport.width / (2 * FlatProjection.maxX)
        return 1 + viewport.focal / max(scale, 1e-6)
    }

    static func distanceRange(_ style: GlobeStyle, _ viewport: GlobeViewport) -> ClosedRange<Double> {
        switch style {
        case .globe: nearestDistance...farthestDistance
        case .flat: nearestDistance...max(flatFitDistance(viewport), nearestDistance)
        }
    }

    /// The unit vector of a place: +y north, +z longitude 0, +x 90° east.
    static func point(latitude: Double, longitude: Double) -> SIMD3<Double> {
        let lat = latitude * .pi / 180, lon = longitude * .pi / 180
        return SIMD3(cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon))
    }

    static func wrapped(_ longitude: Double) -> Double {
        var value = longitude.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}

/// The eye of a globe camera: its position and orientation, in Earth radii.
nonisolated struct GlobeEye: Sendable {
    let position: SIMD3<Double>
    let right: SIMD3<Double>
    let up: SIMD3<Double>
    let forward: SIMD3<Double>

    init(_ camera: GlobeCamera) {
        let lat = camera.latitude * .pi / 180, lon = camera.longitude * .pi / 180
        let centre = GlobeGeometry.point(latitude: camera.latitude, longitude: camera.longitude)
        position = centre * camera.distance
        forward = -centre
        right = SIMD3(cos(lon), 0, -sin(lon))
        up = SIMD3(-sin(lat) * sin(lon), cos(lat), -sin(lat) * cos(lon))
    }

    /// The view ray through a pixel (y down).
    func ray(x: Double, y: Double, in viewport: GlobeViewport) -> SIMD3<Double> {
        let u = (x - viewport.width / 2) / viewport.focal
        let v = (viewport.height / 2 - y) / viewport.focal
        return simd_normalize(forward + right * u + up * v)
    }
}

/// The flat map's projection: Mercator, as Apple Maps draws it, on a plane
/// in radians (x the longitude), y up, cut at ±85.05° so the world is square.
nonisolated enum FlatProjection {
    static let maxLatitude = 85.05112878
    static let maxX = Double.pi
    static let maxY = Double.pi

    static func forward(latitude: Double, longitude: Double) -> SIMD2<Double> {
        let lat = min(max(latitude, -maxLatitude), maxLatitude) * .pi / 180
        return SIMD2(longitude * .pi / 180, log(tan(.pi / 4 + lat / 2)))
    }

    /// Latitude and longitude in degrees.
    static func inverse(_ point: SIMD2<Double>) -> (latitude: Double, longitude: Double) {
        let y = min(max(point.y, -maxY), maxY)
        return ((2 * atan(exp(y)) - .pi / 2) * 180 / .pi, point.x * 180 / .pi)
    }

    /// The map's half width at a plane height: a rectangle, so always π.
    static func halfWidth(atY y: Double) -> Double { maxX }
}

// MARK: - Navigation

nonisolated extension GlobeCamera {
    /// Screen pixels per radian of ground at the view's centre.
    func pixelsPerRadian(in viewport: GlobeViewport) -> Double {
        viewport.focal / max(distance - 1, 1e-6)
    }

    /// The flat map's plane centre and pixels per plane unit.
    func flatFrame(in viewport: GlobeViewport) -> (centre: SIMD2<Double>, scale: Double) {
        (FlatProjection.forward(latitude: latitude, longitude: longitude), pixelsPerRadian(in: viewport))
    }

    /// The place under a pixel, nil off the globe or off the map.
    func place(atX x: Double, y: Double, in viewport: GlobeViewport, style: GlobeStyle) -> (latitude: Double, longitude: Double)? {
        switch style {
        case .globe:
            let eye = GlobeEye(self)
            let ray = eye.ray(x: x, y: y, in: viewport)
            let b = simd_dot(eye.position, ray)
            let discriminant = b * b - (simd_length_squared(eye.position) - 1)
            guard discriminant >= 0 else { return nil }
            let hit = simd_normalize(eye.position + ray * (-b - discriminant.squareRoot()))
            return (asin(min(max(hit.y, -1), 1)) * 180 / .pi, atan2(hit.x, hit.z) * 180 / .pi)
        case .flat:
            let frame = flatFrame(in: viewport)
            let plane = SIMD2(frame.centre.x + (x - viewport.width / 2) / frame.scale,
                              frame.centre.y + (viewport.height / 2 - y) / frame.scale)
            guard abs(plane.y) <= FlatProjection.maxY else { return nil }
            let place = FlatProjection.inverse(plane)
            guard abs(place.longitude) <= 180 else { return nil }
            return place
        }
    }

    /// The camera moved by a drag of (dx, dy) pixels: the ground follows the
    /// finger at the view's centre.
    func panned(dx: Double, dy: Double, in viewport: GlobeViewport, style: GlobeStyle) -> GlobeCamera {
        var next = self
        switch style {
        case .globe:
            let scale = pixelsPerRadian(in: viewport)
            next.latitude = min(max(latitude + dy / scale * 180 / .pi, -85), 85)
            let parallel = max(cos(latitude * .pi / 180), 0.25)
            next.longitude = GlobeGeometry.wrapped(longitude - dx / (scale * parallel) * 180 / .pi)
        case .flat:
            let frame = flatFrame(in: viewport)
            next = next.withFlatCentre(SIMD2(frame.centre.x - dx / frame.scale, frame.centre.y + dy / frame.scale),
                                       in: viewport)
        }
        return next
    }

    /// The camera at a new distance, keeping the place under `anchor` (a
    /// pixel) under it when there is one.
    func zoomed(to newDistance: Double, anchor: CGPoint?, in viewport: GlobeViewport, style: GlobeStyle) -> GlobeCamera {
        let range = GlobeGeometry.distanceRange(style, viewport)
        var next = self
        next.distance = min(max(newDistance, range.lowerBound), range.upperBound)
        guard let anchor else { return next.clamped(style, in: viewport) }
        switch style {
        case .globe:
            guard let target = place(atX: anchor.x, y: anchor.y, in: viewport, style: .globe) else { return next }
            // Moving the centre by the anchor's slip converges in a few passes.
            for _ in 0..<6 {
                guard let landed = next.place(atX: anchor.x, y: anchor.y, in: viewport, style: .globe) else { break }
                next.latitude = min(max(next.latitude + target.latitude - landed.latitude, -85), 85)
                next.longitude = GlobeGeometry.wrapped(
                    next.longitude + GlobeGeometry.wrapped(target.longitude - landed.longitude))
            }
            return next
        case .flat:
            let frame = flatFrame(in: viewport)
            let offset = SIMD2(anchor.x - viewport.width / 2, viewport.height / 2 - anchor.y)
            let plane = frame.centre + offset / frame.scale
            let scale = next.pixelsPerRadian(in: viewport)
            return next.withFlatCentre(plane - offset / scale, in: viewport)
        }
    }

    /// Inside the style's zoom range, and for the flat map, never past its edges.
    func clamped(_ style: GlobeStyle, in viewport: GlobeViewport) -> GlobeCamera {
        let range = GlobeGeometry.distanceRange(style, viewport)
        var next = self
        next.distance = min(max(distance, range.lowerBound), range.upperBound)
        next.latitude = min(max(latitude, -85), 85)
        guard style == .flat else { return next }
        return next.withFlatCentre(next.flatFrame(in: viewport).centre, in: viewport)
    }

    /// The flat camera centred on a plane point, held so the map covers the
    /// view (or, when it is smaller, stays centred) and the centre stays on
    /// the map.
    private func withFlatCentre(_ centre: SIMD2<Double>, in viewport: GlobeViewport) -> GlobeCamera {
        let scale = pixelsPerRadian(in: viewport)
        func limit(_ value: Double, mapHalf: Double, viewHalf: Double) -> Double {
            let room = mapHalf - viewHalf / scale
            return room <= 0 ? 0 : min(max(value, -room), room)
        }
        var plane = SIMD2(limit(centre.x, mapHalf: FlatProjection.maxX, viewHalf: viewport.width / 2),
                          limit(centre.y, mapHalf: FlatProjection.maxY, viewHalf: viewport.height / 2))
        let edge = FlatProjection.halfWidth(atY: plane.y)
        plane.x = min(max(plane.x, -edge), edge)
        let place = FlatProjection.inverse(plane)
        var next = self
        next.latitude = place.latitude
        next.longitude = min(max(place.longitude, -180), 180)
        return next
    }

    /// The same view in the other style: a whole-Earth framing stays whole,
    /// anything closer keeps its ground scale.
    func converted(from old: GlobeStyle, to new: GlobeStyle, in viewport: GlobeViewport) -> GlobeCamera {
        guard old != new, !viewport.isEmpty else { return self }
        var next = self
        let oldFit = old == .globe ? GlobeGeometry.fitDistance : GlobeGeometry.flatFitDistance(viewport)
        if distance >= oldFit * 0.98 {
            next.distance = new == .globe ? GlobeGeometry.fitDistance : GlobeGeometry.flatFitDistance(viewport)
        }
        return next.clamped(new, in: viewport)
    }
}
