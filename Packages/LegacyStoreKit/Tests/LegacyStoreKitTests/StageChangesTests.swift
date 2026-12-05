//
//  StageChangesTests.swift
//  LegacyStoreKitTests
//

import Foundation
import Testing
@testable import LegacyStoreKit

struct StageChangesTests {
    @Test func v21HasNoChanges() {
        #expect(LegacyStoreReader.stageChanges(from: .v21).isEmpty)
    }

    @Test func v20GainsTheTemporaryHomeRevisionFields() {
        #expect(Set(LegacyStoreReader.stageChanges(from: .v20)) == [
            .attributeAdded(entity: "Stay", attribute: "temporaryHomeRevision", type: .int64, defaultValue: .value(.null)),
            .attributeAdded(entity: "TemporaryHome", attribute: "coverageRevision", type: .int64, defaultValue: .value(.int(0))),
            .attributeAdded(entity: "TemporaryHome", attribute: "keptTripIDs", type: .string, defaultValue: .value(.string(""))),
        ])
    }

    @Test func v14AddsEveryLaterEntityAndField() {
        #expect(Set(LegacyStoreReader.stageChanges(from: .v14)) == [
            .entityAdded(entity: "HomeAreaOverride"),
            .entityAdded(entity: "TripTitleVariant"),
            .entityAdded(entity: "Visit"),
            .entityAdded(entity: "TemporaryHome"),
            .relationshipAdded(entity: "Trip", relationship: "localizedTitles"),
            .attributeAdded(entity: "Trip", attribute: "titleSourceRevision", type: .uuid, defaultValue: .value(.null)),
            .attributeAdded(entity: "Trip", attribute: "keptByTemporaryHome", type: .bool, defaultValue: .value(.bool(false))),
            .attributeAdded(entity: "Stay", attribute: "timeZoneIdentifier", type: .string, defaultValue: .value(.null)),
            .attributeAdded(entity: "Stay", attribute: "temporaryHomeID", type: .uuid, defaultValue: .value(.null)),
            .attributeAdded(entity: "Stay", attribute: "temporaryHomeRevision", type: .int64, defaultValue: .value(.null)),
        ])
    }

    /// No supported stage adds a non-optional UUID or Date (V12's HexVisit.id
    /// was the only one, and V11 stores are refused), so every added value is
    /// a known constant.
    @Test(arguments: LegacySchemaVersion.allCases)
    func everyAddedDefaultIsAConstant(version: LegacySchemaVersion) {
        for case .attributeAdded(let entity, let attribute, _, let defaultValue) in LegacyStoreReader.stageChanges(from: version) {
            #expect(defaultValue != .uniformUnspecified, "\(version) \(entity).\(attribute)")
        }
    }

    /// The released history is purely additive; the stage verifier relies on
    /// it and fails closed on anything else.
    @Test(arguments: LegacySchemaVersion.allCases)
    func historyIsAdditive(version: LegacySchemaVersion) {
        for change in LegacyStoreReader.stageChanges(from: version) {
            switch change {
            case .entityAdded, .attributeAdded, .relationshipAdded: continue
            default: Issue.record("\(version): non-additive change \(change)")
            }
        }
    }
}
