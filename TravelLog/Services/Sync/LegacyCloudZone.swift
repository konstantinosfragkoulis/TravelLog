//
//  LegacyCloudZone.swift
//  TravelLog
//
//  The zone the released app's SwiftData store mirrored into through
//  NSPersistentCloudKitContainer, and the record types it holds. This build
//  only reads it, with metadata-only fetches (and the row ids of records the
//  legacy store deleted, `CloudKitLegacyRecordIDResolver`): to prove a
//  migration's coverage, to decide which account a migrated store belongs
//  to, to warn about devices still on the old app and to hydrate a fresh
//  install. Nothing ever deletes the zone or writes its records (hydration's
//  mirror may save the zone and subscription again, unchanged): devices
//  still on the old app sync through them.
//

import CloudKit
import Foundation

nonisolated enum LegacyCloudZone {

    static let zoneName = "com.apple.coredata.cloudkit.zone"

    static let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)

    /// The database subscription the old app's mirroring registered; its
    /// pushes announce old-zone changes (`OldZoneMonitor`).
    static let subscriptionID = "com.apple.coredata.cloudkit.private.subscription"

    /// The released schemas' entities (V21's fifteen; V14 to V20 hold
    /// subsets, and no entity was ever removed).
    static let entityNames: [String] = [
        "LocationPing", "Stay", "Trip", "Home", "RoutinePlace", "HexVisit", "HiddenPhoto", "PinnedPhoto",
        "PhotoImportState", "YearWrapped", "PlannedTrip", "HomeAreaOverride", "TripTitleVariant", "Visit",
        "TemporaryHome",
    ]

    /// Core Data names a mirrored entity's record type "CD_<Entity>".
    static let knownRecordTypes: Set<String> = Set(entityNames.map { "CD_\($0)" })

    static func isKnownRecordType(_ recordType: String) -> Bool {
        knownRecordTypes.contains(recordType)
    }

    /// The synced table whose record name a legacy record's row id gives
    /// ("CD_TripTitleVariant" -> "trip_title_variant"): rowID tables
    /// without a natural key only; nil for the others.
    static func syncEntity(forRecordType recordType: String) -> String? {
        guard isKnownRecordType(recordType) else { return nil }
        var entity = ""
        for character in recordType.dropFirst(3) {
            if character.isUppercase, !entity.isEmpty { entity.append("_") }
            entity.append(Character(character.lowercased()))
        }
        guard let descriptor = SyncRecordNaming.descriptor(for: entity),
              descriptor.identity == .rowID, descriptor.naturalKeyColumn == nil else { return nil }
        return entity
    }
}
