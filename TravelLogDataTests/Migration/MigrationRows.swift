//
//  MigrationRows.swift
//  TravelLogDataTests
//
//  Made-up V21 manifest rows for the migration tests: fictional places,
//  labels and dates, deterministic ids.
//

import Foundation
@testable import TravelLog

enum MigrationRows {
    typealias Row = [String: LegacyValue]

    static let day: Double = 86_400
    /// 2025-02-01, the made-up timeline's origin.
    static let origin: Double = 760_060_800

    static func date(_ days: Double) -> LegacyValue { .date(Date(timeIntervalSinceReferenceDate: origin + days * day)) }
    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))! }
    static func ref(_ pk: Int64, _ id: UUID) -> LegacyValue { .reference(pk: pk, id: id) }

    /// Fictional places on real H3 cells.
    static let harbour = (lat: 44.3, lon: 12.9)
    static let village = (lat: 44.1, lon: 13.1)
    static let ridge = (lat: 46.0, lon: 2.0)
    static func cell(_ point: (lat: Double, lon: Double)) -> String {
        H3Service.cellIndex(latitude: point.lat, longitude: point.lon) ?? "863c53977ffffff"
    }

    static func trip(
        _ pk: Int64, _ id: UUID, from start: Double, to end: Double?, name: String? = nil,
        title: String? = "Harbour Days", revision: UUID? = MigrationRows.id(900), userEdited: Bool = false,
        kept: Bool = false, summary: String = "Mirto"
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "startDate": date(start), "endDate": end.map(date) ?? .null,
            "countryCodes": .string("IT"), "destinationSummary": .string(summary), "sourceRaw": .string("liveSLC"),
            "isComplete": .bool(end != nil), "classifiedByAI": .bool(false), "userEdited": .bool(userEdited),
            "keptByTemporaryHome": .bool(kept), "customName": name.map(LegacyValue.string) ?? .null,
            "aiGeneratedTitle": title.map(LegacyValue.string) ?? .null,
            "titleSourceRevision": revision.map(LegacyValue.uuid) ?? .null,
            "aiGeneratedSummary": .string("A made-up week by the sea."),
            "summaryGeneratedAt": date(end ?? start), "summaryGenerationVersion": .int(1),
            "summarySourceRaw": .string("deterministic"),
        ]
    }

    static func stay(
        _ pk: Int64, _ id: UUID, trip: (pk: Int64, id: UUID)?, from start: Double, hours: Double = 20,
        at point: (lat: Double, lon: Double) = harbour, locality: String = "Mirto", order: Int64? = nil,
        category: String = "destination"
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "trip": trip.map { ref($0.pk, $0.id) } ?? .null,
            "startTime": date(start), "endTime": date(start + hours / 24), "durationMinutes": .int(Int64(hours * 60)),
            "categoryRaw": .string(category), "centroidLatitude": .double(point.lat), "centroidLongitude": .double(point.lon),
            "h3IndexRes6": .string(cell(point)), "locality": .string(locality), "country": .string("Elyria"),
            "isoCountryCode": .string("IT"), "administrativeArea": .string("Isles"), "sourceRaw": .string("liveSLC"),
            "pingIDsString": .string(""), "pingCount": .int(0), "distanceFromHomeKm": .double(310.5),
            "orderInTrip": order.map(LegacyValue.int) ?? .null, "timeZoneIdentifier": .string("Europe/Rome"),
            "isAirport": .bool(false), "userOverridden": .bool(false), "continuesPreviousTrip": .bool(false),
        ]
    }

    static func variant(
        _ pk: Int64, _ id: UUID, trip: (pk: Int64, id: UUID)?, language: String, title: String,
        updated: Double, source: String = "Harbour Days", revision: UUID? = MigrationRows.id(900)
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "trip": trip.map { ref($0.pk, $0.id) } ?? .null,
            "languageTag": .string(language), "title": .string(title), "sourceTitle": .string(source),
            "generationVersion": .int(2), "updatedAt": date(updated), "sourceRevision": revision.map(LegacyValue.uuid) ?? .null,
        ]
    }

    static func home(_ pk: Int64, _ id: UUID, label: String, from start: Double = -400) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "label": .string(label), "latitude": .double(45.1), "longitude": .double(9.2),
            "radiusKm": .double(2.0), "startedAt": date(start), "locality": .string("Valdoro"), "country": .string("Elyria"),
            "isoCountryCode": .string("IT"),
        ]
    }

    static func temporaryHome(
        _ pk: Int64, _ id: UUID, label: String, modified: Double, created: Double = -30,
        removed: Double? = nil, kept: String = ""
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "label": .string(label), "latitude": .double(44.2), "longitude": .double(13.0),
            "radiusKm": .double(10.0), "startedAt": date(created), "createdAt": date(created), "modifiedAt": date(modified),
            "removedAt": removed.map(date) ?? .null, "keptTripIDs": .string(kept), "coverageRevision": .int(1),
            "locality": .string("Mirto"), "country": .string("Elyria"), "isoCountryCode": .string("IT"),
            "timeZoneIdentifier": .string("Europe/Rome"),
        ]
    }

    static func routinePlace(_ pk: Int64, _ id: UUID, label: String) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "label": .string(label), "latitude": .double(45.12), "longitude": .double(9.21),
            "radiusMeters": .double(150.0), "startedAt": date(-200), "isActive": .bool(true),
        ]
    }

    static func homeAreaOverride(_ pk: Int64, _ id: UUID, created: Double, trip: String) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "centerLatitude": .double(45.3), "centerLongitude": .double(9.4),
            "radiusKm": .double(3.0), "createdAt": date(created), "kindRaw": .string("include"),
            "sourceTripName": .string(trip),
        ]
    }

    static func visit(_ pk: Int64, _ id: UUID, arrival: Double) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "arrivalDate": date(arrival), "departureDate": date(arrival + 0.3),
            "receivedAt": date(arrival + 0.3), "latitude": .double(44.3), "longitude": .double(12.9),
            "horizontalAccuracy": .double(35.0), "isProcessed": .bool(true),
        ]
    }

    static func hiddenPhoto(_ pk: Int64, _ id: UUID, asset: String, trip: UUID) -> Row {
        ["_pk": .int(pk), "id": .uuid(id), "localIdentifier": .string(asset), "tripID": .uuid(trip), "hiddenAt": date(3)]
    }

    static func pinnedPhoto(_ pk: Int64, _ id: UUID, asset: String, trip: UUID) -> Row {
        ["_pk": .int(pk), "id": .uuid(id), "localIdentifier": .string(asset), "tripID": .uuid(trip), "pinnedAt": date(3)]
    }

    static func plannedTrip(_ pk: Int64, _ id: UUID, title: String, created: Double) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "title": .string(title), "startDate": date(40), "endDate": date(44),
            "createdAt": date(created), "lastSeenAt": date(created), "eventLocalIdentifier": .string("made-up-event-1"),
            "confidenceRaw": .string("medium"), "statusRaw": .string("upcoming"), "signalsRaw": .string(""),
            "isAllDay": .bool(true),
        ]
    }

    static func photoImportState(_ pk: Int64, _ id: UUID, device: String) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "originDeviceID": .string(device), "statusRaw": .string("paused"),
            "startedAt": date(5), "lastUpdated": date(5.1), "totalAssetCount": .int(40), "processedAssetCount": .int(12),
            "acceptedPingCount": .int(9), "cancelRequested": .bool(false),
        ]
    }

    static func hexVisit(
        _ pk: Int64, _ id: UUID, at point: (lat: Double, lon: Double), first: Double, last: Double, count: Int64,
        locality: String? = "Mirto"
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "h3Index": .string(cell(point)), "firstVisited": date(first),
            "lastVisited": date(last), "visitCount": .int(count), "locality": locality.map(LegacyValue.string) ?? .null,
            "country": .string("Elyria"), "isoCountryCode": .string("IT"),
            "centerLatitude": .double(point.lat), "centerLongitude": .double(point.lon),
        ]
    }

    static func yearWrapped(
        _ pk: Int64, _ id: UUID, year: Int64, generated: Double, viewed: Double?, narrative: String? = nil
    ) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "year": .int(year), "generatedAt": date(generated),
            "viewedAt": viewed.map(date) ?? .null, "weatherCoverage": .double(0.5), "transitCoverage": .double(0.25),
            "yearNarrative": narrative.map(LegacyValue.string) ?? .null,
            "yearNarrativeSourceRaw": narrative == nil ? .null : .string("deterministic"),
        ]
    }

    static func ping(_ pk: Int64, _ id: UUID, at seconds: Double, point: (lat: Double, lon: Double) = harbour) -> Row {
        [
            "_pk": .int(pk), "id": .uuid(id), "timestamp": .date(Date(timeIntervalSinceReferenceDate: origin + seconds)),
            "latitude": .double(point.lat), "longitude": .double(point.lon), "h3IndexRes6": .string(cell(point)),
            "horizontalAccuracy": .double(12.0), "sourceRaw": .string("liveSLC"), "isProcessed": .bool(true),
            "isGeocoded": .bool(false),
        ]
    }

    /// One plain row of every entity, no duplicates: a trip with two stays
    /// and a French title, and one of everything else.
    static func basic() -> [BackupEntity: [Row]] {
        let trip = (pk: Int64(1), id: id(1))
        return [
            .trip: [MigrationRows.trip(1, trip.id, from: 0, to: 3)],
            .stay: [
                stay(1, id(11), trip: trip, from: 0, order: 0),
                stay(2, id(12), trip: trip, from: 1.5, at: village, locality: "Porto Lume", order: 1),
                stay(3, id(13), trip: nil, from: -10, at: (45.1, 9.2), locality: "Valdoro", category: "home"),
            ],
            .tripTitleVariant: [variant(1, id(21), trip: trip, language: "fr", title: "Jours au port", updated: 4)],
            .home: [home(1, id(31), label: "Flat")],
            .temporaryHome: [temporaryHome(1, id(41), label: "Seaside base", modified: -2, kept: id(1).uuidString)],
            .routinePlace: [routinePlace(1, id(51), label: "Pool")],
            .homeAreaOverride: [homeAreaOverride(1, id(61), created: -5, trip: "Lakeside")],
            .visit: [visit(1, id(71), arrival: 0.2)],
            .hiddenPhoto: [hiddenPhoto(1, id(81), asset: "MADEUP-ASSET-1/L0/001", trip: id(1))],
            .pinnedPhoto: [pinnedPhoto(1, id(91), asset: "MADEUP-ASSET-2/L0/001", trip: id(1))],
            .plannedTrip: [plannedTrip(1, id(101), title: "Ridge walk", created: 10)],
            .photoImportState: [photoImportState(1, id(111), device: "MADEUP-DEVICE-1")],
            .hexVisit: [
                hexVisit(1, id(121), at: harbour, first: 0, last: 1, count: 2),
                hexVisit(2, id(122), at: village, first: 1.5, last: 2, count: 1),
            ],
            .yearWrapped: [yearWrapped(1, id(131), year: 2024, generated: -30, viewed: -29, narrative: "A made-up year.")],
            .locationPing: [ping(1, id(141), at: 3_600), ping(2, id(142), at: 7_200, point: village)],
        ]
    }
}
