//  LegacyStoreKit: main 7b10e9e TravelLog/App/TravelLogSchema.swift, verbatim
//  below this note except that only lines 1-131 (header, imports, the shared
//  frozen models V14 and V15 alias) and 1031-1622 (V14 through V21) are kept.
//  The reader supports stores from release 1.3 (V14) onward; V3-V13 stores
//  are refused as unknown. The migration plan moved to LegacyMigrationPlan.swift
//  and the `CurrentTravelLogSchema` alias was dropped. The live models V21 and
//  the unaliased schemas reference are the frozen copies in V21Models.swift.
//  DO NOT EDIT: tests compare these hashes with the released app's.
//
//
//  TravelLogSchema.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 28/4/26.
//

import Foundation
import SwiftData

// MARK: - Frozen shared model (HexVisit pre-V12 shape)

/// Frozen pre-`id` shape of `HexVisit` — its form from V2 through V11. The live
/// `HexVisit` gained a `UUID id` in V12; V3…V11 alias
/// this type (`typealias HexVisit = SchemaFrozenModels.HexVisit`) so their
/// `VersionedSchema` structural hashes stay anchored to the shape actually on
/// disk for those versions. The SwiftData entity name is
/// the class name ("HexVisit"), so aliasing it is hash-equivalent to the prior
/// live reference. DO NOT EDIT — this freezes schema history.
enum SchemaFrozenModels {
    @Model final class HexVisit {
        var h3Index: String = ""
        var firstVisited: Date = Date.now
        var lastVisited: Date = Date.now
        var visitCount: Int = 1
        var locality: String?
        var country: String?
        var isoCountryCode: String?
        var centerLatitude: Double = 0
        var centerLongitude: Double = 0
        init() {}
    }

    /// Frozen pre-`altitude` shape of `LocationPing` — its form from V8 through
    /// V12. `LocationPing` gained `sourceRaw` in V8 and was referenced LIVE by
    /// V8…V12; the live model gains `altitude` / `verticalAccuracy` in V13, so
    /// V8…V12 alias this type (`typealias LocationPing =
    /// SchemaFrozenModels.LocationPing`) to keep their `VersionedSchema`
    /// structural hashes anchored to the shape on disk for those versions.
    /// The SwiftData entity name is the class name
    /// ("LocationPing"), so aliasing is hash-equivalent to the prior live
    /// reference. DO NOT EDIT — this freezes schema history.
    @Model final class LocationPing {
        var id: UUID = UUID()
        var timestamp: Date = Date.now
        var latitude: Double = 0
        var longitude: Double = 0
        var horizontalAccuracy: Double = 0
        var h3IndexRes6: String = ""
        var locality: String?
        var subLocality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var isGeocoded: Bool = false
        var isProcessed: Bool = false
        var sourceRaw: String = "liveSLC"
        init() {}
    }

    /// Frozen V11-through-V15 `Stay` shape. Those five schemas originally
    /// referenced the top-level live `Stay`; V16 changes the inverse `Trip`
    /// model by adding `localizedTitles`, so every historical schema that
    /// referenced the live Stay/Trip graph must now close that graph over
    /// frozen types. Keeping both sides together is required: freezing Trip
    /// alone would leave `Stay.trip` pointing at the new live Trip while the
    /// frozen `Trip.stays` points back here, recreating the relationship-type
    /// drift that caused the first V10 migration failure. DO NOT EDIT.
    @Model final class Stay {
        var id: UUID = UUID()
        var startTime: Date = Date.now
        var endTime: Date = Date.now
        var durationMinutes: Int = 0
        var centroidLatitude: Double = 0
        var centroidLongitude: Double = 0
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var subLocality: String?
        var metroName: String?
        var islandName: String?
        var weatherData: Data?
        var avgTemperatureC: Double?
        var weatherConditionRaw: String?
        var precipitationMm: Double?
        var dayKey: Date?
        var transitFromPreviousRaw: String?
        var distanceFromPreviousKm: Double?
        var stepsWalked: Int?
        var isAirport: Bool = false
        var h3IndexRes6: String = ""
        var pingCount: Int = 0
        var distanceFromHomeKm: Double = 0
        var categoryRaw: String = ""
        var userOverridden: Bool = false
        var continuesPreviousTrip: Bool = false
        @Relationship var trip: Trip?
        var orderInTrip: Int?
        var pingIDsString: String = ""
        var sourceRaw: String = "liveSLC"

