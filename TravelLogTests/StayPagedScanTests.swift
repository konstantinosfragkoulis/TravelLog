//
//  StayPagedScanTests.swift
//  TravelLogTests
//
//  `ModelContainer.forEachScalarPage` is how the widget snapshot reads
//  visited and transit stays: scalar columns in keyset pages. These pin that
//  paging visits every matching row exactly once, in one global order, and
//  that the paged aggregates equal the one-array ones.
//

import Foundation
import Testing
@testable import TravelLog

@Suite("Stay paged scan")
@MainActor
struct StayPagedScanTests {

    private func makeStore() throws -> ModelContainer {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<235 {
            // Blocks of 5 rows (3 of them visited) share one start time, so the
            // row-paging boundaries below (50 and 100) fall inside a tie and only
            // the id tiebreak keeps the pages disjoint. Place, hex and country
            // advance with the index, so each page contributes values no other
            // page has.
            let block = index / 5
            let start = base.addingTimeInterval(Double(block) * 3_600)
            let stay = Stay(
                startTime: start, endTime: start.addingTimeInterval(300),
                centroidLatitude: -40 + Double(block) * 1.5,
                centroidLongitude: -60 + Double(block) * 2,
                h3IndexRes6: index % 13 == 0 ? "" : "86cell\(block)",
                pingCount: 1, distanceFromHomeKm: 10, pingIDs: [])
            stay.category = [.home, .routine, .destination, .transit, .unclassified][index % 5]
            stay.isoCountryCode = index % 7 == 0 ? nil : "C\(block)"
            context.insert(stay)
        }
        try context.save()
        return container
    }

    @Test("paging visits every matching row exactly once, across three pages")
    func pagedRowsMatchFullFetch() throws {
        let container = try makeStore()
        let all = try ModelContext(container).fetch(
            FetchDescriptor<Stay>(predicate: Stay.visitedCategoriesPredicate()))
        #expect(all.count == 141)

        var seen: [UUID] = []
        var starts: [Date] = []
        var pages = 0
        try container.forEachScalarPage(
            Stay.self, columns: [\.id, \.startTime], matching: Stay.visitedCategoriesPredicate(),
            orderedBy: [\.startTime, \.id], pageSize: 50
        ) { rows in
            seen.append(contentsOf: rows.compactMap { UUID(sqlValue: $0[0]) })
            starts.append(contentsOf: rows.compactMap { Date(sqlValue: $0[1]) })
            pages += 1
        }
        #expect(pages == 3)
        #expect(seen.count == all.count)
        #expect(Set(seen) == Set(all.map(\.id)))
        // One global order across pages, and the boundaries really split ties.
        #expect(starts == starts.sorted())
        #expect(starts[49] == starts[50])
        #expect(starts[99] == starts[100])
    }

    @Test("paged aggregates equal the one-array aggregates")
    func pagedAggregatesMatchFullFetch() throws {
        let container = try makeStore()
        let all = try ModelContext(container).fetch(
            FetchDescriptor<Stay>(predicate: Stay.visitedCategoriesPredicate()))

        var countries = Set<String>()
        var hexes = Set<String>()
        var cities = Stay.CityCountAccumulator()
        try container.forEachScalarPage(
            Stay.self,
            columns: [\.isoCountryCode, \.h3IndexRes6, \.centroidLatitude, \.centroidLongitude],
            matching: Stay.visitedCategoriesPredicate(), orderedBy: [\.startTime, \.id], pageSize: 40
        ) { rows in
            for row in rows {
                let hex = String(sqlValue: row[1]) ?? ""
                if let code = String?(sqlValue: row[0]) ?? nil { countries.insert(code) }
                if !hex.isEmpty { hexes.insert(hex) }
                cities.add(
                    h3IndexRes6: hex,
                    latitude: Double(sqlValue: row[2]) ?? 0, longitude: Double(sqlValue: row[3]) ?? 0)
            }
        }
        #expect(countries == Set(all.compactMap(\.isoCountryCode)))
        #expect(hexes == Set(all.map(\.h3IndexRes6).filter { !$0.isEmpty }))
        #expect(cities.count() == Stay.deduplicatedCityCount(from: all))
        // 47 blocks, far apart: an accumulator reset between pages would count
        // only the last page's blocks.
        #expect(countries.count == 47)
        #expect(cities.count() >= 47)
    }

