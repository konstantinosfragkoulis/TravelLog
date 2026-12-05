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
import Testing
@testable import TravelLog

@Suite("HexVisibility hide rule")
struct HexVisibilityTests {

    private func stay(_ hex: String, airborne: Bool = false) -> HexVisibility.TransitStay {
        HexVisibility.TransitStay(h3Index: hex, isAirborne: airborne)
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

    @Test("paged visible hexes equal the distinct-cell scan, across pages")
    func pagedCountMatchesCellScan() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let day = Date(timeIntervalSince1970: 1_750_000_000)
        // 1,300 hidden hexes, only every other one with a row, and 40 cells
        // are visible.
        let hidden = Set((0..<1_300).map { "hidden\($0)" })
        for index in stride(from: 0, to: 1_300, by: 2) {
            context.insert(HexVisit(h3Index: "hidden\(index)", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
        for index in 0..<40 {
            context.insert(HexVisit(h3Index: "visible\(index)", firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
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

    /// Deleting an already-counted row between pages must not shift a later
    /// cell out of the next page.
    @Test("a row deleted between pages does not hide a later cell")
    func rowDeletedBetweenPagesKeepsLaterCells() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let day = Date(timeIntervalSince1970: 1_750_000_000)
        for cell in ["A", "B", "C", "D", "E", "F"] {
            context.insert(HexVisit(h3Index: cell, firstVisited: day, centerLatitude: 0, centerLongitude: 0))
        }
        try context.save()

        var pages = 0
        let count = try HexVisibility.visibleHexVisitCount(hidden: [], in: container, pageSize: 3) {
            pages += 1
            guard pages == 2 else { return }
            let deleting = ModelContext(container)
            let counted = try deleting.fetch(FetchDescriptor<HexVisit>(
                predicate: #Predicate { $0.h3Index == "A" }))
            deleting.delete(try #require(counted.first))
            try deleting.save()
        }
        #expect(pages >= 2)
        #expect(count == 6)
    }

    @Test("paged visible hexes are zero on an empty store")
    func countOnlyEmptyStore() throws {
        let container = try TestSupport.makeInMemoryContainer()
        #expect(try HexVisibility.visibleHexVisitCount(hidden: ["a"], in: container) == 0)
    }
}