        init() {}
    }

    /// Frozen V11-through-V15 `Trip` shape, paired with the frozen `Stay`
    /// immediately above. This is the exact persisted shape before V16 adds
    /// the optional `localizedTitles` relationship. DO NOT EDIT.
    @Model final class Trip {
        var id: UUID = UUID()
        var startDate: Date = Date.now
        var endDate: Date?
        var isComplete: Bool = false
        var customName: String?
        var destinationSummary: String = ""
        var countryCodes: String = ""
        var aiGeneratedTitle: String?
        var aiGeneratedSummary: String?
        var summaryGeneratedAt: Date?
        var summaryGenerationVersion: Int?
        var summarySourceRaw: String?
        var classifiedByAI: Bool = false
        var userEdited: Bool = false
        var sourceRaw: String = "liveSLC"
        @Relationship(deleteRule: .nullify, inverse: \Stay.trip)
        var stays: [Stay]?

        init() {}
    }
}

// MARK: - V14 Schema (adds the PlannedTrip entity)

/// Adds `PlannedTrip` — a calendar-detected future trip (see the model's doc).
/// Pure-additive: a wholly new entity, no existing model's shape changes, so
/// V13 needs no inline freeze/alias (same class of bump as V5 `HiddenPhoto` /
/// V6 `PinnedPhoto`; the freeze rule only fires when a model that an earlier
/// version references changes shape). `PlannedTrip` is CloudKit-clean: no
/// unique constraints, no arrays, no relationships, every field optional or
/// defaulted → V13→V14 is a lightweight migration that simply creates the new
/// table. All other models are unchanged from V13. MUST be runtime-validated
/// on device (install old → upgrade → fetch) before shipping.
enum TravelLogSchemaV14: VersionedSchema {
    static let versionIdentifier = Schema.Version(14, 0, 0)

    // V16 changes live Trip; freeze the full historical inverse graph.
    typealias Stay = SchemaFrozenModels.Stay
    typealias Trip = SchemaFrozenModels.Trip

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,         // new in V14
        ]
    }
}

// MARK: - V15 Schema (adds the HomeAreaOverride entity)

/// Adds `HomeAreaOverride` for home-area include discs and learned-place exclusions.
/// Pure-additive: a wholly new entity, no existing
/// model's shape changes, so V14 needs no inline freeze/alias (the same class
/// of bump as V14's `PlannedTrip`). CloudKit-clean: no unique constraints, no
/// arrays, no relationships, every field optional or defaulted → V14→V15 is a
/// lightweight migration that simply creates the new table. All other models
/// are unchanged from V14. MUST be runtime-validated on device (install old →
/// upgrade → fetch) before shipping.
enum TravelLogSchemaV15: VersionedSchema {
    static let versionIdentifier = Schema.Version(15, 0, 0)

    // V16 changes live Trip; freeze the full historical inverse graph.
    typealias Stay = SchemaFrozenModels.Stay
    typealias Trip = SchemaFrozenModels.Trip

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,    // new in V15
        ]
    }
}

// MARK: - Frozen V16–V17 Stay/Trip/TripTitleVariant graph

