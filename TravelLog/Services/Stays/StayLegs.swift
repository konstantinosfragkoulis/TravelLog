//
//  StayLegs.swift
//  TravelLog
//

import CoreLocation
import Foundation
import SwiftData

/// Stored leg distances belong to exact geometry: a stay's
/// `distanceFromPreviousKm` is measured from its predecessor's centroid to
/// its own, so a writer that moves a centroid owes both the stay's inbound
/// leg and the next stay's a new measurement, in the same save.
///
/// A leg is released as interval moves release one: its mode and distance
/// are cleared, and the transit drain (`transitFromPreviousRaw == nil`)
/// judges and measures it again. The user's Not a Flight is kept with its
/// distance, as interval moves and insertions keep it.
///
/// A leg is released only when the distance it would measure now differs
/// from the stored one by more than `settledMeters`. A centroid is the mean
/// of fixes accurate to tens of metres (5 to 65 m for most live fixes), so
/// each new fix nudges it by a few metres; a leg that moved less than this
/// moved within its own measurement noise. Without the floor the ongoing
/// stay's leg would be released, saved and judged again on every fix.
nonisolated enum StayLegs {

    static let settledMeters: Double = 100

    /// The stay `stay`'s inbound leg is measured from, as `TransitInferer`
    /// reads it (`FlightJudge.Timeline.previous`): the latest-ending other
    /// stay that ends before it starts, equal ends broken on the larger
    /// uuidString. Every stay sharing that end is read, so the tie is
    /// decided among all of them.
    static func predecessor(of stay: Stay, in context: ModelContext) throws -> Stay? {
        let start = stay.startTime
        let id = stay.id
        var latest = FetchDescriptor<Stay>(
            predicate: #Predicate { $0.endTime < start && $0.id != id },
            sortBy: [SortDescriptor(\.endTime, order: .reverse)])
        latest.fetchLimit = 4
        guard let end = try context.fetch(latest).first(where: { !$0.isDeleted })?.endTime else { return nil }
        let tied = try context.fetch(FetchDescriptor<Stay>(
            predicate: #Predicate { $0.endTime == end && $0.id != id }))
        return tied.filter { !$0.isDeleted }.max { $0.id.uuidString < $1.id.uuidString }
    }

    /// Rows read per page while looking for the stays measured from one.
    private static let successorPage = 8

    /// The stays whose inbound leg is measured from `stay`: every other
    /// stay starting after it ends whose predecessor it is. Several can
    /// share it (stays that overlap each other, UUID twins). Read in start
    /// order until a stay that started after `stay` ended before the next
    /// one starts: from there on that stay, or a later one, is nearer.
    static func successors(of stay: Stay, in context: ModelContext) throws -> [Stay] {
        let end = stay.endTime
        let id = stay.id
        var found: [Stay] = []
        var nearest: (end: Date, id: UUID)?
        var offset = 0
        while true {
            var page = FetchDescriptor<Stay>(
                predicate: #Predicate { $0.startTime > end && $0.id != id },
                sortBy: [SortDescriptor(\.startTime, order: .forward)])
            page.fetchLimit = successorPage
            page.fetchOffset = offset
            let rows = try context.fetch(page)
            for next in rows where !next.isDeleted {
                if let nearest, nearest.end < next.startTime, nearest.id != next.id { return found }
                if try predecessor(of: next, in: context)?.id == id { found.append(next) }
                if nearest.map({ next.endTime < $0.end }) ?? true { nearest = (next.endTime, next.id) }
            }
            guard rows.count == successorPage else { return found }
            offset += successorPage
        }
    }

    /// Releases `stay`'s inbound leg from `origin` if it moved past the floor.
    static func releaseIfMoved(_ stay: Stay, from origin: Stay) {
        guard let stored = stay.distanceFromPreviousKm,
              stay.transitFromPreviousRaw != TransitMode.notFlight.rawValue else { return }
        let measured = TransitInferer.legDistanceKm(
            from: CLLocationCoordinate2D(latitude: origin.centroidLatitude, longitude: origin.centroidLongitude),
            to: CLLocationCoordinate2D(latitude: stay.centroidLatitude, longitude: stay.centroidLongitude))
        guard abs(measured - stored) * 1_000 > settledMeters else { return }
        stay.transitFromPreviousRaw = nil
        stay.distanceFromPreviousKm = nil
    }

    /// Releases, where they moved past the floor, the inbound legs of
    /// `stays` (whose centroids moved) and of the stays measured from each. Call
    /// after the move. Throws on a failed read.
    static func releaseLegs(aroundMoved stays: [Stay], in context: ModelContext) throws {
        for stay in stays where !stay.isDeleted {
            if let origin = try predecessor(of: stay, in: context) {
                releaseIfMoved(stay, from: origin)
            }
            for next in try successors(of: stay, in: context) {
                releaseIfMoved(next, from: stay)
            }
        }
    }
}
