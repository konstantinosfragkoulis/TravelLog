//
//  HomeAnchor.swift
//  TravelLog
//
//  Compiled into the app and the widget extension.
//

import Foundation

/// A place that can own a `.home` stay, as a value: a `Home` row or a
/// `TemporaryHome` row. Classification and attribution read this list. Code
/// that reads `Home` rows for meaning keeps reading `Home`.
nonisolated struct HomeAnchor: Sendable, Equatable, Identifiable {
    nonisolated enum Kind: String, Sendable { case home, temporary }

    let id: UUID
    let kind: Kind
    /// The stored label; empty when the user gave none.
    let label: String
    let latitude: Double
    let longitude: Double
    let radiusKm: Double
    let locality: String?
    let isoCountryCode: String?
    let startedAt: Date
    let endedAt: Date?

    var isTemporary: Bool { kind == .temporary }

    /// Inclusive window, the rule `TripClassifier.matchesHome` pass 1 uses.
    func covers(_ date: Date) -> Bool {
        if let endedAt, date > endedAt { return false }
        return startedAt <= date
    }
}

nonisolated extension HomeAnchor {
    init(_ home: Home) {
        self.init(
            id: home.id, kind: .home, label: home.label,
            latitude: home.latitude, longitude: home.longitude, radiusKm: home.radiusKm,
            locality: home.locality, isoCountryCode: home.isoCountryCode,
            startedAt: home.startedAt, endedAt: home.endedAt)
    }

    init(_ temporaryHome: TemporaryHome) {
        self.init(
            id: temporaryHome.id, kind: .temporary, label: temporaryHome.label,
            latitude: temporaryHome.latitude, longitude: temporaryHome.longitude,
            radiusKm: temporaryHome.radiusKm,
            locality: temporaryHome.locality, isoCountryCode: temporaryHome.isoCountryCode,
            startedAt: temporaryHome.startedAt, endedAt: temporaryHome.endedAt)
    }
}

nonisolated enum HomeAnchors {

    /// Every Home row plus every temporary home. Throws when either read fails.
    /// Home rows keep their fetch order and are not filtered by `endedAt`;
    /// callers apply windows.
    static func fetch(in context: ModelContext) throws -> [HomeAnchor] {
        let homes = try context.fetch(FetchDescriptor<Home>())
        return try homes.map { HomeAnchor($0) } + temporaryHomes(in: context)
    }

    /// Temporary homes only, removed ones left out.
    static func temporaryHomes(in context: ModelContext) throws -> [HomeAnchor] {
        collapsingTwins(try context.fetch(FetchDescriptor<TemporaryHome>()))
            .map { HomeAnchor($0) }
    }

    /// The live rows (no `removedAt`), ordered by `startedAt` then `id`.
    /// Ids are unique, so this is one row per id; the name predates that.
    static func collapsingTwins(_ rows: [TemporaryHome]) -> [TemporaryHome] {
        ordered(rows.filter { $0.removedAt == nil })
    }

    /// The ids with a removed row.
    static func removedIDs(_ rows: [TemporaryHome]) -> Set<UUID> {
        Set(rows.lazy.filter { $0.removedAt != nil }.map(\.id))
    }

    /// The removed rows, in the same order as `collapsingTwins`. For export.
    static func removedTwins(_ rows: [TemporaryHome]) -> [TemporaryHome] {
        ordered(rows.filter { $0.removedAt != nil })
    }

    private static func ordered(_ rows: [TemporaryHome]) -> [TemporaryHome] {
        rows.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    /// Who a `.home` stay belongs to where it is shown (cards, ledger, widget,
    /// departure attribution): what its home writer recorded in
    /// `Stay.temporaryHomeID`, never the nearest centre. Classification
    /// keeps its own rule.
    nonisolated enum RecordedOwner: Sendable, Equatable {
        /// Nothing recorded: a real Home made it home.
        case realHome
        /// The temporary home recorded, live or removed.
        case temporary(UUID)
        /// A recorded id no row in this store carries yet (it has not
        /// synced): nobody's until the row arrives.
        case unresolved
    }

    /// The owner `temporaryHomeID` records. `knownTemporaryHomeIDs` holds
    /// every id with a row in the store, removed ones included.
    static func recordedOwner(
        temporaryHomeID: UUID?, knownTemporaryHomeIDs: Set<UUID>
    ) -> RecordedOwner {
        guard let temporaryHomeID else { return .realHome }
        return knownTemporaryHomeIDs.contains(temporaryHomeID) ? .temporary(temporaryHomeID) : .unresolved
    }
}

