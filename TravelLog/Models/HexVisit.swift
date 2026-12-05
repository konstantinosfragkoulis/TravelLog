//
//  HexVisit.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import Foundation

/// Tracks how many times a specific H3 resolution-6 hexagon has been visited.
///
/// This is the secondary "exploration map" feature. Each hex is ~36 km².
/// A visit is counted when a Significant Location Change ping falls in a hex
/// that differs from the previous ping's hex (reentry detection).
final class HexVisit: PersistentModel {

    /// Per-record identity: the natural key of the cell,
    /// `NaturalKey.id(entity: "HexVisit", key: h3Index)`, so every device and
    /// every restore mints the same id for the same cell (the store also
    /// keeps one row per `h3Index`). Never rewritten after insert.
    ///
    /// Rows from SwiftData-era backups may carry older ids (a random one, or
    /// one shared across cells by the V11→V12 migration); restore re-keys
    /// those by cell.
    @Field var id: UUID = UUID()

    /// The H3 cell index as a hex string (e.g., "862a1072fffffff"). Primary key.
    @Field var h3Index: String = ""

    /// When this hex was first entered.
    @Field var firstVisited: Date = Date.now

    /// When this hex was most recently entered.
    @Field var lastVisited: Date = Date.now

    /// Number of distinct entries into this hex.
    /// An entry is: first time ever, or arriving from a different hex.
    @Field var visitCount: Int = 1

    /// Geocoded place information for display in the hex popup.
    @Field var locality: String? = nil
    @Field var country: String? = nil
    @Field var isoCountryCode: String? = nil

    /// The center latitude of this hex (for rendering).
    @Field var centerLatitude: Double = 0

    /// The center longitude of this hex (for rendering).
    @Field var centerLongitude: Double = 0

    init(
        h3Index: String,
        firstVisited: Date,
        centerLatitude: Double,
        centerLongitude: Double
    ) {
        self.id = NaturalKey.id(entity: "HexVisit", key: h3Index)
        self.h3Index = h3Index
        self.firstVisited = firstVisited
        self.lastVisited = firstVisited
        self.visitCount = 1
        self.centerLatitude = centerLatitude
        self.centerLongitude = centerLongitude
    }

    /// Record a new entry into this hex.
    func recordReentry(at date: Date) {
        lastVisited = date
        visitCount += 1
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<HexVisit>(
        entity: "HexVisit", table: "hex_visit",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("h3_index", \.h3Index, get: { $0._h3Index.stored }, set: { $0._h3Index.stored = $1 }),
            .field("first_visited", \.firstVisited, get: { $0._firstVisited.stored }, set: { $0._firstVisited.stored = $1 }),
            .field("last_visited", \.lastVisited, get: { $0._lastVisited.stored }, set: { $0._lastVisited.stored = $1 }),
            .field("visit_count", \.visitCount, get: { $0._visitCount.stored }, set: { $0._visitCount.stored = $1 }),
            .field("locality", \.locality, get: { $0._locality.stored }, set: { $0._locality.stored = $1 }),
            .field("country", \.country, get: { $0._country.stored }, set: { $0._country.stored = $1 }),
            .field("iso_country_code", \.isoCountryCode, get: { $0._isoCountryCode.stored }, set: { $0._isoCountryCode.stored = $1 }),
            .field("center_latitude", \.centerLatitude, get: { $0._centerLatitude.stored }, set: { $0._centerLatitude.stored = $1 }),
            .field("center_longitude", \.centerLongitude, get: { $0._centerLongitude.stored }, set: { $0._centerLongitude.stored = $1 }),
        ])
}
