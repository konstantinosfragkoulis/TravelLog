//
//  SchemaTests.swift
//  LegacyStoreKitTests
//
//  The frozen schemas hash exactly as the released app's, and the reader
//  tells every version apart.
//

import CoreData
import Foundation
import SwiftData
import Testing
@testable import LegacyStoreKit

struct SchemaTests {
    @Test func versionHashesEqualTheGoldens() throws {
        let goldens = try TestSupport.goldens()
        #expect(Set(goldens.keys).isSuperset(of: LegacySchemaVersion.allCases.map(\.description)), "Bundled goldens cover V3...V21")
        #expect(!goldens.keys.contains { $0.hasSuffix("-conflict") }, "WP0's goldens disagree with the release store")
        for version in LegacySchemaVersion.allCases {
            guard let golden = goldens[version.description] else { continue }
            let actual = LegacySchemas.versionHashes(for: version).mapValues { $0.base64EncodedString() }
            #expect(actual == golden, "\(version) entity version hashes differ from the released app's")
        }
    }

    @Test func everyVersionHasDistinctHashes() {
        let all = LegacySchemaVersion.allCases.map { LegacySchemas.versionHashes(for: $0) }
        #expect(Set(all.map { $0.description }).count == all.count)
        for (index, version) in LegacySchemaVersion.allCases.enumerated() {
            #expect(LegacySchemas.version(matching: all[index]) == version)
        }
    }

    @Test func planCoversEveryVersionInOrder() {
        let identifiers = LegacyMigrationPlan.schemas.map { $0.versionIdentifier }
        #expect(identifiers == LegacySchemaVersion.allCases.map { Schema.Version($0.rawValue, 0, 0) })
        #expect(LegacyMigrationPlan.stages.count == LegacySchemaVersion.allCases.count - 1)
        #expect(TravelLogSchemaV21.versionIdentifier == Schema.Version(21, 0, 0))
    }

    @Test func v21ModelHasTheTwoRelationships() throws {
        let model = LegacySchemas.managedObjectModel(for: .v21)
        let trip = try #require(model.entitiesByName["Trip"])
        #expect(trip.relationshipsByName["stays"]?.deleteRule == .nullifyDeleteRule)
        #expect(trip.relationshipsByName["stays"]?.inverseRelationship?.name == "trip")
        #expect(trip.relationshipsByName["localizedTitles"]?.deleteRule == .cascadeDeleteRule)
        #expect(trip.relationshipsByName["localizedTitles"]?.destinationEntity?.name == "TripTitleVariant")
        let relationships = model.entities.flatMap { entity in entity.relationshipsByName.keys.map { "\(entity.name ?? "").\($0)" } }
        #expect(Set(relationships) == ["Trip.stays", "Trip.localizedTitles", "Stay.trip", "TripTitleVariant.trip"])
        #expect(model.entities.count == 15)
    }
}