/// The exact persisted shapes V16 and V17 wrote to disk, frozen before V18
/// adds `Stay.timeZoneIdentifier`. All three must freeze together: `Trip`
/// closes the `Stay.trip ↔ Trip.stays` inverse, and `TripTitleVariant`
/// closes `Trip.localizedTitles ↔ TripTitleVariant.trip` — leaving either
/// side live would point a frozen relationship at a live type.
/// DO NOT EDIT — this freezes schema history.
enum SchemaFrozenModelsV17 {
    @Model final class Stay {
        var id: UUID = UUID()
        var startTime: Date = Date.now
        var endTime: Date = Date.now
        var durationMinutes: Int = 0
        var centroidLatitude: Double = 0
        var centroidLongitude: Double = 0
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var subLocality: String?
        var metroName: String?
        var islandName: String?
        var weatherData: Data?
        var avgTemperatureC: Double?
        var weatherConditionRaw: String?
        var precipitationMm: Double?
        var dayKey: Date?
        var transitFromPreviousRaw: String?
        var distanceFromPreviousKm: Double?
        var stepsWalked: Int?
        var isAirport: Bool = false
        var h3IndexRes6: String = ""
        var pingCount: Int = 0
        var distanceFromHomeKm: Double = 0
        var categoryRaw: String = ""
        var userOverridden: Bool = false
        var continuesPreviousTrip: Bool = false
        @Relationship var trip: Trip?
        var orderInTrip: Int?
        var pingIDsString: String = ""
        var sourceRaw: String = "liveSLC"

        init() {}
    }

    @Model final class Trip {
        var id: UUID = UUID()
        var startDate: Date = Date.now
        var endDate: Date?
        var isComplete: Bool = false
        var customName: String?
        var destinationSummary: String = ""
        var countryCodes: String = ""
        var aiGeneratedTitle: String?
        var titleSourceRevision: UUID?
        var aiGeneratedSummary: String?
        var summaryGeneratedAt: Date?
        var summaryGenerationVersion: Int?
        var summarySourceRaw: String?
        var classifiedByAI: Bool = false
        var userEdited: Bool = false
        var sourceRaw: String = "liveSLC"
        @Relationship(deleteRule: .nullify, inverse: \Stay.trip)
        var stays: [Stay]?
        @Relationship(deleteRule: .cascade, inverse: \TripTitleVariant.trip)
        var localizedTitles: [TripTitleVariant]?

        init() {}
    }

    @Model final class TripTitleVariant {
        var id: UUID = UUID()
        var languageTag: String = ""
        var title: String = ""
        var sourceTitle: String = ""
        var sourceRevision: UUID?
        var generationVersion: Int = 1
        var updatedAt: Date = Date.now
        @Relationship var trip: Trip?

        init() {}
    }
}

// MARK: - V16 Schema (localized AI-title variants)

/// Adds `TripTitleVariant`, one localized rendering of a Trip's canonical
/// `aiGeneratedTitle`, a source-revision UUID on both records, and an optional
/// inverse relationship on `Trip`.
///
/// V11 through V15 previously referenced the live Stay/Trip relationship
/// graph. Both models are frozen above and aliased by every one of those
/// schemas before the live Trip changes here; freezing only V15 would still
/// change the structural hashes of stores written at V11–V14.
///
/// The new entity has no unique constraints, all scalar fields are defaulted,
/// and both relationship sides are optional. Trip owns variants with a
/// cascade delete rule because they are derived children with no independent
/// lifetime. V15→V16 is therefore an additive lightweight migration, subject
/// to the standing physical-device upgrade validation before shipping.
enum TravelLogSchemaV16: VersionedSchema {
    static let versionIdentifier = Schema.Version(16, 0, 0)
    // Frozen since V18 (`Stay.timeZoneIdentifier`); see `SchemaFrozenModelsV17`.
    typealias Stay = SchemaFrozenModelsV17.Stay
    typealias Trip = SchemaFrozenModelsV17.Trip
    typealias TripTitleVariant = SchemaFrozenModelsV17.TripTitleVariant

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,
            Trip.self,                // gained optional localizedTitles in V16
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,    // new in V16
        ]
    }
}

// MARK: - V17 Schema (Core Location visits)

/// Pure-additive Visit evidence. Existing model shapes are unchanged.
enum TravelLogSchemaV17: VersionedSchema {
    static let versionIdentifier = Schema.Version(17, 0, 0)
    // Frozen since V18 (`Stay.timeZoneIdentifier`); see `SchemaFrozenModelsV17`.
    typealias Stay = SchemaFrozenModelsV17.Stay
    typealias Trip = SchemaFrozenModelsV17.Trip
    typealias TripTitleVariant = SchemaFrozenModelsV17.TripTitleVariant

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,
            Visit.self,
        ]
    }
}

