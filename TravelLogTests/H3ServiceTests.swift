//
//  H3ServiceTests.swift
//  TravelLogTests
//

import Testing
import Foundation
@testable import TravelLog

/// Pure-function tests for H3Service (lat/lon ⇄ H3 cell). Resolution-independent
/// invariants only, so they hold regardless of the cell resolution H3Service uses.
struct H3ServiceTests {

    // MARK: - Round-trip invariant (exact, resolution-independent)

    /// The center of a cell must map back to that same cell. This is exact and
    /// holds at any H3 resolution, so it's a robust correctness check on the
    /// cellIndex ⇄ centerCoordinate pair without assuming a specific cell size.
    @Test("center of a cell maps back to that cell", arguments: [
        (37.9838, 23.7275),    // Athens
        (59.9436, 10.7463),    // Oslo
        (40.7128, -74.0060),   // New York
        (-33.8688, 151.2093),  // Sydney (southern hemisphere)
        (0.0, 0.0),            // null island / equator+prime-meridian
        (64.1331, -21.8583),   // Reykjavík (high latitude)
    ])
    func centerRoundTripsToSameCell(lat: Double, lon: Double) throws {
        let cell = try #require(H3Service.cellIndex(latitude: lat, longitude: lon))
        let center = try #require(H3Service.centerCoordinate(for: cell))
        let cellOfCenter = try #require(H3Service.cellIndex(latitude: center.latitude,
                                                            longitude: center.longitude))
        #expect(cellOfCenter == cell)
    }

    // MARK: - Boundary

    @Test("cell boundary is a closed polygon of 5 (pentagon) or 6 (hexagon) vertices")
    func boundaryVertexCount() throws {
        let cell = try #require(H3Service.cellIndex(latitude: 48.8106, longitude: 2.3048)) // Paris
        let boundary = try #require(H3Service.cellBoundary(for: cell))
        // H3 cells are hexagons except 12 pentagons per resolution.
        #expect(boundary.count == 6 || boundary.count == 5)
    }

    @Test("isValidCell is true exactly when the cell has a boundary")
    func validityMatchesBoundary() {
        var generator = SplitMix64(state: 21)
        var inputs = ["", "0", "zz", "-1", "ffffffffffffffff", "8f2830828052d25", "0x86abc", "86abc"]
        for _ in 0..<3_000 {
            let lat = Double.random(in: -89.9...89.9, using: &generator)
            let lon = Double.random(in: -180...180, using: &generator)
            guard let cell = H3Service.cellIndex(latitude: lat, longitude: lon) else { continue }
            inputs.append(cell)
            // Corrupt one hex digit: mostly invalid cells, some still valid.
            var digits = Array(cell)
            let at = Int.random(in: 0..<digits.count, using: &generator)
            digits[at] = Array("0123456789abcdef").randomElement(using: &generator)!
            inputs.append(String(digits))
            inputs.append(String(UInt64.random(in: 1...UInt64.max, using: &generator), radix: 16))
        }
        for input in inputs {
            #expect(H3Service.isValidCell(input) == (H3Service.cellBoundary(for: input) != nil), "\(input)")
        }
        #expect(inputs.contains(where: H3Service.isValidCell))
        #expect(inputs.contains(where: { !H3Service.isValidCell($0) }))
    }
}
