//
//  GlobeOverlay.swift
//  TravelLog
//
//  The visited countries as the globe draws them: their outlines as
//  longitude and latitude rings. The renderer turns them into a fill mask
//  (an equirectangular coverage texture, sharpened in the shader) and
//  border segments drawn as vector lines, so the borders stay crisp at
//  every zoom.
//

import CoreGraphics
import Foundation
import Metal
import MapKit
import simd

nonisolated struct GlobeCountries: Sendable, Equatable {
    /// Changes whenever the rings do; equality looks at it alone.
    let generation: Int
    /// Closed rings in radians (longitude, latitude), exteriors and holes alike.
    let rings: [[SIMD2<Float>]]

    static let empty = GlobeCountries(generation: 0, rings: [])

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.generation == rhs.generation }

    /// The bundled polygons' rings. Natural Earth splits countries at the
    /// antimeridian, so no ring crosses it.
    static func rings(from polygons: [CountryPolygonProvider.CountryPolygon]) -> [[SIMD2<Float>]] {
        var rings: [[SIMD2<Float>]] = []
        func add(_ polygon: MKPolygon) {
            let points = polygon.points()
            var ring: [SIMD2<Float>] = []
            ring.reserveCapacity(polygon.pointCount)
            for index in 0..<polygon.pointCount {
                let coordinate = points[index].coordinate
                ring.append(SIMD2(Float(coordinate.longitude * .pi / 180), Float(coordinate.latitude * .pi / 180)))
            }
            if ring.count >= 3 { rings.append(ring) }
            for hole in polygon.interiorPolygons ?? [] { add(hole) }
        }
        for country in polygons { add(country.polygon) }
        return rings
    }
}

nonisolated enum GlobeOverlayBuilder {
    /// The fill mask's size: 4096 x 2048 (about 10 km a texel at the
    /// equator). The shader sharpens its edge when magnified, and the vector
    /// border covers what is left of the softness.
    static let maskWidth = 4096
    static let maskHeight = 2048

    /// Anti-aliased coverage of every ring (even-odd, so holes stay open),
    /// row 0 at the North Pole.
    static func mask(for rings: [[SIMD2<Float>]]) -> [UInt8]? {
        guard !rings.isEmpty else { return nil }
        var bytes = [UInt8](repeating: 0, count: maskWidth * maskHeight)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: maskWidth, height: maskHeight, bitsPerComponent: 8,
                bytesPerRow: maskWidth, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            // Bitmap rows run top-down in memory, so north (CG's top) lands in row 0.
            let sx = CGFloat(maskWidth) / (2 * .pi), sy = CGFloat(maskHeight) / .pi
            let path = CGMutablePath()
            for ring in rings {
                // A ring that steps across the antimeridian (some islands do)
                // is unwrapped into one piece, then drawn again a turn to the
                // other side, so neither half smears across the whole map.
                var longitude = CGFloat(ring[0].x)
                var points: [CGPoint] = []
                points.reserveCapacity(ring.count)
                for (index, vertex) in ring.enumerated() {
                    if index > 0 {
                        var step = CGFloat(vertex.x) - CGFloat(ring[index - 1].x)
                        if step > .pi { step -= 2 * .pi } else if step < -.pi { step += 2 * .pi }
                        longitude += step
                    }
                    points.append(CGPoint(x: (longitude + .pi) * sx, y: (CGFloat(vertex.y) + .pi / 2) * sy))
                }
                let minX = points.map(\.x).min() ?? 0, maxX = points.map(\.x).max() ?? 0
                for shift in [0, -1, 1] where shift == 0
                    || (shift < 0 && maxX > CGFloat(maskWidth)) || (shift > 0 && minX < 0) {
                    let offset = CGFloat(shift * maskWidth)
                    path.addLines(between: points.map { CGPoint(x: $0.x + offset, y: $0.y) })
                    path.closeSubpath()
                }
            }
            context.setShouldAntialias(true)
            context.setFillColor(gray: 1, alpha: 1)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
            return true
        }
        return drawn ? bytes : nil
    }

    /// Every border edge as (lon, lat, lon, lat), leaving out the cuts Natural
    /// Earth makes along the antimeridian and the poles, which are no borders,
    /// with the size of its ring (radians of ground) so the shader can drop
    /// the borders of rings too small to read at the current zoom.
    static func segments(for rings: [[SIMD2<Float>]]) -> (segments: [SIMD4<Float>], ringSizes: [Float]) {
        let edge = Float.pi - 1e-5, pole = Float.pi / 2 - 1e-4
        var segments: [SIMD4<Float>] = [], sizes: [Float] = []
        let total = rings.reduce(0) { $0 + $1.count }
        segments.reserveCapacity(total)
        sizes.reserveCapacity(total)
        for ring in rings {
            var low = ring[0], high = ring[0]
            for vertex in ring {
                low = simd_min(low, vertex)
                high = simd_max(high, vertex)
            }
            let span = high - low
            let size = max(min(span.x, 2 * .pi - span.x) * cos((low.y + high.y) / 2), span.y)
            for index in ring.indices {
                let a = ring[index], b = ring[(index + 1) % ring.count]
                if a == b { continue }
                if abs(a.x) >= edge, abs(b.x) >= edge, (a.x > 0) == (b.x > 0) { continue }
                if abs(a.y) >= pole, abs(b.y) >= pole { continue }
                segments.append(SIMD4(a.x, a.y, b.x, b.y))
                sizes.append(size)
            }
        }
        return (segments, sizes)
    }
}

/// Every country's outline, its borders and its coast, as crisp lines like
/// the visited borders: the Earth textures carry only the land, sea and lake
/// colours, which soften when magnified. Built once a launch and shared.
@MainActor
enum GlobeBaseBorders {
    nonisolated struct Buffers: @unchecked Sendable {
        let segments: any MTLBuffer
        let sizes: any MTLBuffer
        let count: Int
    }

    private static var shared: Task<Buffers?, Never>?

    static func load(device: any MTLDevice) async -> Buffers? {
        if let shared {
            if let buffers = await shared.value { return buffers }
            Self.shared = nil
        }
        let task = Task<Buffers?, Never> {
            let polygons = await CountryPolygonProvider.allPolygons()
            guard !polygons.isEmpty else { return nil }
            return await Task.detached(priority: .userInitiated) { () -> Buffers? in
                let (lines, sizes) = GlobeOverlayBuilder.segments(for: GlobeCountries.rings(from: polygons))
                guard !lines.isEmpty,
                      let segments = lines.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
                      let sizeBuffer = sizes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) })
                else { return nil }
                return Buffers(segments: segments, sizes: sizeBuffer, count: lines.count)
            }.value
        }
        shared = task
        return await task.value
    }
}
