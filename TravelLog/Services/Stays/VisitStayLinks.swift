//
//  VisitStayLinks.swift
//  TravelLog
//

import CoreLocation
import Foundation
import SwiftData

/// When two Core Location visit callbacks describe one visit.
///
/// Core Location reports a visit when it starts and again when it ends, and
/// the closing callback re-estimates the arrival: it can differ from the open
/// callback's by a few seconds (1 to 4 s in recorded data). Distinct visits
/// are far further apart, because a visit lasts a minute or more before the
/// next can begin (recorded arrivals of distinct visits were at least 91 s
/// apart, and no visit was shorter than 68 s), so a 10 s window joins every
/// re-estimate seen while staying far below the shortest real visit.
/// The place test is the clustering radius the recorder and the stay
/// reconciler have always used: a closing estimate moves by tens of metres,
/// so the time window, not the radius, tells visits apart.
nonisolated enum VisitIdentity {
    static let arrivalTolerance: TimeInterval = 10
    static let placeRadiusMeters: Double = StayClusterer.distanceThresholdMeters

    static func isSameVisit(
        arrival: Date, latitude: Double, longitude: Double,
        asArrival otherArrival: Date, latitude otherLatitude: Double, longitude otherLongitude: Double
    ) -> Bool {
        abs(arrival.timeIntervalSince(otherArrival)) <= arrivalTolerance
            && CLLocation(latitude: latitude, longitude: longitude).distance(
                from: CLLocation(latitude: otherLatitude, longitude: otherLongitude))
                <= placeRadiusMeters
    }

    static func isSameVisit(_ visit: Visit, arrival: Date, latitude: Double, longitude: Double) -> Bool {
        isSameVisit(arrival: visit.arrivalDate, latitude: visit.latitude, longitude: visit.longitude,
                    asArrival: arrival, latitude: latitude, longitude: longitude)
    }
}