    @Test("an empty match calls the body once with no rows and stops")
    func emptyMatch() throws {
        let container = try TestSupport.makeInMemoryContainer()
        var calls = 0
        try container.forEachScalarPage(
            Stay.self, columns: [\.isAirport], matching: Stay.transitCategoryPredicate(),
            orderedBy: [\.startTime, \.id]
        ) { rows in
            calls += 1
            #expect(rows.isEmpty)
        }
        #expect(calls == 1)
    }

    @Test("a row inserted or deleted between pages neither repeats nor skips another row")
    func keysetSurvivesWritesBetweenPages() throws {
        let container = try makeStore()
        let expected = try ModelContext(container).fetch(FetchDescriptor<Stay>(
            predicate: Stay.visitedCategoriesPredicate(),
            sortBy: [SortDescriptor(\.startTime), SortDescriptor(\.id)])).map(\.id)
        let first = try #require(expected.first)
        var seen: [UUID] = []
        var pages = 0
        try container.forEachScalarPage(
            Stay.self, columns: [\.id], matching: Stay.visitedCategoriesPredicate(),
            orderedBy: [\.startTime, \.id], pageSize: 50,
            beforePage: {
                pages += 1
                guard pages == 2 else { return }
                // Delete a row the first page already returned: an OFFSET page
                // would now start one row late and skip a row.
                let writer = ModelContext(container)
                let read = try writer.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.id == first }))
                writer.delete(try #require(read.first))
                try writer.save()
            }
        ) { rows in
            seen.append(contentsOf: rows.compactMap { UUID(sqlValue: $0[0]) })
        }
        #expect(seen == expected)
    }

    @Test("a predicate that does not translate to SQL throws instead of reading a superset")
    func untranslatablePredicateThrows() throws {
        let container = try makeStore()
        #expect(throws: StoreError.self) {
            try container.forEachScalarPage(
                Stay.self, columns: [\.id], matching: #Predicate { $0.h3IndexRes6.contains("cell") },
                orderedBy: [\.startTime, \.id]) { _ in }
        }
    }

    @Test("ordered by a non-unique key alone, the row-order tiebreak still visits every row once",
          arguments: [1, 2, 3, 5])
    func rowOrderBreaksTies(pageSize: Int) throws {
        let container = try makeStore()
        // Blocks of three visited rows share one start time; the fetch's own
        // order is the start time, then row order.
        let expected = try ModelContext(container).fetch(FetchDescriptor<Stay>(
            predicate: Stay.visitedCategoriesPredicate(), sortBy: [SortDescriptor(\.startTime)]))
            .map(\.persistentModelID)
        var seen: [PersistentIdentifier] = []
        try container.forEachScalarPage(
            Stay.self, columns: [\.id], matching: Stay.visitedCategoriesPredicate(),
            orderedBy: [\.startTime], pageSize: pageSize
        ) { rows in
            let ids = rows.compactMap { UUID(sqlValue: $0[0]) }
            let context = ModelContext(container)
            for id in ids {
                let stay = try #require(try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.id == id })).first)
                seen.append(stay.persistentModelID)
            }
        }
        #expect(seen == expected)
    }

    @Test("the widget's travel stats equal the one-array arithmetic at every page size",
          arguments: [1, 2, 7, 50, 141, 2_000])
    func widgetStatsMatchFullFetch(pageSize: Int) throws {
        let container = try makeStore()
        let visited = try ModelContext(container).fetch(
            FetchDescriptor<Stay>(predicate: Stay.visitedCategoriesPredicate()))
        let stats = try Stay.widgetTravelStats(in: container, pageSize: pageSize)
        #expect(stats == (try Stay.widgetTravelStats(in: container, pageSize: 10_000)))
        #expect(stats.countryCodes == Set(visited.compactMap(\.isoCountryCode)))
        #expect(stats.cityCount == Stay.deduplicatedCityCount(from: visited))
        // 47 blocks ~200 km apart: one city each.
        #expect(stats.cityCount == 47)
    }
}
