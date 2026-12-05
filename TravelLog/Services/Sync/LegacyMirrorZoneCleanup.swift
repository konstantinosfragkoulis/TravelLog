//
//  LegacyMirrorZoneCleanup.swift
//  TravelLog
//
//  One-time removal of the zone NSPersistentCloudKitContainer mirrored the
//  SwiftData store into. Never called automatically: run it only after the
//  new zone holds the data on every device.
//

import CloudKit
import Foundation

nonisolated enum LegacyMirrorZoneCleanup {

    static let mirrorZoneID = CKRecordZone.ID(
        zoneName: "com.apple.coredata.cloudkit.zone", ownerName: CKCurrentUserDefaultName)

    enum Outcome: Equatable, Sendable {
        case deleted
        case alreadyGone
    }

    enum CleanupError: Error, Equatable {
        /// The new zone is missing or empty: deleting the old copy now could
        /// leave iCloud with none.
        case newZoneNotVerified
    }

    /// Deletes the old mirror zone and every CD_ record in it. Refuses unless
    /// the new zone exists and holds at least one record. Other devices still
    /// on a mirroring build lose their sync source, so update them first.
    static func deleteLegacyMirrorZone(
        container: CKContainer = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
    ) async throws -> Outcome {
        let database = container.privateCloudDatabase
        do {
            let changes = try await database.recordZoneChanges(
                inZoneWith: CloudSyncEngine.zoneID, since: nil, desiredKeys: [], resultsLimit: 1)
            guard !changes.modificationResultsByID.isEmpty else { throw CleanupError.newZoneNotVerified }
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            throw CleanupError.newZoneNotVerified
        }
        do {
            let result = try await database.modifyRecordZones(saving: [], deleting: [mirrorZoneID])
            try result.deleteResults[mirrorZoneID]?.get()
            return .deleted
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            return .alreadyGone
        }
    }
}
