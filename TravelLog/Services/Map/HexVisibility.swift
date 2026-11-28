//
//  HexVisibility.swift
//  TravelLog
//

import Foundation
import SwiftData

/// Single source of truth for which explored hexes the **Exploration map**
/// (`HexMapView`), the **Stats** "Hexes explored" counter and the Travel Stats
/// widget hide.
///
/// # The rule
///
/// A hex is hidden only when EVERY transit stay touching it was a fix **in
/// the air**, and no real visit (home / routine / destination) touches it.
/// Anywhere the user was on the ground shows: a road trip's moving stays, a
/// ferry, a walk, and every airport they departed from, landed at or changed
/// planes in.
///
/// # In the air
///
/// `FlightJudge` cuts the timeline into journeys at anchors (an airport
/// stay, a stay of real dwell, a stay before a long silence) and keeps a
/// journey's flight on its first stay after the origin. The stays from that
/// one up to the journey's destination are its waypoints: fixes the phone
/// logged between take-off and landing (a cell fix on the climb, a
/// plane-window photo). Those are the airborne stays (`airborneStayIDs`).
/// The destination is an anchor, so the airport the flight landed at is
/// ground, and so is the one it left from. The judge's own exception
/// carries over: a brief airport-ring fix with the air on both sides of it
/// is an airport overflown, a waypoint.
///
/// The rule used to hide every stay holding `.flight` and every airport
/// stay. That hid the airports the user really stood in (an arrival stay
/// holds its flight), however long they spent there, while the second and
/// later fixes of one flight showed. Reading the journeys fixes both.
///
/// A waypoint after a landing the phone never saw at the airport (the first
/// fix on the taxi ride) is indistinguishable from one in the air and is
/// hidden too: one stray hex, never a country, since country crediting is a
/// separate, destination-only path. All three consumers read the airborne
/// set through `airborneStayIDs(in:)`, so their counts never disagree.
nonisolated enum HexVisibility {

    /// Minimal `Sendable` projection of a transit `Stay` — the only inputs the
    /// rule needs, snapshotted on the caller's actor so no `@Model` crosses a
    /// boundary.
    struct TransitStay: Sendable {
        let h3Index: String
        /// A fix in the air (`airborneStayIDs`), not a place on the ground.
        let isAirborne: Bool
    }

    /// The set of hex indices to HIDE: those whose every touching transit stay
    /// is airborne AND which carry no real-visit stay. A hex with at least one
    /// ground transit stay — or any real-visit stay — is never hidden. Hexes
    /// with no associated stay at all (pings still pending the next clusterer
    /// pass) are not in `transit`, so they are never hidden.
    static func hiddenHexes(transit: [TransitStay], realHexes: Set<String>) -> Set<String> {
        // Per hex: was EVERY transit stay touching it in the air?
        var allAirborneByHex: [String: Bool] = [:]
        for stay in transit where !stay.h3Index.isEmpty {
            let soFar = allAirborneByHex[stay.h3Index] ?? true
            allAirborneByHex[stay.h3Index] = soFar && stay.isAirborne
        }

        var hidden = Set<String>()
        for (hex, allAirborne) in allAirborneByHex where allAirborne && !realHexes.contains(hex) {
            hidden.insert(hex)
        }
        return hidden
    }

    /// Boundary-failure policy: **drop from both**.
    ///
    /// The map inherently drops a hex whose `H3Service.cellBoundary` returns
    /// nil (there is nothing to draw), so a counter that only applies the
    /// hidden set counts MORE than the map shows exactly in the failure case
    /// this shared rule exists to prevent. A hex is visible-and-counted only
    /// when it is not hidden AND renderable.
    ///
    /// `isRenderable` is injected (in the app: `H3Service.cellBoundary(for:)
    /// != nil`) because this file is compiled into the widget target, which
    /// does not link the H3 library. The widget's own counter passes
    /// `{ _ in true }` — it cannot validate indices, an accepted drift
    /// limited to corrupt rows that should not exist (every write path
    /// validates via `H3Service.cellIndex`).
    ///
    /// `HexMapView`'s overlay build applies this definitionally (its
    /// `guard let boundary … else { continue }` IS the renderability drop);
    /// `StatsAggregator` must apply it explicitly through this function so
    /// the two can never drift.
    static func isVisible(
        h3Index: String,
        hidden: Set<String>,
        isRenderable: (String) -> Bool
    ) -> Bool {
        !hidden.contains(h3Index) && isRenderable(h3Index)
    }
}

