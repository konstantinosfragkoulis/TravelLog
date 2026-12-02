//
//  VisitStayLinksTests.swift
//  TravelLogTests
//
//  A Visit's `stayID` names the stay at its place that overlaps it most.
//  Reconciliation picks a stay the Visit overlaps over a nearer one it does
//  not, clustering re-points a Visit when a stay moves over it, and the
//  one-time launch repair re-points stored links the same way, idempotently.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import TravelLog

/// Counts a clusterer's save attempts across its actor hops.
private final class SaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

@MainActor
@Suite("Visit stay links")
struct VisitStayLinksTests {
    private static let base = Date(timeIntervalSince1970: 1_760_000_000)
    private static let lat = 10.0
    private static let lon = 20.0

    private func at(_ hour: Int, _ minute: Int = 0) -> Date {
        Self.base.addingTimeInterval(TimeInterval(hour * 3_600 + minute * 60))
    }

    private func longitude(metersEast: Double) -> Double {
        Self.lon + metersEast / (111_320 * cos(Self.lat * .pi / 180))
    }

    @discardableResult
    private func insertStay(_ context: ModelContext, start: Date, end: Date,
                            metersEast: Double = 0, pingTimes: [Date] = []) -> Stay {
        let lon = longitude(metersEast: metersEast)
        let cell = H3Service.cellIndex(latitude: Self.lat, longitude: lon) ?? ""
        let pings = pingTimes.map { time -> LocationPing in
            let ping = LocationPing(timestamp: time, latitude: Self.lat, longitude: lon,
                                   horizontalAccuracy: 5, h3IndexRes6: cell)
            ping.isProcessed = true
            context.insert(ping)
            return ping
        }
        let stay = Stay(
            startTime: start, endTime: end, centroidLatitude: Self.lat, centroidLongitude: lon,
            h3IndexRes6: cell, pingCount: pings.count, distanceFromHomeKm: .greatestFiniteMagnitude,
            pingIDs: pings.map(\.id), source: .liveSLC)
        context.insert(stay)
        return stay
    }

    private func insertPing(_ context: ModelContext, at time: Date, metersEast: Double) {
        let lon = longitude(metersEast: metersEast)
        context.insert(LocationPing(
            timestamp: time, latitude: Self.lat, longitude: lon, horizontalAccuracy: 5,
            h3IndexRes6: H3Service.cellIndex(latitude: Self.lat, longitude: lon) ?? ""))
    }

    @discardableResult
    private func insertVisit(_ context: ModelContext, arrival: Date, departure: Date?,
                             metersEast: Double = 0, stayID: UUID? = nil,
                             processed: Bool = false) -> Visit {
        let visit = Visit(
            arrivalDate: arrival, departureDate: departure,
            latitude: Self.lat, longitude: longitude(metersEast: metersEast),
            horizontalAccuracy: 10, receivedAt: departure ?? arrival,
            stayID: stayID, isProcessed: processed)
        context.insert(visit)
        return visit
    }

    private func visit(_ id: UUID, in container: ModelContainer) throws -> Visit {
        try #require(try ModelContext(container).fetch(FetchDescriptor<Visit>(
            predicate: #Predicate { $0.id == id })).first)
    }

    private func span(_ id: UUID, _ start: Date, _ end: Date, metersEast: Double = 0) -> VisitStayLinks.StaySpan {
        VisitStayLinks.StaySpan(id: id, start: start, end: end,
                                latitude: Self.lat, longitude: longitude(metersEast: metersEast))
    }

    // MARK: - The rule

