//
//  LegacyMigrationPlan.swift
//  LegacyStoreKit
//
//  main 7b10e9e's `TravelLogMigrationPlan`, renamed and cut to V14 through
//  V21 (release 1.3 onward; older stores are refused before this runs). Every
//  stage lightweight, in the released order, including V16, V17, V19 and V20,
//  which no release shipped but every shipped store migrated through. Only
//  `migrateWorkingCopy` uses it, on a private copy of the store with CloudKit off.
//

import SwiftData

enum LegacyMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [TravelLogSchemaV14.self, TravelLogSchemaV15.self, TravelLogSchemaV16.self, TravelLogSchemaV17.self, TravelLogSchemaV18.self, TravelLogSchemaV19.self, TravelLogSchemaV20.self, TravelLogSchemaV21.self]
    }

    static var stages: [MigrationStage] {
        [
            .lightweight(fromVersion: TravelLogSchemaV14.self, toVersion: TravelLogSchemaV15.self),
            .lightweight(fromVersion: TravelLogSchemaV15.self, toVersion: TravelLogSchemaV16.self),
            .lightweight(
                fromVersion: TravelLogSchemaV16.self,
                toVersion: TravelLogSchemaV17.self
            ),
            .lightweight(
                fromVersion: TravelLogSchemaV17.self,
                toVersion: TravelLogSchemaV18.self
            ),
            .lightweight(
                fromVersion: TravelLogSchemaV18.self,
                toVersion: TravelLogSchemaV19.self
            ),
            .lightweight(
                fromVersion: TravelLogSchemaV19.self,
                toVersion: TravelLogSchemaV20.self
            ),
            .lightweight(
                fromVersion: TravelLogSchemaV20.self,
                toVersion: TravelLogSchemaV21.self
            ),
        ]
    }
}