nonisolated extension HexVisibility {

    /// Distinct cells outside `hidden` among the `HexVisit` rows; rows are not
    /// cells, as `HexVisitDeduplicator` keeps ambiguous same-cell groups.
    /// Equals the distinct `h3Index` values passing `isVisible` with an
    /// always-true `isRenderable`. Reads `h3Index` alone in pages sorted by it,
    /// each in its own context, so only one page is resident: the widget
    /// extension's memory budget is the reason. The sort keeps a cell's rows
    /// adjacent, so comparing with the previous row counts each cell once.
    /// Each page starts after the last cell counted rather than at a row
    /// offset, so dedup deleting a counted duplicate between pages cannot
    /// shift an uncounted cell past the next page; the sort is lexical to
    /// match the predicate's comparison. Any failed page throws; a partial
    /// count is never returned. `beforeCount` runs before each page (a test
    /// checkpoint).
    static func visibleHexVisitCount(
        hidden: Set<String>, in container: ModelContainer, pageSize: Int = 2_000,
        beforeCount: () throws -> Void = {}
    ) throws -> Int {
        var count = 0
        var previous: String?
        while true {
            try beforeCount()
            let fetched = try autoreleasepool {
                let context = ModelContext(container)
                context.autosaveEnabled = false
                var descriptor = FetchDescriptor<HexVisit>(
                    sortBy: [SortDescriptor(\.h3Index, comparator: .lexical)])
                if let last = previous {
                    descriptor.predicate = #Predicate { $0.h3Index > last }
                }
                descriptor.propertiesToFetch = [\.h3Index]
                descriptor.fetchLimit = pageSize
                let page = try context.fetch(descriptor)
                for visit in page {
                    let cell = visit.h3Index
                    guard cell != previous else { continue }
                    previous = cell
                    if !hidden.contains(cell) { count += 1 }
                }
                return page.count
            }
            if fetched < pageSize { return count }
        }
    }
}

// MARK: - In the air

nonisolated extension HexVisibility {

    /// How far before a recorded flight's stay the read reaches for the
    /// journey's origin: `TransitInferer`'s lookback for a predecessor.
    static let flightLookbackSeconds: TimeInterval = 7 * 86_400
    /// How far after it the read reaches for the journey's later stays:
    /// `TransitInferer`'s forward reach. A waypoint past it reads as the
    /// newest stay, an anchor, so the bound can only show a hex.
    static let flightForwardReachSeconds: TimeInterval = 3 * 86_400

    /// The stays that were fixes in the air (`FlightJudge.Timeline.recordedFlights`),
    /// read around every recorded flight: the map's, Stats' and the widget's
    /// one read of it. Only those stays can be in the air, so the read stays
    /// small however long the history is (the widget's memory budget).
    /// Projected scalars only; throws on any failed read, never returning a
    /// partial set.
    static func airborneStayIDs(in context: ModelContext) throws -> Set<UUID> {
        let flightRaw = TransitMode.flight.rawValue
        var flights = FetchDescriptor<Stay>(
            predicate: #Predicate { $0.transitFromPreviousRaw == flightRaw },
            sortBy: [SortDescriptor(\.startTime)])
        flights.propertiesToFetch = [\.startTime]
        let flightStarts = try context.fetch(flights).map(\.startTime)
        guard !flightStarts.isEmpty else { return [] }

        // One window per run of nearby flights.
        var windows: [(from: Date, until: Date)] = []
        for start in flightStarts {
            let from = start.addingTimeInterval(-flightLookbackSeconds)
            let until = start.addingTimeInterval(flightForwardReachSeconds)
            if let last = windows.last, from <= last.until {
                windows[windows.count - 1].until = max(last.until, until)
            } else {
                windows.append((from, until))
            }
        }
        var stays: [Stay] = []
        // A stay straddling two windows is read by both: keep it once.
        var seen = Set<PersistentIdentifier>()
        for window in windows {
            let from = window.from, until = window.until
            var descriptor = FetchDescriptor<Stay>(predicate: #Predicate {
                $0.endTime >= from && $0.startTime < until
            })
            descriptor.propertiesToFetch = [
                \.id, \.startTime, \.endTime, \.centroidLatitude, \.centroidLongitude,
                \.isAirport, \.islandName, \.pingCount, \.sourceRaw, \.transitFromPreviousRaw,
            ]
            for stay in try context.fetch(descriptor) where seen.insert(stay.persistentModelID).inserted {
                stays.append(stay)
            }
        }
        // A visit arrives within its stay, so within these stays' span.
        guard let earliest = stays.map(\.startTime).min(),
              let latest = stays.map(\.endTime).max() else { return [] }
        let departed = try Visit.departedStayIDs(
            arrivingWithin: earliest.addingTimeInterval(-86_400)...max(earliest, latest), in: context)
        return FlightJudge.Timeline(stays.map { $0.flightJudgeStay(departed: departed) })
            .recordedFlights().airborne
    }
}

extension Stay {

    /// The fields of this stay the flight judge reads; `departed` holds the
    /// stays a visit's departure ended (`Visit.departedStayIDs`).
    nonisolated func flightJudgeStay(departed: Set<UUID>) -> FlightJudge.Stay {
        FlightJudge.Stay(
            id: id, start: startTime, end: endTime,
            latitude: centroidLatitude, longitude: centroidLongitude,
            isAirport: isAirport, islandName: islandName, pingCount: pingCount,
            isPhoto: sourceRaw == DataSource.photoImport.rawValue,
            mode: FlightJudge.Mode(raw: transitFromPreviousRaw),
            endIsDeparture: departed.contains(id))
    }
}