// MARK: - V18 Schema (stay time zones)

/// Adds the optional `Stay.timeZoneIdentifier` so trip day counts can be
/// taken in the calendar of the place where each boundary stay happened
/// instead of the viewing device's zone. Pure-additive, optional, no
/// constraints: a lightweight migration, subject to the standing
/// physical-device upgrade validation before shipping.
enum TravelLogSchemaV18: VersionedSchema {
    static let versionIdentifier = Schema.Version(18, 0, 0)
    // Frozen since V20 (`Stay.temporaryHomeID`); see `SchemaFrozenModelsV19`.
    typealias Stay = SchemaFrozenModelsV19.Stay
    typealias Trip = SchemaFrozenModelsV19.Trip
    typealias TripTitleVariant = SchemaFrozenModelsV19.TripTitleVariant

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,                // gained optional timeZoneIdentifier in V18
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,
            Visit.self,
        ]
    }
}

// MARK: - V19 Schema (adds the TemporaryHome entity)

/// Adds `TemporaryHome`, a dated place the user declares as a temporary home
/// (see the model's doc). Pure-additive: a wholly new entity, no existing
/// model's shape changes, so V18 needs no inline freeze/alias (the same class
/// of bump as V15's `HomeAreaOverride` and V17's `Visit`). CloudKit-clean: no
/// unique constraints, no arrays, no relationships, every field optional or
/// defaulted, so V18→V19 is a lightweight migration that simply creates the
/// new table. All other models are unchanged from V18. MUST be
/// runtime-validated on device (install old → upgrade → fetch) before shipping.
enum TravelLogSchemaV19: VersionedSchema {
    static let versionIdentifier = Schema.Version(19, 0, 0)
    // Frozen since V20 (`Stay.temporaryHomeID`, `Trip.keptByTemporaryHome`,
    // `TemporaryHome.removedAt`); see `SchemaFrozenModelsV19`.
    typealias Stay = SchemaFrozenModelsV19.Stay
    typealias Trip = SchemaFrozenModelsV19.Trip
    typealias TripTitleVariant = SchemaFrozenModelsV19.TripTitleVariant
    typealias TemporaryHome = SchemaFrozenModelsV19.TemporaryHome

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,
            Visit.self,
            TemporaryHome.self,       // new in V19
        ]
    }
}

// MARK: - Frozen V18–V19 Stay/Trip/TripTitleVariant graph and V19 TemporaryHome

/// The exact persisted shapes V18 and V19 wrote to disk, frozen before V20
/// adds `Stay.temporaryHomeID`, `Trip.keptByTemporaryHome` and
/// `TemporaryHome.removedAt`. `Stay`, `Trip` and `TripTitleVariant` freeze
/// together for the reason `SchemaFrozenModelsV17` gives: each closes an
/// inverse relationship of another. `TemporaryHome` has no relationship and
/// is referenced by V19 only. DO NOT EDIT — this freezes schema history.
enum SchemaFrozenModelsV19 {
    @Model final class Stay {
        var id: UUID = UUID()
        var startTime: Date = Date.now
        var endTime: Date = Date.now
        var durationMinutes: Int = 0
        var centroidLatitude: Double = 0
        var centroidLongitude: Double = 0
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var subLocality: String?
        var metroName: String?
        var islandName: String?
        var weatherData: Data?
        var avgTemperatureC: Double?
        var weatherConditionRaw: String?
        var precipitationMm: Double?
        var dayKey: Date?
        var transitFromPreviousRaw: String?
        var distanceFromPreviousKm: Double?
        var stepsWalked: Int?
        var isAirport: Bool = false
        var h3IndexRes6: String = ""
        var pingCount: Int = 0
        var distanceFromHomeKm: Double = 0
        var categoryRaw: String = ""
        var userOverridden: Bool = false
        var continuesPreviousTrip: Bool = false
        @Relationship var trip: Trip?
        var orderInTrip: Int?
        var pingIDsString: String = ""
        var sourceRaw: String = "liveSLC"
        var timeZoneIdentifier: String?

        init() {}
    }

