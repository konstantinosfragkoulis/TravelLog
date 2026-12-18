//
//  StorePredicateFilterPositionTests.swift
//  TravelLogTests
//
//  Pins the predicate translator's filter-position rule: comparisons and
//  membership stay bare (index-searchable) only under the WHERE root and
//  AND/OR, and keep COALESCE wherever a NULL would change the answer (NOT,
//  ==, !=, ??). Every predicate here runs against rows with NULLs, timestamp
//  ties and boundary values, and must return exactly the rows, order and
//  count Swift's own `Predicate.evaluate` gives. The plan tests pin that the
//  live dedup window and id membership search their indexes instead of
//  scanning the ping table.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
@Suite("Store predicate filter position")
struct StorePredicateFilterPositionTests {

    private static let base = Date(timeIntervalSince1970: 1_700_000_000)

    private static func at(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

    /// Rows with timestamp ties, boundary values and NULL optionals.
    private static func seed(_ context: ModelContext) throws -> [LocationPing] {
        let sources = [DataSource.liveSLC.rawValue, DataSource.foregroundStream.rawValue,
                       DataSource.photoImport.rawValue]
        let localities: [String?] = [nil, "Alpha", "beta", "", "Gamma", nil]
        var pings: [LocationPing] = []
        for i in 0..<60 {
            // Minutes 0...29, each twice: ties on every timestamp.
            let ping = LocationPing(
                timestamp: at(Double(i % 30)), latitude: 44.3, longitude: 12.9,
                horizontalAccuracy: Double(i % 7) * 10, h3IndexRes6: "86\(i % 5)")
            ping.sourceRaw = sources[i % sources.count]
            ping.locality = localities[i % localities.count]
            ping.altitude = i % 4 == 0 ? nil : Double(i % 9) * 10
            ping.isGeocoded = i % 3 == 0
            ping.isProcessed = i % 5 == 0
            context.insert(ping)
            pings.append(ping)
        }
        try context.save()
        return pings
    }

    /// The store's answer must equal Swift's, in the same order.
    private func expectSameAsSwift(
        _ predicate: Predicate<LocationPing>, _ label: String,
        context: ModelContext, all: [LocationPing], sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        // Swift's answer: evaluate, then order by timestamp, then insertion.
        let expected = try all.filter { try predicate.evaluate($0) }
            .sorted { ($0.timestamp, $0.persistentBackingData.rowID) < ($1.timestamp, $1.persistentBackingData.rowID) }
            .map(\.id)
        var descriptor = FetchDescriptor<LocationPing>(predicate: predicate, sortBy: [SortDescriptor(\.timestamp)])
        #expect(try context.fetch(descriptor).map(\.id) == expected, "\(label): fetch", sourceLocation: sourceLocation)
        #expect(try context.fetchCount(descriptor) == expected.count, "\(label): count", sourceLocation: sourceLocation)
        #expect(try context.fetchIdentifiers(descriptor) == context.fetch(descriptor).map(\.persistentModelID),
                "\(label): identifiers", sourceLocation: sourceLocation)
        descriptor.fetchLimit = 3
        descriptor.fetchOffset = 2
        #expect(try context.fetch(descriptor).map(\.id) == Array(expected.dropFirst(2).prefix(3)),
                "\(label): window", sourceLocation: sourceLocation)
    }

    @Test("every predicate shape selects exactly Swift's rows")
    func shapesMatchSwift() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let all = try Self.seed(context)
        let lo = Self.at(5), hi = Self.at(12), mid = Self.at(9)
        let live = DataSource.liveSLC.rawValue, stream = DataSource.foregroundStream.rawValue
        let someIDs = [all[1].id, all[7].id, all[33].id, UUID()]
        let noIDs: [UUID] = []
        let names: [String?] = ["Alpha", nil, "Gamma"]
        let nilOnly: [String?] = [nil]
        let plainNames = ["Alpha", "beta", ""]
        // Optional element, no nil in the list: SQL `NULL IN (...)` is NULL,
        // which only a COALESCE turns into Swift's false under NOT or ==.
        let optionalNames: [String?] = ["Alpha", "Gamma"]
        // Captured: a literal `-1` is a UnaryMinus, which runs in Swift.
        let fallback = -1.0
        let cases: [(String, Predicate<LocationPing>)] = [
            ("one-sided range", #Predicate { $0.timestamp >= mid }),
            ("strict range", #Predicate { $0.timestamp > lo && $0.timestamp < hi }),
            ("closed range at ties", #Predicate { $0.timestamp >= lo && $0.timestamp <= hi }),
            ("live dedup window", #Predicate {
                $0.timestamp >= lo && $0.timestamp <= hi && ($0.sourceRaw == live || $0.sourceRaw == stream)
            }),
            ("range OR range", #Predicate { $0.timestamp < lo || $0.timestamp > hi }),
            ("NOT range", #Predicate { !($0.timestamp < mid) }),
            ("NOT inside OR", #Predicate { !($0.timestamp < mid) || $0.isGeocoded }),
            ("comparison == false", #Predicate { ($0.timestamp < mid) == false }),
            ("comparison != true", #Predicate { ($0.timestamp >= mid) != true }),
            ("bool flag IS", #Predicate { $0.isGeocoded == false && $0.timestamp >= lo }),
            ("text range, collation", #Predicate { $0.h3IndexRes6 > "861" && $0.h3IndexRes6 <= "863" }),
            ("nullable text range", #Predicate { $0.locality != nil && $0.locality! >= "Alpha" }),
            ("nil-coalesced range", #Predicate { ($0.altitude ?? fallback) > 20 }),
            ("NOT nil-coalesced range", #Predicate { !(($0.altitude ?? fallback) > 20) }),
            ("id membership", #Predicate { someIDs.contains($0.id) }),
            ("empty membership", #Predicate { noIDs.contains($0.id) }),
            ("NOT empty membership", #Predicate { !noIDs.contains($0.id) }),
            ("NOT id membership", #Predicate { !someIDs.contains($0.id) }),
            ("membership with nil", #Predicate { names.contains($0.locality) }),
            ("NOT membership with nil", #Predicate { !names.contains($0.locality) }),
            ("nil-only membership", #Predicate { nilOnly.contains($0.locality) }),
            ("optional membership", #Predicate { optionalNames.contains($0.locality) }),
            ("NOT optional membership", #Predicate { !optionalNames.contains($0.locality) }),
            ("optional membership == false", #Predicate { optionalNames.contains($0.locality) == false }),
            ("NOT optional membership OR range", #Predicate {
                !optionalNames.contains($0.locality) || $0.timestamp > hi
            }),
            // NULL reaching NOT through a nested OR / AND: only a two-valued
            // membership under the NOT keeps the nil rows.
            ("NOT (optional membership OR range)", #Predicate {
                !(optionalNames.contains($0.locality) || $0.timestamp > hi)
            }),
            ("NOT (optional membership AND range)", #Predicate {
                !(optionalNames.contains($0.locality) && $0.timestamp > lo)
            }),
            ("membership == false", #Predicate { plainNames.contains($0.h3IndexRes6) == false }),
            ("membership OR range", #Predicate { someIDs.contains($0.id) || $0.timestamp > hi }),
            ("NOT (membership AND range)", #Predicate { !(someIDs.contains($0.id) && $0.timestamp > lo) }),
            ("nested OR in AND", #Predicate {
                ($0.timestamp < lo || $0.timestamp >= hi) && ($0.isProcessed || $0.altitude == nil)
            }),
            ("range AND untranslatable", #Predicate {
                $0.timestamp >= lo && $0.h3IndexRes6.contains("2")
            }),
            ("range OR untranslatable", #Predicate {
                $0.timestamp >= hi || $0.h3IndexRes6.contains("2")
            }),
        ]
        for (label, predicate) in cases {
            try expectSameAsSwift(predicate, label, context: context, all: all)
        }

        // Pending changes take the in-memory merge path; it must agree too.
        all[4].timestamp = Self.at(10)
        all[8].locality = nil
        let extra = LocationPing(
            timestamp: Self.at(11), latitude: 44.3, longitude: 12.9, horizontalAccuracy: 5, h3IndexRes6: "862")
        context.insert(extra)
        let pendingAll = all + [extra]
        for (label, predicate) in cases {
            try expectSameAsSwift(predicate, "\(label), pending", context: context, all: pendingAll)
        }
    }

    @Test("only filter-position comparisons and membership lose COALESCE")
    func emittedShape() throws {
        let lo = Self.at(5), hi = Self.at(12)
        let ids = [UUID()]
        func sql(_ predicate: Predicate<LocationPing>, sourceLocation: SourceLocation = #_sourceLocation) -> String {
            let plan = PredicatePlan(predicate, table: LocationPing.table)
            #expect(plan.isExact && plan.whereSQL != nil, "translates in full", sourceLocation: sourceLocation)
            return plan.whereSQL ?? ""
        }
        let live = DataSource.liveSLC.rawValue, stream = DataSource.foregroundStream.rawValue
        let window = sql(#Predicate {
            $0.timestamp >= lo && $0.timestamp <= hi && ($0.sourceRaw == live || $0.sourceRaw == stream)
        })
        #expect(!window.contains("COALESCE") && window.contains(" OR "))
        #expect(!sql(#Predicate { ids.contains($0.id) || $0.timestamp > hi }).contains("COALESCE"))
        #expect(sql(#Predicate { !($0.timestamp < lo) }).contains("COALESCE"))
        #expect(sql(#Predicate { !ids.contains($0.id) }).contains("COALESCE"))
        #expect(sql(#Predicate { ($0.timestamp < lo) == false }).contains("COALESCE"))
        let names: [String?] = ["Alpha"]
        #expect(sql(#Predicate { !(names.contains($0.locality) || $0.timestamp > hi) }).contains("COALESCE"))
        #expect(sql(#Predicate { !(names.contains($0.locality) && $0.timestamp > lo) }).contains("COALESCE"))
        // A Bool flag keeps the `IS ?` shape partial indexes match.
        #expect(sql(#Predicate { $0.isGeocoded == false }) == "(\"is_geocoded\" IS ?)")
    }

    /// EXPLAIN QUERY PLAN for the SQL a fetch with `predicate` sends.
    private func plan(_ predicate: Predicate<LocationPing>, in container: ModelContainer) throws -> String {
        let table = LocationPing.table
        let plan = PredicatePlan(predicate, table: table)
        #expect(plan.isExact)
        let sql = "EXPLAIN QUERY PLAN SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \(plan.whereSQL!) ORDER BY \"pk\""
        let rows = try container.database.read { try $0.query(sql, plan.binds) }
        return rows.compactMap { row -> String? in
            guard case .text(let detail)? = row.last else { return nil }
            return detail
        }.joined(separator: " | ")
    }

    @Test("the live dedup window and id membership search their indexes")
    func indexesAreSearched() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let lo = Self.at(5), hi = Self.at(12)
        let live = DataSource.liveSLC.rawValue, stream = DataSource.foregroundStream.rawValue
        let ids = [UUID(), UUID()]
        let window = try plan(#Predicate {
            $0.timestamp >= lo && $0.timestamp <= hi && ($0.sourceRaw == live || $0.sourceRaw == stream)
        }, in: container)
        // Any index searched by the timestamp range (the live-ping partial
        // index once store migration 2 ran), never a scan of every ping.
        #expect(window.contains("SEARCH location_ping USING") && window.contains("timestamp>")
            && !window.contains("SCAN location_ping"), "\(window)")
        let membership = try plan(#Predicate { ids.contains($0.id) }, in: container)
        #expect(membership.contains("SEARCH") && !membership.contains("SCAN location_ping"), "\(membership)")
    }
}
