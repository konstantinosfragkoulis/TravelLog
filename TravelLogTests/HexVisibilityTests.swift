//
//  HexVisibilityTests.swift
//  TravelLogTests
//
//  Pins the shared map/Stats hide rule: a hex is hidden only when EVERY transit
//  stay touching it was a fix in the air. Ground transit (driving, ferry,
//  walking, every airport the user stood in) and real visits keep the hex
//  visible. The airborne stays themselves are pinned in
//  `FlightLegVisibilityTests`.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@Suite("HexVisibility hide rule")
struct HexVisibilityTests {

    private func stay(_ hex: String, airborne: Bool = false) -> HexVisibility.TransitStay {
        HexVisibility.TransitStay(h3Index: hex, isAirborne: airborne)
    }

    @Test("a ground (driving / unknown-ground / airport) transit hex is shown")
    func groundTransitShown() {
        let hidden = HexVisibility.hiddenHexes(transit: [stay("A")], realHexes: [])
        #expect(hidden.isEmpty)
    }

    @Test("an airborne transit hex is hidden")
    func airborneHidden() {
        let hidden = HexVisibility.hiddenHexes(transit: [stay("A", airborne: true)], realHexes: [])
        #expect(hidden == ["A"])
    }

    @Test("a hex with both an airborne stay and a ground stay is shown (ground wins)")
    func mixedAirborneAndGroundShown() {
        let hidden = HexVisibility.hiddenHexes(transit: [stay("A", airborne: true), stay("A")], realHexes: [])
        #expect(hidden.isEmpty)
    }

    @Test("an airborne transit hex that is also a real-visit hex is shown")
    func realVisitWins() {
        let hidden = HexVisibility.hiddenHexes(transit: [stay("A", airborne: true)], realHexes: ["A"])
        #expect(hidden.isEmpty)
    }

    @Test("an empty h3 index is ignored")
    func emptyHexIgnored() {
        let hidden = HexVisibility.hiddenHexes(transit: [stay("", airborne: true)], realHexes: [])
        #expect(hidden.isEmpty)
    }

    @Test("mixed fixture: only the all-airborne, non-real hexes are hidden")
    func mixedFixture() {
        let transit = [
            stay("road1"), stay("road2"),                      // road trip → shown
            stay("sky1", airborne: true),                      // in the air → hidden
            stay("airport1"),                                  // airport stood in → shown
            stay("mixed", airborne: true), stay("mixed"),      // air + ground → shown
            stay("realSky", airborne: true),                   // in the air, but a real hex → shown
        ]
        let hidden = HexVisibility.hiddenHexes(transit: transit, realHexes: ["realSky"])
        #expect(hidden == ["sky1"])
    }

    @Test("paged visible hexes equal the distinct-cell scan, across pages")
    func pagedCountMatchesCellScan() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let day = Date(timeIntervalSince1970: 1_750_000_000)
        // 1,300 hidden hexes, only every other one with a row; one hidden and
        // one visible hex hold two rows each (a retained dedup group), and 40
        // cells are visible: the count is per cell, not per row.
        let hidden = Set((0..<1_300).map { "hidden\($0)" })
        for index in stride(from: 0, to: 1_300, by: 2) {
            context.insert(HexVisit(h3Index: "hidden\(index)", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
        context.insert(HexVisit(h3Index: "hidden0", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        for index in 0..<40 {
            context.insert(HexVisit(h3Index: "visible\(index)", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
        context.insert(HexVisit(h3Index: "visible0", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        try context.save()

        let cells = Set(try context.fetch(FetchDescriptor<HexVisit>()).map(\.h3Index))
        let scanned = cells.count {
            HexVisibility.isVisible(h3Index: $0, hidden: hidden, isRenderable: { _ in true })
        }
        #expect(scanned == 40)
        for pageSize in [7, 2_000] {
            #expect(try HexVisibility.visibleHexVisitCount(
                hidden: hidden, in: container, pageSize: pageSize) == scanned)
        }
        #expect(try HexVisibility.visibleHexVisitCount(hidden: [], in: container) == cells.count)
        #expect(try HexVisibility.visibleHexVisitCount(hidden: ["absent"], in: container) == cells.count)
    }

    /// Dedup deleting an already-counted duplicate between pages must not
    /// shift a later cell out of the next page.
    @Test("a duplicate deleted between pages does not hide a later cell")
    func duplicateDeletedBetweenPagesKeepsLaterCells() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let day = Date(timeIntervalSince1970: 1_750_000_000)
        for cell in ["A", "A", "B", "C", "D", "E"] {
            context.insert(HexVisit(h3Index: cell, firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
        try context.save()

        var pages = 0
        let count = try HexVisibility.visibleHexVisitCount(hidden: [], in: container, pageSize: 3) {
            pages += 1
            guard pages == 2 else { return }
            let dedup = ModelContext(container)
            let copies = try dedup.fetch(FetchDescriptor<HexVisit>(
                predicate: #Predicate { $0.h3Index == "A" }))
            dedup.delete(try #require(copies.first))
            try dedup.save()
        }
        #expect(pages >= 2)
        #expect(count == 5)
    }

    @Test("paged visible hexes are zero on an empty store")
    func countOnlyEmptyStore() throws {
        let container = try TestSupport.makeInMemoryContainer()
        #expect(try HexVisibility.visibleHexVisitCount(hidden: ["a"], in: container) == 0)
    }
}
