//
//  WorkingCopyMigration.swift
//  LegacyStoreKit
//
//  Runs the released migration plan on a private copy of the store, with
//  CloudKit hard-coded off: the copy must never mirror, fetch or export.
//

import CoreData
import Foundation
import SwiftData

enum WorkingCopyMigration {
    /// The configuration the working copy opens with. Never `.automatic`,
    /// which would pick up the app's CloudKit entitlement.
    static func configuration(url: URL, schema: Schema) -> ModelConfiguration {
        ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
    }

    /// Migrates the store at `url` in place to V21 and returns the version it
    /// started at. Already at V21: opened and closed, which changes nothing.
    static func migrate(at url: URL) throws -> LegacySchemaVersion {
        let source = try LegacySourceVersion.detect(storeAt: url)
        let schema = Schema(versionedSchema: TravelLogSchemaV21.self)
        do {
            try autoreleasepool {
                let container = try ModelContainer(
                    for: schema,
                    migrationPlan: LegacyMigrationPlan.self,
                    configurations: [configuration(url: url, schema: schema)])
                // Touch the store so a lazily added store is surely loaded,
                // then let the container go to release the file.
                _ = try ModelContext(container).fetchCount(FetchDescriptor<Trip>())
            }
        } catch {
            if let error = error as? LegacyStoreError { throw error }
            let (domain, code) = LegacyStoreError.frameworkCode(error)
            throw LegacyStoreError.migrationFailed(domain: domain, code: code)
        }
        let migrated: LegacySchemaVersion?
        do {
            migrated = try LegacySourceVersion.detect(storeAt: url)
        } catch {
            // A transient read failure says nothing about the migration.
            if error.isRetryable { throw error }
            migrated = nil
        }
        guard migrated == .latest else { throw LegacyStoreError.notMigrated(found: migrated) }
        return source
    }
}
