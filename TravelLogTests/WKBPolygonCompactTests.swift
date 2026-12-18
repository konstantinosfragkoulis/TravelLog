//
//  WKBPolygonCompactTests.swift
//  TravelLogTests
//
//  The shipped geocoder stores polygons in the lossless compact form of
//  `scripts/geocoder_polygon_codec.py` (1e-7 degree grid deltas, raw
//  float64 exceptions, raw rings). Pins that `WKBPolygon(data:)` decodes
//  that form to the same coordinates as the WKB it replaced, bit for bit,
//  and that any malformed compact blob is a clean nil. The fixtures are
//  codec output for synthetic shapes: a polygon with a hole, and a
//  MultiPolygon of a grid ring, a ring with one off-grid vertex at the
//  antimeridian and a ring stored raw.
//

import Foundation
import Testing
@testable import TravelLog

struct WKBPolygonCompactTests {

    private static func data(_ hex: String) -> Data {
        var bytes = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }

    private static let polygonCompact = data(
        "c70103010204008089837b8093bda60382897a000180897aff887aff887a0400c08dc07bc0e2e1a603c09a0c0000c09a0cbf9a0cbf9a0c")
    private static let polygonWKB = data(
        "01030000000200000004000000cdcccccccccc2940666666666626464053fe5a0300002a4066666666662646400000000000002a40"
        + "3333333333334640cdcccccccccc29406666666666264640040000006666666666e629400ad7a3703d2a4640ec51b81e85eb2940"
        + "0ad7a3703d2a4640ec51b81e85eb2940ec51b81e852b46406666666666e629400ad7a3703d2a4640")
    private static let multiCompact = data(
        "c70106030104008089837b8093bda60382897a000180897aff887aff887a0104020102a1f3ffffff7f6640ffbed4b30dffccad9d01"
        + "8087a3e81a00ff887a80897afffda8e71aff887a010401111111111111a13f111111111111b13f111111111111c13f111111111111"
        + "b13f111111111111c13f555555555555c53f111111111111a13f111111111111b13f")
    private static let multiWKB = data(
        "01060000000300000001030000000100000004000000cdcccccccccc2940666666666626464053fe5a0300002a406666666666264640"
        + "0000000000002a403333333333334640cdcccccccccc2940666666666626464001030000000100000004000000cdcccccccc7c66c0"
        + "00000000008030c0a1f3ffffff7f664000000000008030c0cdcccccccc7c664066666666666630c0cdcccccccc7c66c000000000008030c0"
        + "01030000000100000004000000111111111111a13f111111111111b13f111111111111c13f111111111111b13f111111111111c13f"
        + "555555555555c53f111111111111a13f111111111111b13f")

    private static func bits(_ polygon: WKBPolygon) -> [[[UInt64]]] {
        polygon.rings.map { $0.map { $0.map(\.bitPattern) } }
    }

    @Test("compact blobs decode to the WKB's coordinates bit for bit, with the same bounds",
          arguments: [(polygonCompact, polygonWKB), (multiCompact, multiWKB)])
    func compactMatchesWKB(compact: Data, wkb: Data) throws {
        #expect(compact.first == WKBPolygon.compactMagic)
        let packed = try #require(WKBPolygon(data: compact))
        let original = try #require(WKBPolygon(data: wkb))
        #expect(Self.bits(packed) == Self.bits(original))
        let packedBounds = packed.ringBounds.joined().map { [$0.minX, $0.maxX, $0.minY, $0.maxY].map(\.bitPattern) }
        let originalBounds = original.ringBounds.joined().map { [$0.minX, $0.maxX, $0.minY, $0.maxY].map(\.bitPattern) }
        #expect(packedBounds == originalBounds)
        #expect(packed.contains(lon: 12.95, lat: 44.35) == original.contains(lon: 12.95, lat: 44.35))
    }

