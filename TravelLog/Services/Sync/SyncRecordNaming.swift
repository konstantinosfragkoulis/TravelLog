//
//  SyncRecordNaming.swift
//  TravelLog
//
//  Which tables sync, how their rows are named in CloudKit and which merge
//  rule each one takes. Pure: no CloudKit calls.
//

import CryptoKit
import Foundation

/// How a table's rows map to CloudKit record names.
nonisolated enum SyncEntityIdentity: Sendable, Equatable {
    /// Record name = entity + row id. Natural-key tables (HexVisit by cell,
    /// YearWrapped by year) are here too: the store mints their id as
    /// `SyncRecordNaming.naturalKeyID`, so every device names one cell or
    /// year with one id and two devices cannot mint twins.
    case rowID
    /// One logical row per account: a fixed record name whatever the local
    /// row's id; applying it replaces every local row of the table.
    case singleton
}

/// The conflict rule a table takes when two versions of one record meet.
nonisolated enum SyncMergeRule: Sendable, Equatable {
    /// Keep the columns changed locally since the last server version, take
    /// the server's for the rest, with column groups moving together.
    case perField(SyncColumnGroups)
    case hexVisit
    case yearWrapped
    case plannedTrip
    case home
    case temporaryHome
    case photoImportState
}

/// Columns that must move together in a per-field merge.
nonisolated struct SyncColumnGroups: Sendable, Equatable {
    nonisolated struct Group: Sendable, Equatable {
        var columns: [String]
        /// The columns the rest are derived from (a stay's centroid for its
        /// weather and leg). Empty: every column is an anchor.
        var anchors: [String] = []
    }
    var groups: [Group] = []
    static let none = SyncColumnGroups()
}

nonisolated struct SyncEntityDescriptor: Sendable, Equatable {
    var entity: String
    var identity: SyncEntityIdentity
    var merge: SyncMergeRule
    /// The column whose value names the row (id = `naturalKeyID`); the store
    /// keeps it UNIQUE and applies remote rows by it.
    var naturalKeyColumn: String? = nil
}

