//
//  HomeAreaOverride.swift
//  TravelLog
//

import Foundation

/// A user decision about home-area membership; the only persistence the
/// expansion needs for corrections and convergence. Derived orbit
/// discs are deliberately NOT persisted (they recompute from the stay
/// history; a stored twin goes stale against the geocoder build, the home
/// row, and the evidence — the `D`/`D*` lesson). What CANNOT be recomputed
/// is what the user decided, so exactly that is stored:
///
/// - `.include` — "this wasn't a trip": a disc the user taught into the home
///   area (trip demotion). Timeless within its home's era.
/// - `.exclude` — a learned place the user revoked from the Settings list:
///   suppresses orbit coverage at that spot AND bars the cluster from
///   re-qualifying at derivation time. A hole in DISC space only — the seed
///   (downtown) can never be excluded.
///
/// ## CloudKit considerations
///
/// No `@Attribute(.unique)`, no arrays, no relationships; every field
/// defaulted or optional → V14→V15 stays lightweight. `homeID` is a plain
/// `UUID?` (the `HiddenPhoto.tripID` pattern) scoping the override to a home
/// row's era; an override dies with its home (orbit state never
/// outlives the home it was learned for). Cross-device duplicate rows (the
/// same correction tapped on two devices) converge via
/// `HomeAreaOverrideDeduplicator`, keyed on `(kindRaw, homeID, centre
/// rounded to ~11 m)`.
///
/// Added in V15.
final class HomeAreaOverride: PersistentModel {

    @Field var id: UUID = UUID()

    /// `"include"` or `"exclude"` — String-stored like `DataSource` /
    /// `StayCategory` (forward-compatible, CloudKit-safe).
    @Field var kindRaw: String = HomeAreaOverride.Kind.include.rawValue

    @Field var centerLatitude: Double = 0
    @Field var centerLongitude: Double = 0
    @Field var radiusKm: Double = 1

    /// The home era this override belongs to. Optional per CloudKit; a nil
    /// value applies to every home ring and era (`withShapes`). Writers stamp
    /// it whenever a successful read finds a home, and never write nil for a
    /// failed read.
    @Field var homeID: UUID? = nil

    /// Trip-demotion provenance, display only: the name of the trip the user demoted
    /// ("added when you removed 'Aarau Sunday'"). Never consulted by logic.
    @Field var sourceTripName: String? = nil

    @Field var createdAt: Date = Date.now

    init(kind: Kind, centerLatitude: Double, centerLongitude: Double,
         radiusKm: Double, homeID: UUID?, sourceTripName: String? = nil) {
        self.id = UUID()
        self.kindRaw = kind.rawValue
        self.centerLatitude = centerLatitude
        self.centerLongitude = centerLongitude
        self.radiusKm = radiusKm
        self.homeID = homeID
        self.sourceTripName = sourceTripName
        self.createdAt = .now
    }

    nonisolated enum Kind: String, Codable, Sendable {
        case include
        case exclude
    }

    /// Type-safe accessor; an unknown raw (from a future version) reads as
    /// nil so this build ignores rather than misapplies it.
    var kind: Kind? { Kind(rawValue: kindRaw) }

    // MARK: - Store

    private(set) var persistentBackingData = ModelBacking()

    init(backing: ModelBacking) { persistentBackingData = backing }

    static let table = ModelTable<HomeAreaOverride>(
        entity: "HomeAreaOverride", table: "home_area_override",
        columns: [
            .field("id", \.id, get: { $0._id.stored }, set: { $0._id.stored = $1 }),
            .field("kind_raw", \.kindRaw, get: { $0._kindRaw.stored }, set: { $0._kindRaw.stored = $1 }),
            .field("center_latitude", \.centerLatitude, get: { $0._centerLatitude.stored }, set: { $0._centerLatitude.stored = $1 }),
            .field("center_longitude", \.centerLongitude, get: { $0._centerLongitude.stored }, set: { $0._centerLongitude.stored = $1 }),
            .field("radius_km", \.radiusKm, get: { $0._radiusKm.stored }, set: { $0._radiusKm.stored = $1 }),
            .field("home_id", \.homeID, get: { $0._homeID.stored }, set: { $0._homeID.stored = $1 }),
            .field("source_trip_name", \.sourceTripName, get: { $0._sourceTripName.stored }, set: { $0._sourceTripName.stored = $1 }),
            .field("created_at", \.createdAt, get: { $0._createdAt.stored }, set: { $0._createdAt.stored = $1 }),
        ])
}