    @Test("every truncation and a trailing byte are rejected", arguments: [polygonCompact, multiCompact])
    func truncationsAreNil(compact: Data) {
        for length in 0..<compact.count {
            #expect(WKBPolygon(data: compact.prefix(length)) == nil, "length \(length)")
        }
        #expect(WKBPolygon(data: compact + Data([0])) == nil)
    }

    @Test("an unknown version, geometry type or ring mode is rejected")
    func unknownHeadersAreNil() {
        var version = Self.polygonCompact
        version[1] = 2
        var geometry = Self.polygonCompact
        geometry[2] = 1
        var mode = Self.polygonCompact
        mode[6] = 7  // the first ring's mode byte
        // A Polygon that claims two polygons.
        var count = Self.polygonCompact
        count[3] = 2
        for blob in [version, geometry, mode, count] {
            #expect(WKBPolygon(data: blob) == nil)
        }
    }

    @Test("exception indexes out of range or out of order are rejected")
    func badExceptionsAreNil() {
        // Header, one polygon, one ring of 4 vertices in mode 2 with two exceptions.
        func blob(_ first: UInt8, _ second: UInt8) -> Data {
            var d = Data([0xC7, 0x01, 0x03, 0x01, 0x01, 0x04, 0x02, 0x02])
            for index in [first, second] {
                d.append(index)
                withUnsafeBytes(of: (1.5).bitPattern.littleEndian) { d.append(contentsOf: $0) }
            }
            d.append(contentsOf: [UInt8](repeating: 0, count: 8))  // eight zero deltas
            return d
        }
        #expect(WKBPolygon(data: blob(1, 3)) != nil)
        #expect(WKBPolygon(data: blob(3, 1)) == nil)
        #expect(WKBPolygon(data: blob(1, 1)) == nil)
        #expect(WKBPolygon(data: blob(1, 8)) == nil)
    }

    @Test("an overlong varint is rejected, not wrapped")
    func overlongVarintIsNil() {
        var d = Data([0xC7, 0x01, 0x03, 0x01, 0x01, 0x01, 0x00])
        d.append(contentsOf: [UInt8](repeating: 0xFF, count: 10))
        d.append(0x01)
        d.append(0x00)
        #expect(WKBPolygon(data: d) == nil)
        // Ten bytes whose last carries a bit past 64 (a terminating 2).
        var past = Data([0xC7, 0x01, 0x03, 0x01, 0x01, 0x01, 0x00])
        past.append(contentsOf: [UInt8](repeating: 0x80, count: 9))
        past.append(0x02)
        past.append(0x00)
        #expect(WKBPolygon(data: past) == nil)
    }

    @Test("grid keys that overflow 64 bits are rejected, not wrapped")
    func keyOverflowIsNil() {
        // One ring of one vertex: x deltas Int64.max then +1 overflow on a
        // second vertex. zigzag(Int64.max) = UInt64.max - 1, zigzag(1) = 2.
        func varint(_ value: UInt64) -> [UInt8] {
            var value = value, out: [UInt8] = []
            repeat {
                var byte = UInt8(value & 0x7F)
                value >>= 7
                if value != 0 { byte |= 0x80 }
                out.append(byte)
            } while value != 0
            return out
        }
        var d = Data([0xC7, 0x01, 0x03, 0x01, 0x01, 0x02, 0x00])
        d.append(contentsOf: varint(UInt64.max - 1))
        d.append(contentsOf: varint(0))
        d.append(contentsOf: varint(2))
        d.append(contentsOf: varint(0))
        #expect(WKBPolygon(data: d) == nil)
        // The same blob one step short of the overflow decodes.
        var fits = Data([0xC7, 0x01, 0x03, 0x01, 0x01, 0x02, 0x00])
        fits.append(contentsOf: varint(UInt64.max - 3))
        fits.append(contentsOf: varint(0))
        fits.append(contentsOf: varint(2))
        fits.append(contentsOf: varint(0))
        #expect(WKBPolygon(data: fits) != nil)
    }
}