nonisolated enum SyncRecordNaming {

    /// The one custom zone all records live in.
    static let zoneName = "TravelLog"

    /// The single encrypted field holding a record's columns.
    static let payloadKey = "payload"

    /// Namespace for natural-key ids (UUIDv5). Never change it: every device
    /// must mint the same id for a cell or a year.
    static let naturalKeyNamespace = UUID(uuidString: "5B0E5C2A-3D4F-4E61-9A7B-1C2D3E4F5A6B")!

    /// The model name a natural-key id hashes, as restore and the store mint
    /// it: "HexVisit/<h3Index>", "YearWrapped/<year>".
    static let modelNames: [String: String] = [
        "hex_visit": "HexVisit",
        "year_wrapped": "YearWrapped",
        "photo_import_state": "PhotoImportState",
    ]

    /// The table name doubles as the record type: one record type per table.
    static func recordType(for entity: String) -> String { entity }

    static func recordName(entity: String, id: UUID) -> String {
        if descriptor(for: entity)?.identity == .singleton {
            return "\(entity).\(singletonID(entity: entity).uuidString)"
        }
        return "\(entity).\(id.uuidString)"
    }

    /// (entity, id) from a record name this layer minted; nil otherwise.
    static func parse(recordName: String) -> SyncRowKey? {
        guard let dot = recordName.lastIndex(of: ".") else { return nil }
        let entity = String(recordName[..<dot])
        guard descriptor(for: entity) != nil,
              let id = UUID(uuidString: String(recordName[recordName.index(after: dot)...]))
        else { return nil }
        return SyncRowKey(entity: entity, id: id)
    }

    /// The id a natural-key row must carry: UUIDv5 (SHA-1) of
    /// "<Model>/<key>", the format restore and the store use: a HexVisit's
    /// key is its h3 index, a YearWrapped's the year in decimal.
    static func naturalKeyID(entity: String, key: String) -> UUID {
        uuidV5(namespace: naturalKeyNamespace, name: "\(modelNames[entity] ?? entity)/\(key)")
    }

    /// The fixed id of a singleton table's row: "PhotoImportState/singleton".
    static func singletonID(entity: String) -> UUID {
        naturalKeyID(entity: entity, key: "singleton")
    }

    static func uuidV5(namespace: UUID, name: String) -> UUID {
        var bytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        bytes.append(contentsOf: Array(name.utf8))
        var hash = Array(Insecure.SHA1.hash(data: bytes)).prefix(16)
        hash[hash.startIndex + 6] = (hash[hash.startIndex + 6] & 0x0F) | 0x50
        hash[hash.startIndex + 8] = (hash[hash.startIndex + 8] & 0x3F) | 0x80
        let h = Array(hash)
        return UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
                           h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
    }

    // MARK: - Catalog

    /// Parents before children, so one batch applies a trip before its stays.
    /// Deletes apply in reverse.
    static let applyOrder: [String] = [
        "trip", "stay", "trip_title_variant", "home", "home_area_override",
        "temporary_home", "routine_place", "location_ping", "visit",
        "hidden_photo", "pinned_photo", "planned_trip", "hex_visit",
        "year_wrapped", "photo_import_state",
    ]

    static let descriptors: [String: SyncEntityDescriptor] = {
        func rowID(_ entity: String, _ merge: SyncMergeRule = .perField(.none)) -> SyncEntityDescriptor {
            SyncEntityDescriptor(entity: entity, identity: .rowID, merge: merge)
        }
        let all: [SyncEntityDescriptor] = [
            rowID("trip", .perField(SyncColumnGroups(groups: [
                // A canonical title belongs to the inputs it was derived from.
                .init(columns: ["ai_generated_title", "title_source_revision"]),
                .init(columns: ["destination_summary", "country_codes", "ai_generated_summary",
                                "summary_generated_at", "summary_generation_version",
                                "summary_source_raw"]),
            ]))),
            rowID("stay", .perField(SyncColumnGroups(groups: [
                // Weather and the inbound leg belong to exact geometry: a
                // copy that moved the centroid carries its cleared values.
                .init(columns: ["centroid_latitude", "centroid_longitude", "h3_index_res6",
                                "weather_data", "avg_temperature_c", "weather_condition_raw",
                                "precipitation_mm", "transit_from_previous_raw",
                                "distance_from_previous_km"],
                      anchors: ["centroid_latitude", "centroid_longitude", "h3_index_res6"]),
                .init(columns: ["locality", "administrative_area", "country", "iso_country_code",
                                "sub_locality", "metro_name", "island_name"]),
                .init(columns: ["start_time", "end_time", "duration_minutes", "day_key"]),
                .init(columns: ["temporary_home_id", "temporary_home_revision"]),
                .init(columns: ["trip_id", "order_in_trip"]),
            ]))),
            rowID("trip_title_variant", .perField(SyncColumnGroups(groups: [
                .init(columns: ["title", "source_title", "source_revision",
                                "generation_version", "updated_at"]),
            ]))),
            rowID("home", .home),
            rowID("home_area_override"),
            rowID("temporary_home", .temporaryHome),
            rowID("routine_place"),
            rowID("location_ping", .perField(SyncColumnGroups(groups: [
                .init(columns: ["locality", "sub_locality", "administrative_area", "country",
                                "iso_country_code", "is_geocoded"]),
            ]))),
            rowID("visit"),
            rowID("hidden_photo"),
            rowID("pinned_photo"),
            rowID("planned_trip", .plannedTrip),
            SyncEntityDescriptor(entity: "hex_visit", identity: .rowID, merge: .hexVisit, naturalKeyColumn: "h3_index"),
            SyncEntityDescriptor(entity: "year_wrapped", identity: .rowID, merge: .yearWrapped, naturalKeyColumn: "year"),
            SyncEntityDescriptor(entity: "photo_import_state", identity: .singleton, merge: .photoImportState),
        ]
        return Dictionary(uniqueKeysWithValues: all.map { ($0.entity, $0) })
    }()

    static func descriptor(for entity: String) -> SyncEntityDescriptor? { descriptors[entity] }

    static func naturalKeyColumn(for entity: String) -> String? { descriptors[entity]?.naturalKeyColumn }

    /// The natural key as `naturalKeyID` hashes it: text as stored, integers
    /// in decimal.
    static func naturalKeyString(_ value: SyncValue) -> String? {
        switch value {
        case .text(let s): s
        case .integer(let i): String(i)
        default: nil
        }
    }

    /// The id a natural-key row with these columns must carry; nil for other tables.
    static func expectedID(entity: String, columns: SyncColumns) -> UUID? {
        guard let column = naturalKeyColumn(for: entity),
              let value = columns[column], let key = naturalKeyString(value) else { return nil }
        return naturalKeyID(entity: entity, key: key)
    }

    /// DEBUG aid for the store: catalog tables and grouped columns the
    /// store's schema does not have, and synced tables missing from the catalog.
    static func catalogMismatches(schema: [String: SyncTableSchema]) -> [String] {
        var problems: [String] = []
        for entity in descriptors.keys.sorted() {
            guard let table = schema[entity] else { problems.append("missing table \(entity)"); continue }
            if case .perField(let groups) = descriptors[entity]!.merge {
                for column in groups.groups.flatMap(\.columns) where table.defaults[column] == nil {
                    problems.append("\(entity): unknown grouped column \(column)")
                }
            }
        }
        for entity in descriptors.keys.sorted() {
            if let column = descriptors[entity]?.naturalKeyColumn, schema[entity]?.defaults[column] == nil {
                problems.append("\(entity): unknown natural key column \(column)")
            }
        }
        for entity in schema.keys.sorted() where descriptors[entity] == nil {
            problems.append("table \(entity) has no sync descriptor")
        }
        return problems
    }
}
