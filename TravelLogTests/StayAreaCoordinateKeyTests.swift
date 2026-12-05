//
//  StayAreaCoordinateKeyTests.swift
//  TravelLogTests
//
//  `StayAreaTable.coordinateKey` prints the memo key's coordinates with
//  `vsnprintf`. It must give `String(format: "%.4f|%.4f", ...)`'s text for
//  every double: round and half-way coordinates, signed zeros, huge,
//  tiny, infinite and NaN values, and random bit patterns.
//

import Foundation
import Testing
@testable import TravelLog

struct StayAreaCoordinateKeyTests {

    private static func formatted(_ latitude: Double, _ longitude: Double) -> String {
        String(format: "%.4f|%.4f", latitude, longitude)
    }

    @Test("the key's coordinates read as String(format:) printed them")
    func matchesStringFormat() {
        let specials: [Double] = [
            0, -0.0, .nan, -.nan, .infinity, -.infinity, 1e300, -1e300, 5e-324, 0.00005, -0.00005, 0.00015,
            0.00025, 1.23455, 89.99995, -90, 180, -180, 1e15, 1e40, .greatestFiniteMagnitude, .ulpOfOne, 38, 23.7,
        ]
        for latitude in specials {
            for longitude in specials {
                #expect(StayAreaTable.coordinateKey(latitude, longitude) == Self.formatted(latitude, longitude))
            }
        }
        var rng = SplitMix64(state: 0x4B_E7)
        for _ in 0..<(TestSupport.soak ? 1_000_000 : 20_000) {
            let latitude = Double(rng.next() % 1_800_001) / 10_000 - 90 + (rng.next() % 2 == 0 ? 0.00005 : 0)
            let longitude = Double(rng.next() % 3_600_000_001) / 10_000_000 - 180
            #expect(StayAreaTable.coordinateKey(latitude, longitude) == Self.formatted(latitude, longitude))
            let wild = (Double(bitPattern: rng.next()), Double(bitPattern: rng.next()))
            #expect(StayAreaTable.coordinateKey(wild.0, wild.1) == Self.formatted(wild.0, wild.1))
        }
    }
}
