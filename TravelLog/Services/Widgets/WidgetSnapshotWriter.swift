//
//  WidgetSnapshotWriter.swift
//  TravelLog
//
//  Reads what the widgets show from the store into a `SharedWidgetSnapshot`,
//  writes it into the App Group, and reloads the widgets whose part changed.
//  The widget extension reads only that file (the database is in the app's
//  own container).
//
//  Trigger sites:
//  - `StoreChangeTracker` flush, when a type the widgets read was written:
//    every gated unit and the remote-change handler funnel through it.
//  - `StoreChangeTracker.applicationDidBecomeActive`: the first write after
//    install or upgrade, and a per-app language change (which relaunches the
//    app) re-resolves every title.
//
//  Nothing is read, written or reloaded until the store is active
//  (`AppDelegate.containerMode`).
//

import Foundation
import os.log
import UIKit
import WidgetKit

@MainActor
final class WidgetSnapshotWriter {

    static let shared = WidgetSnapshotWriter()

    private init() {}

    /// The store types the widgets read: stays and trips (title variants
    /// count as their trip) for the current trip and the stats, hex visits
    /// for the hex count, planned trips, Homes and temporary homes for the
    /// next journey and the temporary home card.
    nonisolated static let relevantChanges: StoreChange = [
        .stay, .trip, .hexVisit, .plannedTrip, .home, .temporaryHome,
    ]

    /// Each widget's `kind`.
    nonisolated enum Kind {
        static let currentTrip = "CurrentTripWidget"
        static let travelStats = "TravelStatsWidget"
        static let statsAccessory = "StatsAccessoryWidget"
        static let upcomingTrip = "UpcomingTripWidget"
        static let all: Set<String> = [currentTrip, travelStats, statsAccessory, upcomingTrip]
        static let stats: Set<String> = [travelStats, statsAccessory]
    }

    /// The most instants at which the app chains the planned legs again
    /// (`upcomingSection`). Past them the last journey stands until the next
    /// write; a calendar holds far fewer upcoming legs.
    nonisolated static let maxUpcomingInstants = 128

    /// In the background, a change to the hex count alone reloads the stats
    /// widgets at most this often (a drive inserts hexes every batch and
    /// background reloads spend WidgetKit's daily budget). The owed reload
    /// goes out with the next write.
    nonisolated static let backgroundHexReloadInterval: TimeInterval = 15 * 60

    private let logger = Logger(subsystem: "com.travellog.app", category: "WidgetSnapshot")
    private var isRunning = false
    private var rerunRequested = false
    private var lastBackgroundHexReload: Date?
    private var statsReloadOwed = false

    /// Rebuild the snapshot and publish what changed. A request during a
    /// pass runs one more pass after it, so the last write always follows
    /// the last commit.
    func requestRefresh() {
        guard !isRunning else {
            rerunRequested = true
            return
        }
        isRunning = true
        Task {
            repeat {
                rerunRequested = false
                await refresh()
            } while rerunRequested
            isRunning = false
        }
    }

    private func refresh() async {
        // Before the launch coordinator activates the store (the one-time
        // update) it is detached, and the in-memory fallback holds none of
        // the user's history: read nothing and reload nothing, so the widgets
        // keep the last snapshot (or none, which they show as unavailable).
        guard AppDelegate.containerMode.isPersistent else { return }
        guard let url = SharedWidgetSnapshot.fileURL(appGroupIdentifier: AppDelegate.appGroupIdentifier) else {
            logger.error("No App Group container: the widget snapshot is not written.")
            return
        }
        let container = AppDelegate.modelContainer
        let languageTag = AppLanguagePreference.currentTag()
        let now = Date.now
        let previous: SharedWidgetSnapshot?
        do {
            previous = try SharedWidgetSnapshot.read(from: url)
        } catch {
            // Another format or a damaged file: replaced below.
            previous = nil
        }

        var currentTrip: SharedWidgetSnapshot.CurrentTrip?
        do {
            currentTrip = try Self.currentTripSection(in: ModelContext(container), languageTag: languageTag)
        } catch {
            logger.error("Widget current-trip read failed: \(String(describing: error), privacy: .private)")
        }
        let (travelStats, upcoming) = await Task.detached(priority: .utility) { [logger] in
            var stats: SharedWidgetSnapshot.TravelStats?
            do {
                stats = try Self.travelStatsSection(in: container)
            } catch {
                logger.error("Widget stats read failed: \(String(describing: error), privacy: .private)")
            }
            var upcoming: SharedWidgetSnapshot.Upcoming?
            do {
                upcoming = try Self.upcomingSection(in: container, now: now, languageTag: languageTag)
            } catch {
                logger.error("Widget planned-trip read failed: \(String(describing: error), privacy: .private)")
            }
            return (stats, upcoming)
        }.value

        // A failed read keeps the section last written: real data a commit
        // ago beats a redacted widget until the next write.
        let snapshot = SharedWidgetSnapshot(
            builtAt: now,
            languageTag: languageTag,
            currentTrip: currentTrip ?? previous?.currentTrip,
            travelStats: travelStats ?? previous?.travelStats,
            upcoming: upcoming ?? previous?.upcoming
        )
        let changed = Self.changedKinds(from: previous, to: snapshot, now: now)
        if !changed.isEmpty {
            do {
                try snapshot.write(to: url)
            } catch {
                logger.error("Widget snapshot write failed: \(String(describing: error), privacy: .private)")
                return
            }
        }
        reload(changed, hexCountOnly: Self.onlyHexCountChanged(from: previous, to: snapshot, changed: changed))
    }