    @Model final class Trip {
        var id: UUID = UUID()
        var startDate: Date = Date.now
        var endDate: Date?
        var isComplete: Bool = false
        var customName: String?
        var destinationSummary: String = ""
        var countryCodes: String = ""
        var aiGeneratedTitle: String?
        var titleSourceRevision: UUID?
        var aiGeneratedSummary: String?
        var summaryGeneratedAt: Date?
        var summaryGenerationVersion: Int?
        var summarySourceRaw: String?
        var classifiedByAI: Bool = false
        var userEdited: Bool = false
        var sourceRaw: String = "liveSLC"
        @Relationship(deleteRule: .nullify, inverse: \Stay.trip)
        var stays: [Stay]?
        @Relationship(deleteRule: .cascade, inverse: \TripTitleVariant.trip)
        var localizedTitles: [TripTitleVariant]?

        init() {}
    }

    @Model final class TripTitleVariant {
        var id: UUID = UUID()
        var languageTag: String = ""
        var title: String = ""
        var sourceTitle: String = ""
        var sourceRevision: UUID?
        var generationVersion: Int = 1
        var updatedAt: Date = Date.now
        @Relationship var trip: Trip?

        init() {}
    }

    @Model final class TemporaryHome {
        var id: UUID = UUID()
        var label: String = ""
        var latitude: Double = 0
        var longitude: Double = 0
        var radiusKm: Double = 25
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var startedAt: Date = Date.now
        var endedAt: Date?
        var timeZoneIdentifier: String?
        var createdAt: Date = Date.now
        var modifiedAt: Date = Date.now

        init() {}
    }
}

// MARK: - V20 Schema (temporary-home provenance, kept trips, removals)

/// Adds three optional or defaulted attributes, all for temporary homes:
/// `Stay.temporaryHomeID` (which temporary home made the stay home, written
/// with its category), `Trip.keptByTemporaryHome` (the trip is kept whole by
/// this feature's mark, which the user can release) and
/// `TemporaryHome.removedAt` (a removal outlives every same-id twin).
/// No unique constraints, no arrays, no new relationships: a lightweight
/// migration. V18 and V19 alias `SchemaFrozenModelsV19`. MUST be
/// runtime-validated on device (install old → upgrade → fetch) and the
/// CloudKit schema deployed to Production before shipping.
enum TravelLogSchemaV20: VersionedSchema {
    static let versionIdentifier = Schema.Version(20, 0, 0)
    // Frozen since V21 (`Stay.temporaryHomeRevision`,
    // `TemporaryHome.coverageRevision`, `TemporaryHome.keptTripIDs`); see
    // `SchemaFrozenModelsV20`.
    typealias Stay = SchemaFrozenModelsV20.Stay
    typealias Trip = SchemaFrozenModelsV20.Trip
    typealias TripTitleVariant = SchemaFrozenModelsV20.TripTitleVariant
    typealias TemporaryHome = SchemaFrozenModelsV20.TemporaryHome

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,                // gained optional temporaryHomeID in V20
            Trip.self,                // gained keptByTemporaryHome in V20
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,
            Visit.self,
            TemporaryHome.self,       // gained optional removedAt in V20
        ]
    }
}

// MARK: - Frozen V20 Stay/Trip/TripTitleVariant/TemporaryHome graph

/// The exact persisted shapes V20 wrote to disk, frozen before V21 adds
/// `Stay.temporaryHomeRevision`, `TemporaryHome.coverageRevision` and
/// `TemporaryHome.keptTripIDs`. `Stay`, `Trip` and `TripTitleVariant` freeze
/// together for the reason `SchemaFrozenModelsV17` gives: each closes an
/// inverse relationship of another. `TemporaryHome` has no relationship.
/// DO NOT EDIT: this freezes schema history.
enum SchemaFrozenModelsV20 {
    @Model final class Stay {
        var id: UUID = UUID()
        var startTime: Date = Date.now
        var endTime: Date = Date.now
        var durationMinutes: Int = 0
        var centroidLatitude: Double = 0
        var centroidLongitude: Double = 0
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var subLocality: String?
        var metroName: String?
        var islandName: String?
        var weatherData: Data?
        var avgTemperatureC: Double?
        var weatherConditionRaw: String?
        var precipitationMm: Double?
        var dayKey: Date?
        var transitFromPreviousRaw: String?
        var distanceFromPreviousKm: Double?
        var stepsWalked: Int?
        var isAirport: Bool = false
        var h3IndexRes6: String = ""
        var pingCount: Int = 0
        var distanceFromHomeKm: Double = 0
        var categoryRaw: String = ""
        var userOverridden: Bool = false
        var temporaryHomeID: UUID?
        var continuesPreviousTrip: Bool = false
        @Relationship var trip: Trip?
        var orderInTrip: Int?
        var pingIDsString: String = ""
        var sourceRaw: String = "liveSLC"
        var timeZoneIdentifier: String?