/// Which stay a Visit's `stayID` names: the stay at its place (within the
/// clustering radius of its coordinate) that overlaps it most. Stays move
/// after a Visit is linked (a later Visit pulls a stay back or pushes its
/// start, a split or an insertion takes part of it, more fixes extend
/// another), so a link set once can come to name a stay the Visit no longer
/// lies in. `Visit.departedStayIDs` and the clusterer's closed backing read
/// these links, so a stale one marks the wrong stay as ended by a departure.
/// Only the link moves; no stay's times change.
nonisolated enum VisitStayLinks {

    /// A stay's interval and place, as the rule reads it.
    struct StaySpan: Sendable {
        let id: UUID
        let start: Date
        let end: Date
        let latitude: Double
        let longitude: Double
    }

    /// The span a Visit occupies: its arrival to its departure, or to its
    /// last receipt while open, as reconciliation reads it.
    static func interval(of visit: Visit) -> (start: Date, end: Date) {
        (visit.arrivalDate, visit.departureDate ?? max(visit.arrivalDate, visit.receivedAt))
    }

    /// The one ranking of stays a Visit overlaps, read by reconciliation
    /// when it picks a host and by `betterHost`: the larger overlap, then
    /// the nearer centroid, then the lower UUID.
    static func prefers(
        _ lhs: (overlap: TimeInterval, distance: Double, id: UUID),
        over rhs: (overlap: TimeInterval, distance: Double, id: UUID)
    ) -> Bool {
        lhs.overlap != rhs.overlap ? lhs.overlap > rhs.overlap
            : lhs.distance != rhs.distance ? lhs.distance < rhs.distance
            : lhs.id.uuidString < rhs.id.uuidString
    }

    /// The stay a Visit should name instead of `current`, nil to keep it.
    /// Hosts are the stays at the Visit's place (within the clustering
    /// radius) that it overlaps. The first host by `prefers` replaces the
    /// link when it overlaps the Visit strictly more than the linked stay
    /// does as a host (a linked stay that is gone, or no longer at the
    /// place, counts as overlapping nothing). Among hosts that overlap
    /// equally the link stays: reconciliation broke that tie for the
    /// Visit's whole sibling group from its canonical row, so a row's own
    /// coordinate must not split the group. Reconciliation's host has the
    /// most overlap when it is picked, so this never undoes a fresh pick.
    /// A link is never moved to a stay the Visit does not overlap.
    static func betterHost(
        visitStart: Date, visitEnd: Date, latitude: Double, longitude: Double,
        current: UUID?, candidates: [StaySpan]
    ) -> UUID? {
        let place = CLLocation(latitude: latitude, longitude: longitude)
        var currentOverlap: TimeInterval = 0
        var best: (id: UUID, overlap: TimeInterval, distance: Double)?
        for span in candidates {
            let shared = max(0, min(span.end, visitEnd).timeIntervalSince(max(span.start, visitStart)))
            guard shared > 0 else { continue }
            let distance = place.distance(from: CLLocation(latitude: span.latitude, longitude: span.longitude))
            guard distance <= VisitIdentity.placeRadiusMeters else { continue }
            if span.id == current { currentOverlap = max(currentOverlap, shared) }
            if let leader = best,
               !prefers((shared, distance, span.id), over: (leader.overlap, leader.distance, leader.id)) {
                continue
            }
            best = (span.id, shared, distance)
        }
        guard let best, best.id != current, best.overlap > currentOverlap else { return nil }
        return best.id
    }

    /// Visits arriving this long before a span are read by arrival alone.
    static let lookback: TimeInterval = 86_400

    /// Re-points every linked Visit that reaches into `span` (arriving in it
    /// or `lookback` before it, or whose interval ends in or after it), and
    /// every Visit linked to `stayIDs`, at its best host.
    /// A nil span reads every linked Visit. Returns how many links moved;
    /// throws on a failed read, before any link moves.
    @discardableResult
    static func relink(
        arrivingIn span: ClosedRange<Date>?, linkedTo stayIDs: Set<UUID> = [],
        in context: ModelContext
    ) throws -> Int {
        var visits: [Visit] = []
        var seen = Set<PersistentIdentifier>()
        func collect(_ fetched: [Visit]) {
            for visit in fetched where !visit.isDeleted && seen.insert(visit.persistentModelID).inserted {
                visits.append(visit)
            }
        }
        if let span {
            let lower = span.lowerBound.addingTimeInterval(-lookback)
            let upper = span.upperBound
            collect(try context.fetch(FetchDescriptor<Visit>(predicate: #Predicate {
                $0.stayID != nil && $0.arrivalDate >= lower && $0.arrivalDate <= upper
            })))
            // A Visit of any length that reaches into the span, by the end
            // `interval(of:)` reads: a closed one's departure, an open one's
            // last receipt (an imported row's receipt need not follow its
            // departure).
            let reach = span.lowerBound
            let never = Date.distantPast
            collect(try context.fetch(FetchDescriptor<Visit>(predicate: #Predicate {
                $0.stayID != nil && $0.arrivalDate <= upper
                    && (($0.departureDate ?? never) >= reach
                        || ($0.departureDate == nil && $0.receivedAt >= reach))
            })))
        } else {
            collect(try context.fetch(FetchDescriptor<Visit>(predicate: #Predicate { $0.stayID != nil })))
        }
        for id in stayIDs {
            let linked: UUID? = id
            collect(try context.fetch(FetchDescriptor<Visit>(predicate: #Predicate { $0.stayID == linked })))
        }
        guard !visits.isEmpty else { return 0 }

        let intervals = visits.map(interval(of:))
        guard let lower = intervals.map(\.start).min(),
              let upper = intervals.map(\.end).max() else { return 0 }
        var descriptor = FetchDescriptor<Stay>(
            predicate: #Predicate { $0.startTime <= upper && $0.endTime >= lower },
            sortBy: [SortDescriptor(\.startTime, order: .forward)])
        descriptor.propertiesToFetch = [\.id, \.startTime, \.endTime, \.centroidLatitude, \.centroidLongitude]
        let stays = try context.fetch(descriptor).filter { !$0.isDeleted }.map {
            StaySpan(id: $0.id, start: $0.startTime, end: $0.endTime,
                     latitude: $0.centroidLatitude, longitude: $0.centroidLongitude)
        }
        guard !stays.isEmpty else { return 0 }
        // The latest end among each prefix: walking back from the last stay
        // starting before a Visit ends stops once no earlier stay reaches it.
        var reach: [Date] = []
        reach.reserveCapacity(stays.count)
        for stay in stays { reach.append(max(reach.last ?? stay.end, stay.end)) }

        var moved = 0
        for (visit, interval) in zip(visits, intervals) {
            var low = 0, high = stays.count
            while low < high {
                let middle = (low + high) / 2
                if stays[middle].start <= interval.end { low = middle + 1 } else { high = middle }
            }
            var candidates: [StaySpan] = []
            var index = low - 1
            while index >= 0, reach[index] >= interval.start {
                if stays[index].end >= interval.start { candidates.append(stays[index]) }
                index -= 1
            }
            guard let host = betterHost(
                visitStart: interval.start, visitEnd: interval.end,
                latitude: visit.latitude, longitude: visit.longitude,
                current: visit.stayID, candidates: candidates) else { continue }
            visit.stayID = host
            moved += 1
        }
        return moved
    }
}