    @Test("a link moves only to a stay at the place that overlaps the Visit strictly more")
    func betterHostRule() {
        let current = UUID(), other = UUID(), far = UUID()
        func host(_ candidates: [VisitStayLinks.StaySpan], current: UUID? = current) -> UUID? {
            VisitStayLinks.betterHost(
                visitStart: at(10), visitEnd: at(12), latitude: Self.lat, longitude: Self.lon,
                current: current, candidates: candidates)
        }
        // The linked stay ended before the Visit; another holds it.
        #expect(host([span(current, at(7), at(8)), span(other, at(9), at(13), metersEast: 1_000)]) == other)
        // Equal overlap keeps the link, even for a nearer stay:
        // reconciliation broke that tie for the whole sibling group.
        #expect(host([span(current, at(9), at(13), metersEast: 800), span(other, at(9), at(13))]) == nil)
        #expect(host([span(current, at(9), at(11)), span(other, at(11), at(13))]) == nil)
        // Strictly more overlap wins.
        #expect(host([span(current, at(9), at(10, 30)), span(other, at(10, 30), at(13))]) == other)
        // A linked stay beyond the place radius is not a host, however much
        // it overlaps.
        #expect(host([span(current, at(9), at(13), metersEast: 3_500), span(other, at(11), at(13))]) == other)
        // Beyond the place radius nothing is a host.
        #expect(host([span(current, at(7), at(8)), span(far, at(9), at(13), metersEast: 3_500)]) == nil)
        // A stay the Visit does not overlap never takes the link.
        #expect(host([span(current, at(7), at(8)), span(other, at(13), at(14))]) == nil)
        // A missing linked stay gives way to one the Visit lies in.
        #expect(host([span(other, at(9), at(13))]) == other)
        #expect(host([span(other, at(9), at(13))], current: nil) == other)
    }

    // MARK: - Reconciliation