        init() {}
    }

    @Model final class Trip {
        var id: UUID = UUID()
        var startDate: Date = Date.now
        var endDate: Date?
        var isComplete: Bool = false
        var customName: String?
        var destinationSummary: String = ""
        var countryCodes: String = ""
        var aiGeneratedTitle: String?
        var titleSourceRevision: UUID?
        var aiGeneratedSummary: String?
        var summaryGeneratedAt: Date?
        var summaryGenerationVersion: Int?
        var summarySourceRaw: String?
        var classifiedByAI: Bool = false
        var userEdited: Bool = false
        var keptByTemporaryHome: Bool = false
        var sourceRaw: String = "liveSLC"
        @Relationship(deleteRule: .nullify, inverse: \Stay.trip)
        var stays: [Stay]?
        @Relationship(deleteRule: .cascade, inverse: \TripTitleVariant.trip)
        var localizedTitles: [TripTitleVariant]?

        init() {}
    }

    @Model final class TripTitleVariant {
        var id: UUID = UUID()
        var languageTag: String = ""
        var title: String = ""
        var sourceTitle: String = ""
        var sourceRevision: UUID?
        var generationVersion: Int = 1
        var updatedAt: Date = Date.now
        @Relationship var trip: Trip?

        init() {}
    }

    @Model final class TemporaryHome {
        var id: UUID = UUID()
        var label: String = ""
        var latitude: Double = 0
        var longitude: Double = 0
        var radiusKm: Double = 25
        var locality: String?
        var administrativeArea: String?
        var country: String?
        var isoCountryCode: String?
        var startedAt: Date = Date.now
        var endedAt: Date?
        var timeZoneIdentifier: String?
        var createdAt: Date = Date.now
        var modifiedAt: Date = Date.now
        var removedAt: Date?

        init() {}
    }
}

// MARK: - V21 Schema (temporary-home coverage revisions and kept trips)

/// Adds three defaulted or optional attributes, all for temporary homes:
/// `TemporaryHome.coverageRevision` (bumped on every coverage change, so a
/// unit can tell a stale copy of the declaration from the one a stay was
/// stamped by), `TemporaryHome.keptTripIDs` (trips the user kept whole, a
/// comma-separated UUID string because CloudKit takes no arrays) and
/// `Stay.temporaryHomeRevision` (the revision that stamped the stay, written
/// and cleared with `temporaryHomeID`). No unique constraints, no arrays, no
/// new relationships: a lightweight migration. V20 aliases
/// `SchemaFrozenModelsV20`. MUST be runtime-validated on device (install old
/// → upgrade → fetch) and the CloudKit schema deployed to Production before
/// shipping.
enum TravelLogSchemaV21: VersionedSchema {
    static let versionIdentifier = Schema.Version(21, 0, 0)

    static var models: [any PersistentModel.Type] {
        [
            LocationPing.self,
            Stay.self,                // gained optional temporaryHomeRevision in V21
            Trip.self,
            Home.self,
            RoutinePlace.self,
            HexVisit.self,
            HiddenPhoto.self,
            PinnedPhoto.self,
            PhotoImportState.self,
            YearWrapped.self,
            PlannedTrip.self,
            HomeAreaOverride.self,
            TripTitleVariant.self,
            Visit.self,
            TemporaryHome.self,       // gained coverageRevision and keptTripIDs in V21
        ]
    }
}