    /// Reloads `changed`, and a stats reload owed from an earlier pass. In
    /// the background, a stats reload that only carries a new hex count (this
    /// pass's, or an owed one) waits for `backgroundHexReloadInterval`.
    private func reload(_ changed: Set<String>, hexCountOnly: Bool) {
        var kinds = changed
        if statsReloadOwed || !changed.isDisjoint(with: Kind.stats) {
            let inBackground = UIApplication.shared.applicationState == .background
            let hexOnly = hexCountOnly || changed.isDisjoint(with: Kind.stats)
            if inBackground, hexOnly, let last = lastBackgroundHexReload,
               Date.now.timeIntervalSince(last) < Self.backgroundHexReloadInterval {
                kinds.subtract(Kind.stats)
                statsReloadOwed = true
            } else {
                kinds.formUnion(Kind.stats)
                statsReloadOwed = false
                if inBackground { lastBackgroundHexReload = .now }
            }
        }
        guard !kinds.isEmpty else { return }
        if kinds == Kind.all {
            WidgetCenter.shared.reloadAllTimelines()
        } else {
            for kind in kinds.sorted() { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
        }
    }

    // MARK: - Diff

    /// The widgets whose part of the snapshot changed. A new language or
    /// format, or no earlier file, reloads every widget. A journey change the
    /// earlier file already scheduled for an instant now past is no change.
    nonisolated static func changedKinds(
        from old: SharedWidgetSnapshot?, to new: SharedWidgetSnapshot, now: Date
    ) -> Set<String> {
        guard let old, old.format == new.format, old.languageTag == new.languageTag else { return Kind.all }
        var kinds = Set<String>()
        if old.currentTrip != new.currentTrip { kinds.insert(Kind.currentTrip) }
        if old.travelStats != new.travelStats { kinds.formUnion(Kind.stats) }
        if old.upcoming.map({ advanced($0, to: now) }) != new.upcoming.map({ advanced($0, to: now) }) {
            kinds.insert(Kind.upcomingTrip)
        }
        return kinds
    }

    /// `upcoming` as written at `now`: the journey named then, and the
    /// changes still ahead.
    nonisolated static func advanced(_ upcoming: SharedWidgetSnapshot.Upcoming, to now: Date) -> SharedWidgetSnapshot.Upcoming {
        SharedWidgetSnapshot.Upcoming(
            journey: upcoming.journey(at: now),
            changes: upcoming.changes.filter { $0.date > now })
    }

    /// Whether the stats widgets alone changed, and only in the hex count.
    nonisolated static func onlyHexCountChanged(
        from old: SharedWidgetSnapshot?, to new: SharedWidgetSnapshot, changed: Set<String>
    ) -> Bool {
        guard changed == Kind.stats, var oldStats = old?.travelStats, let newStats = new.travelStats else {
            return false
        }
        oldStats.hexCount = newStats.hexCount
        return oldStats == newStats
    }

    // MARK: - Reads

    /// The Current Trip widget's candidates, leaving to the widget what the
    /// clock decides (`SharedWidgetSnapshot.CurrentTrip.card(at:)`): the newest
    /// ongoing trip and, only without one, the temporary home that recorded
    /// the newest home stay and the newest completed trip. Throws when any
    /// read fails: a section that skipped a failed read could show a
    /// finished trip while the user is traveling.
    static func currentTripSection(
        in context: ModelContext, languageTag: String
    ) throws -> SharedWidgetSnapshot.CurrentTrip {
        var ongoingDescriptor = FetchDescriptor<Trip>(
            predicate: #Predicate<Trip> { $0.isComplete == false },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        ongoingDescriptor.fetchLimit = 1
        try WidgetStoreRead.check(.ongoingTrip)
        if let trip = try context.fetch(ongoingDescriptor).first {
            return SharedWidgetSnapshot.CurrentTrip(ongoingTrip: record(
                of: trip,
                title: trip.hasUsableDisplayName ? trip.displayName(languageTag: languageTag) : nil,
                isOngoing: true))
        }

        var section = SharedWidgetSnapshot.CurrentTrip()
        // The temporary home recorded on the newest home stay in the store
        // (`Stay.temporaryHomeID`), never the nearest centre: a newer routine
        // or tripless stay near it changes nothing. nil is the real Home's;
        // a removed or unsynced id has no live row here.
        try WidgetStoreRead.check(.temporaryHomes)
        let temporaryHomes = try HomeAnchors.collapsingTwins(context.fetch(FetchDescriptor<TemporaryHome>()))
        if !temporaryHomes.isEmpty {
            let homeRaw = StayCategory.home.rawValue
            var latestDescriptor = FetchDescriptor<Stay>(
                predicate: #Predicate<Stay> { $0.categoryRaw == homeRaw },
                sortBy: [SortDescriptor(\.startTime, order: .reverse), SortDescriptor(\.id, order: .reverse)]
            )
            latestDescriptor.propertiesToFetch = [\.startTime, \.temporaryHomeID]
            latestDescriptor.fetchLimit = 1
            try WidgetStoreRead.check(.latestHomeStay)
            if let stay = try context.fetch(latestDescriptor).first,
               let ownerID = stay.temporaryHomeID,
               let base = temporaryHomes.first(where: { $0.id == ownerID }) {
                section.temporaryHome = SharedWidgetSnapshot.TemporaryHomeRecord(
                    title: base.displayLabel(locale: AppLanguagePreference.locale(for: languageTag)),
                    countryFlags: base.isoCountryCode.flatMap { flagEmoji(for: $0) } ?? "",
                    startedAt: base.startedAt,
                    endedAt: base.endedAt,
                    timeZoneIdentifier: base.timeZoneIdentifier)
            }
        }

        var completedDescriptor = FetchDescriptor<Trip>(
            predicate: Trip.completedPredicate(),
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        completedDescriptor.fetchLimit = 1
        try WidgetStoreRead.check(.completedTrip)
        if let trip = try context.fetch(completedDescriptor).first {
            section.completedTrip = record(
                of: trip, title: trip.displayName(languageTag: languageTag), isOngoing: false)
        }
        return section
    }

    private static func record(of trip: Trip, title: String?, isOngoing: Bool) -> SharedWidgetSnapshot.TripRecord {
        let boundary = TravelDays.boundaryStays(of: trip.stays ?? [])
        return SharedWidgetSnapshot.TripRecord(
            title: title,
            countryFlags: trip.countryFlags,
            startDate: trip.startDate,
            endDate: isOngoing ? nil : trip.endDate,
            durationDays: isOngoing ? nil : (trip.durationDays ?? 1),
            firstStayTimeZoneIdentifier: boundary.first?.timeZoneIdentifier,
            lastStayTimeZoneIdentifier: boundary.last?.timeZoneIdentifier)
    }

    /// `Stay.widgetTravelStats`, which both stats widgets show.
    nonisolated static func travelStatsSection(in container: ModelContainer) throws -> SharedWidgetSnapshot.TravelStats {
        let stats = try Stay.widgetTravelStats(in: container)
        return SharedWidgetSnapshot.TravelStats(
            countryCodes: stats.countryCodes.sorted(),
            cityCount: stats.cityCount,
            tripCount: stats.tripCount,
            hexCount: stats.hexCount)
    }

    /// The journey `PlannedTripChainer.nextJourney` names over the store's
    /// `storeInputs`, from `now` on. Between two commits its inputs change
    /// only at known instants: just after a leg's `currentUntil()` (the leg
    /// stops counting), just after a temporary home's end (its names stop
    /// marking home) and at a journey's start (an ongoing trip may now cover
    /// it). So the legs are chained again at each, with the same read, and
    /// only the instants where the named journey changes are kept. Throws
    /// when any read fails.
    nonisolated static func upcomingSection(
        in container: ModelContainer, now: Date, languageTag: String
    ) throws -> SharedWidgetSnapshot.Upcoming {
        let context = ModelContext(container)
        let locale = AppLanguagePreference.locale(for: languageTag)
        func named(at instant: Date) throws -> (journey: SharedWidgetSnapshot.Upcoming.Journey?, next: Date?) {
            let inputs = try PlannedTripChainer.storeInputs(in: context, now: instant)
            let journey = PlannedTripChainer.nextJourney(
                from: inputs.legs, homeNames: inputs.homeNames, now: instant,
                ongoingTripStartDates: inputs.ongoingTripStartDates
            ).map {
                SharedWidgetSnapshot.Upcoming.Journey(
                    name: $0.displayName(locale: locale),
                    startDate: $0.startDate,
                    displayEndDate: $0.displayDateRange().upperBound)
            }
            var instants: [Date] = []
            if let expiry = inputs.nextLegExpiry { instants.append(justAfter(expiry)) }
            instants += inputs.homeNames.temporary.compactMap(\.endedAt).map(justAfter)
            instants += PlannedTripChainer.journeys(from: inputs.legs, homeNames: inputs.homeNames)
                .map(\.startDate).filter { $0 > instant }
            return (journey, instants.filter { $0 > instant }.min())
        }

        let first = try named(at: now)
        var upcoming = SharedWidgetSnapshot.Upcoming(journey: first.journey, changes: [])
        var shown = first.journey
        var next = first.next
        var instantsRead = 1
        while let instant = next, instantsRead < maxUpcomingInstants {
            let reading = try named(at: instant)
            instantsRead += 1
            if reading.journey != shown {
                upcoming.changes.append(.init(date: instant, journey: reading.journey))
                shown = reading.journey
            }
            next = reading.next
        }
        return upcoming
    }

    /// The first instant after `date`: where a `>= now` comparison against
    /// `date` turns false.
    nonisolated private static func justAfter(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp)
    }
}