    /// A nearer stay that ended hours before the Visit cannot hold it past
    /// the stay between them: the Visit's link and interval go to the stay it
    /// overlaps, and the nearer stay keeps its end.
    @Test func overlappingStayOutranksANearerOneHoursAway() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let nearer = insertStay(context, start: at(7), end: at(8), pingTimes: [at(7), at(8)])
        let overlapping = insertStay(
            context, start: at(9, 30), end: at(14), metersEast: 1_000, pingTimes: [at(9, 30), at(14)])
        let visit = insertVisit(context, arrival: at(10), departure: at(13))
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        #expect(try self.visit(visit.id, in: container).stayID == overlapping.id)
        let stays = try ModelContext(container).fetch(FetchDescriptor<Stay>())
        #expect(stays.first { $0.id == nearer.id }?.endTime == at(8))
        let departed = try Visit.departedStayIDs(in: ModelContext(container))
        #expect(departed == [overlapping.id])
    }

    /// Reconciliation and the link keep one ranking: of two stays the
    /// Visit overlaps, the one overlapping more hosts it even when the
    /// other is nearer, so the stay the Visit reshapes is the one it names
    /// and the nearer stay keeps its end.
    @Test func reconciliationRanksHostsAsTheLinkDoes() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let nearer = insertStay(context, start: at(9), end: at(11), metersEast: 100, pingTimes: [at(9), at(11)])
        let longer = insertStay(
            context, start: at(11), end: at(15), metersEast: 1_000, pingTimes: [at(11), at(15)])
        let visit = insertVisit(context, arrival: at(10), departure: at(14))
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        #expect(try self.visit(visit.id, in: container).stayID == longer.id)
        let stays = try ModelContext(container).fetch(FetchDescriptor<Stay>())
        #expect(stays.first { $0.id == nearer.id }?.endTime == at(11))
        #expect(AppDelegate.relinkVisitStays(modelContainer: container) == 0)
    }

    /// A stored link to a stay the Visit never lay in moves when clustering
    /// grows another stay over the Visit.
    @Test func clusteringRepointsAVisitAStayGrowsOver() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let stale = insertStay(context, start: at(7), end: at(8), pingTimes: [at(7), at(8)])
        let holder = insertStay(
            context, start: at(9), end: at(10), metersEast: 200, pingTimes: [at(9), at(10)])
        let visit = insertVisit(
            context, arrival: at(10, 30), departure: at(12), stayID: stale.id, processed: true)
        insertPing(context, at: at(12, 30), metersEast: 200)
        try context.save()
        // Neither stay overlaps the Visit yet: the stored link stands.
        #expect(AppDelegate.relinkVisitStays(modelContainer: container) == 0)

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        #expect(try self.visit(visit.id, in: container).stayID == holder.id)
        #expect(try Visit.departedStayIDs(in: ModelContext(container)) == [holder.id])
    }

    /// A Visit of several days reaching into the moved span from long before
    /// it is re-pointed too, by its departure: an imported row's receipt
    /// can be its arrival.
    @Test(arguments: [false, true])
    func clusteringRepointsALongVisitReachingIntoTheSpan(receivedAtArrival: Bool) async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let stale = insertStay(context, start: at(7), end: at(8), pingTimes: [at(7), at(8)])
        let holder = insertStay(
            context, start: at(48), end: at(81), metersEast: 200, pingTimes: [at(48), at(81)])
        let visit = insertVisit(
            context, arrival: at(10), departure: at(82), stayID: stale.id, processed: true)
        if receivedAtArrival { visit.receivedAt = at(10) }
        insertPing(context, at: at(81, 30), metersEast: 200)
        try context.save()

        _ = await StayClusterer(modelContainer: container).clusterUnprocessedPings()

        #expect(try self.visit(visit.id, in: container).stayID == holder.id)
    }

    /// Stays a committed ping batch moved stay owed when the Visit save after
    /// it fails: the next run re-points their Visits, and the launch repair
    /// is re-armed in case the process ends first.
    @Test func failedVisitSaveLeavesTheRelinkOwed() async throws {
        let suiteName = "VisitStayLinksTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: AppDelegate.visitStayRelinkCompletedKey)
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let stale = insertStay(context, start: at(7), end: at(8), pingTimes: [at(7), at(8)])
        let holder = insertStay(
            context, start: at(9), end: at(10), metersEast: 200, pingTimes: [at(9), at(10)])
        let visit = insertVisit(
            context, arrival: at(10, 30), departure: at(12), stayID: stale.id, processed: true)
        insertPing(context, at: at(12, 30), metersEast: 200)
        try context.save()
        let clusterer = StayClusterer(modelContainer: container)
        let saves = SaveCounter()

        let failed = await clusterer.clusterUnprocessedPingsReportingChanges(
            defaults: UserDefaults(suiteName: suiteName)!, beforeSave: {
                if saves.next() == 2 { throw CocoaError(.fileWriteUnknown) }
            })
        #expect(failed.failed)
        #expect(!defaults.bool(forKey: AppDelegate.visitStayRelinkCompletedKey))
        #expect(try ModelContext(container).fetch(FetchDescriptor<LocationPing>()).allSatisfy(\.isProcessed))
        #expect(try self.visit(visit.id, in: container).stayID == stale.id)

        _ = await clusterer.clusterUnprocessedPings()
        #expect(try self.visit(visit.id, in: container).stayID == holder.id)
    }

    /// The canonical Visit of a stay's geometry treats a closing callback
    /// whose arrival was re-estimated as the open row's visit: one Visit,
    /// the closed one, sets the start and the place.
    @Test func stayGeometryJoinsReestimatedArrivals() throws {
        let open = StayGeometryVisit(
            id: UUID(), arrivalDate: at(10), departureDate: nil, latitude: Self.lat,
            longitude: longitude(metersEast: 0), horizontalAccuracy: 5, receivedAt: at(10, 5))
        let closed = StayGeometryVisit(
            id: UUID(), arrivalDate: at(10).addingTimeInterval(3), departureDate: at(12),
            latitude: Self.lat, longitude: longitude(metersEast: 40), horizontalAccuracy: 30,
            receivedAt: at(12))
        let geometry = try #require(StayGeometry.recompute(
            from: [], visits: [open, closed], earliestAllowedStart: nil, latestAllowedEnd: nil))
        #expect(geometry.startTime == closed.arrivalDate)
        #expect(geometry.endTime == at(12))
        #expect(geometry.centroidLongitude == closed.longitude)
    }

    // MARK: - Launch repair

    @Test("the launch repair re-points stored links once and is a no-op after")
    func launchRepairIsIdempotent() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let first = insertStay(context, start: at(7), end: at(8))
        let second = insertStay(context, start: at(8, 0), end: at(15), metersEast: 300)
        // Linked to a stay that ended before it arrived.
        let stale = insertVisit(context, arrival: at(10), departure: at(12), stayID: first.id, processed: true)
        // Linked right; the repair leaves it.
        let right = insertVisit(context, arrival: at(7), departure: at(8), stayID: first.id, processed: true)
        // Open, its last receipt half an hour on, linked to a stay it never
        // lay in; read to its receipt, it lies in the second.
        let open = insertVisit(context, arrival: at(13), departure: nil, stayID: first.id, processed: true)
        open.receivedAt = at(13, 30)
        try context.save()

        #expect(AppDelegate.relinkVisitStays(modelContainer: container) == 2)
        #expect(try visit(stale.id, in: container).stayID == second.id)
        #expect(try visit(right.id, in: container).stayID == first.id)
        #expect(try visit(open.id, in: container).stayID == second.id)
        #expect(AppDelegate.relinkVisitStays(modelContainer: container) == 0)
    }
}
