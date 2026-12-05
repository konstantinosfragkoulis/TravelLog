//
//  TemporaryHome.swift
//  TravelLog
//

import Foundation

/// A dated place the user declares as a temporary home (a semester abroad);
/// the real `Home` keeps working. Inside `[startedAt, endedAt]` it is a trip
/// boundary, never for stays that predate every `Home`, and code that reads
/// `Home` rows for meaning (Welcome Home, the home country, titles) never
/// reads it. Added in V19, CloudKit-safe: no unique, array or relationship,
/// every field defaulted; readers collapse same-id twins, never delete them.
final class TemporaryHome: PersistentModel {

    @Field var id: UUID = UUID()

    /// User-facing label, e.g. "Erasmus". Empty means "use the place name".
    @Field var label: String = ""

    @Field var latitude: Double = 0
    @Field var longitude: Double = 0

    /// Fallback circle in kilometers when no shape resolves. Same meaning as `Home.radiusKm`.
    @Field var radiusKm: Double = 25

    /// Reverse-geocoded metadata for display purposes.
    @Field var locality: String? = nil
    @Field var administrativeArea: String? = nil
    @Field var country: String? = nil
    @Field var isoCountryCode: String? = nil

    /// When the stay began. The user's own statement; code never backdates it.
    @Field var startedAt: Date = Date.now

    /// When the stay ends. Nil means open-ended; the date may lie in the future.
    @Field var endedAt: Date? = nil

    /// The time zone the dates were chosen in.
    @Field var timeZoneIdentifier: String? = nil

    @Field var createdAt: Date = Date.now
    @Field var modifiedAt: Date = Date.now

    /// When the user removed this declaration. Remove stamps every row with
    /// the id instead of deleting it, and readers drop an id as soon as any of
    /// its rows carries a value (`HomeAnchors.collapsingTwins`), so a removal
    /// outlives a same-id twin that syncs in later. Never cleared; declaring
    /// again mints a new id. Added in V20.
    @Field var removedAt: Date? = nil

    /// Bumped on every coverage change (place, dates, end, removal) to the
    /// highest revision among the id's rows plus one, on every row written
    /// (`nextCoverageRevision(of:)`). A stay stamped by this declaration
    /// records the revision it was stamped by (`Stay.temporaryHomeRevision`).
    /// Zero on rows written before V21. Added in V21.
    @Field var coverageRevision: Int = 0

    /// Trips the user kept whole against this declaration, as comma-separated
    /// UUID strings (CloudKit takes no arrays). Writers only add
    /// (`addKeptTrip`); readers union it over every row of the id
    /// (`keptTripIDs(of:)`), since two devices can each hold one copy. Empty
    /// on rows written before V21. Added in V21.
    @Field var keptTripIDs: String = ""

    /// The user's label, else the place name, else a localized default.
    func displayLabel(locale: Locale = AppLanguagePreference.currentLocale()) -> String {
        if !label.isEmpty { return label }
        if let locality, !locality.isEmpty { return locality }
        return localizedRendererString(
            localized: "temporary-home.default-label",
            defaultValue: "Temporary Home",
            bundle: nil,
            locale: locale)
    }

    /// Whether `now` lies inside the declared dates, both ends inclusive:
    /// the window rule `TripClassifier.matchesHome` pass 1 uses.
    func isActive(at now: Date) -> Bool {
        if let endedAt, now > endedAt { return false }
        return startedAt <= now
    }

    /// The kept trip ids of this row. Segments that are not a UUID are ignored.
    var keptTripIDSet: Set<UUID> {
        Set(keptTripIDs.split(separator: ",").compactMap {
            UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines))
        })
    }

    /// Adds `id` to this row's kept trips. The stored string stays sorted and
    /// free of duplicates and junk, so equal sets are equal strings; nothing is
    /// written when it is already canonical and holds `id`.
    func addKeptTrip(_ id: UUID) {
        let canonical = keptTripIDSet.union([id]).map(\.uuidString).sorted()
            .joined(separator: ",")
        if keptTripIDs != canonical { keptTripIDs = canonical }
    }

    /// The union of the kept trips of `rows`, normally every physical row of
    /// one id: a keep written on one copy counts for the declaration.
    static func keptTripIDs(of rows: [TemporaryHome]) -> Set<UUID> {
        rows.reduce(into: Set<UUID>()) { $0.formUnion($1.keptTripIDSet) }
    }

    /// The revision a coverage change writes on every row of an id: one above
    /// the highest revision among `rows` (one when there is none).
    static func nextCoverageRevision(of rows: [TemporaryHome]) -> Int {
        (rows.map(\.coverageRevision).max() ?? 0) + 1
    }

    init(
        label: String,
        latitude: Double,
        longitude: Double,
        startedAt: Date,
        endedAt: Date? = nil
    ) {
        self.id = UUID()
        self.label = label
        self.latitude = latitude
        self.longitude = longitude
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<TemporaryHome>(
        entity: "TemporaryHome", table: "temporary_home",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("label", \.label, get: { $0._label.stored }, set: { $0._label.stored = $1 }),
            .field("latitude", \.latitude, get: { $0._latitude.stored }, set: { $0._latitude.stored = $1 }),
            .field("longitude", \.longitude, get: { $0._longitude.stored }, set: { $0._longitude.stored = $1 }),
            .field("radius_km", \.radiusKm, get: { $0._radiusKm.stored }, set: { $0._radiusKm.stored = $1 }),
            .field("locality", \.locality, get: { $0._locality.stored }, set: { $0._locality.stored = $1 }),
            .field("administrative_area", \.administrativeArea, get: { $0._administrativeArea.stored }, set: { $0._administrativeArea.stored = $1 }),
            .field("country", \.country, get: { $0._country.stored }, set: { $0._country.stored = $1 }),
            .field("iso_country_code", \.isoCountryCode, get: { $0._isoCountryCode.stored }, set: { $0._isoCountryCode.stored = $1 }),
            .field("started_at", \.startedAt, get: { $0._startedAt.stored }, set: { $0._startedAt.stored = $1 }),
            .field("ended_at", \.endedAt, get: { $0._endedAt.stored }, set: { $0._endedAt.stored = $1 }),
            .field("time_zone_identifier", \.timeZoneIdentifier, get: { $0._timeZoneIdentifier.stored }, set: { $0._timeZoneIdentifier.stored = $1 }),
            .field("created_at", \.createdAt, get: { $0._createdAt.stored }, set: { $0._createdAt.stored = $1 }),
            .field("modified_at", \.modifiedAt, get: { $0._modifiedAt.stored }, set: { $0._modifiedAt.stored = $1 }),
            .field("removed_at", \.removedAt, get: { $0._removedAt.stored }, set: { $0._removedAt.stored = $1 }),
            .field("coverage_revision", \.coverageRevision, get: { $0._coverageRevision.stored }, set: { $0._coverageRevision.stored = $1 }),
            .field("kept_trip_ids", \.keptTripIDs, get: { $0._keptTripIDs.stored }, set: { $0._keptTripIDs.stored = $1 }),
        ])
}
