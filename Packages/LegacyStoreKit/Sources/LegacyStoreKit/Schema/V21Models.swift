//
//  V21Models.swift
//  LegacyStoreKit
//
//  The 15 models of main 7b10e9e (app 1.10, schema V21), frozen to their
//  stored properties and the two relationships, in declaration order. These
//  are the "live" types `TravelLogSchemaV21` and every unaliased reference in
//  V3 through V20 resolve to, exactly as the released app's live models did.
//
//  Permitted edits against main's Models/ files: access control, isolation,
//  and literals for defaults that named app types (`DataSource.liveSLC`,
//  `ImportStatus.idle`, `HomeAreaOverride.Kind.include`). Behaviour, computed
//  properties and helpers are gone. DO NOT EDIT: tests compare every entity
//  version hash with the released app's.
//

import Foundation
import SwiftData

@Model final class LocationPing {
    var id: UUID = UUID()
    var timestamp: Date = Date.now
    var latitude: Double = 0
    var longitude: Double = 0
    var horizontalAccuracy: Double = 0
    var altitude: Double?
    var verticalAccuracy: Double?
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
    var temporaryHomeRevision: Int?
    var continuesPreviousTrip: Bool = false
    @Relationship
    var trip: Trip?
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

@Model final class Home {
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

    init() {}
}

@Model final class RoutinePlace {
    var id: UUID = UUID()
    var label: String = ""
    var latitude: Double = 0
    var longitude: Double = 0
    var radiusMeters: Double = 500
    var isActive: Bool = true
    var startedAt: Date = Date.now
    var endedAt: Date?

    init() {}
}

@Model final class HexVisit {
    var id: UUID = UUID()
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

@Model final class HiddenPhoto {
    var id: UUID = UUID()
    var localIdentifier: String = ""
    var cloudIdentifier: String?
    var tripID: UUID = UUID()
    var hiddenAt: Date = Date.now

    init() {}
}

@Model final class PinnedPhoto {
    var id: UUID = UUID()
    var localIdentifier: String = ""
    var cloudIdentifier: String?
    var tripID: UUID = UUID()
    var pinnedAt: Date = Date.now

    init() {}
}

@Model final class PhotoImportState {
    var id: UUID = UUID()
    var startedAt: Date = Date.now
    var completedAt: Date?
    var statusRaw: String = "idle"
    var totalAssetCount: Int = 0
    var processedAssetCount: Int = 0
    var acceptedPingCount: Int = 0
    var watermarkCreationDate: Date?
    var watermarkLocalIdentifier: String?
    var lastError: String?
    var lastUpdated: Date = Date.now
    var cancelRequested: Bool = false
    var originDeviceID: String = ""

    init() {}
}

@Model final class YearWrapped {
    var id: UUID = UUID()
    var year: Int = 0
    var generatedAt: Date = Date.now
    var viewedAt: Date?
    var statsData: Data?
    var yearNarrative: String?
    var yearNarrativeSourceRaw: String?
    var weatherCoverage: Double = 0
    var transitCoverage: Double = 0

    init() {}
}

@Model final class PlannedTrip {
    var id: UUID = UUID()
    var eventExternalIdentifier: String?
    var eventLocalIdentifier: String = ""
    var title: String = ""
    var startDate: Date = Date.now
    var endDate: Date = Date.now
    var isAllDay: Bool = false
    var locationText: String?
    var resolvedLatitude: Double?
    var resolvedLongitude: Double?
    var resolvedLocality: String?
    var resolvedCountry: String?
    var resolvedISOCountryCode: String?
    var distanceFromHomeKm: Double?
    var confidenceRaw: String = "low"
    var signalsRaw: String = ""
    var statusRaw: String = "upcoming"
    var matchedTripID: UUID?
    var forecastWeatherData: Data?
    var createdAt: Date = Date.now
    var lastSeenAt: Date = Date.now

    init() {}
}

@Model final class HomeAreaOverride {
    var id: UUID = UUID()
    var kindRaw: String = "include"
    var centerLatitude: Double = 0
    var centerLongitude: Double = 0
    var radiusKm: Double = 1
    var homeID: UUID?
    var sourceTripName: String?
    var createdAt: Date = Date.now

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
    @Relationship
    var trip: Trip?

    init() {}
}

@Model final class Visit {
    var id: UUID = UUID()
    var arrivalDate: Date = Date.now
    var departureDate: Date? = nil
    var latitude: Double = 0
    var longitude: Double = 0
    var horizontalAccuracy: Double = 0
    var receivedAt: Date = Date.now
    var stayID: UUID? = nil
    var isProcessed: Bool = false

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
    var coverageRevision: Int = 0
    var keptTripIDs: String = ""

    init() {}
}
