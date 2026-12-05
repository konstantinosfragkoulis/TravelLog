//
//  ContractTests.swift
//  LegacyStoreKitTests
//
//  The JSON shapes other work packages parse.
//

import CoreData
import Foundation
import Testing
@testable import LegacyStoreKit

struct ContractTests {
    private func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func valueForms() throws {
        let id = UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!
        #expect(try json([LegacyValue.null]) == "[null]")
        #expect(try json(LegacyValue.bool(true)) == #"{"b":true}"#)
        #expect(try json(LegacyValue.int(-42)) == #"{"i":-42}"#)
        #expect(try json(LegacyValue.double(1.0)) == #"{"d":"3ff0000000000000"}"#)
        #expect(try json(LegacyValue.date(Date(timeIntervalSinceReferenceDate: 0))) == #"{"t":"0000000000000000"}"#)
        #expect(try json(LegacyValue.string("a/\"b\"")) == #"{"s":"a/\"b\""}"#)
        #expect(try json(LegacyValue.uuid(id)) == #"{"u":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F"}"#)
        #expect(try json(LegacyValue.data(Data([1, 2, 3]))) == #"{"x":"AQID"}"#)
        #expect(try json(LegacyValue.reference(pk: 7, id: id)) == #"{"r":{"id":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F","pk":7}}"#)
        #expect(try json(LegacyValue.reference(pk: 7, id: nil)) == #"{"r":{"id":null,"pk":7}}"#)
    }

    @Test func valuesRoundTripBitExactly() throws {
        let values: [LegacyValue] = [
            .null, .bool(false), .int(.min), .int(.max),
            .double(Double.nan.bitPattern | 0x1234), .double((-0.0).bitPattern), .double(Double.infinity),
            .double(.ulpOfOne), .date(Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_7)),
            .string("Ελλάδα \u{0} \n"), .uuid(UUID()), .data(Data()), .reference(pk: 1, id: nil),
        ]
        let decoded = try JSONDecoder().decode([LegacyValue].self, from: JSONEncoder().encode(values))
        #expect(decoded == values)
        #expect(LegacyValue.double(-0.0).doubleValue?.sign == .minus)
    }

    @Test func malformedValuesAreRejected() {
        for text in [#"{"d":"3ff"}"#, #"{"b":true,"i":1}"#, #"{"x":"!!"}"#, #"{"q":1}"#, "{}"] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(LegacyValue.self, from: Data(text.utf8)) }
        }
    }

    @Test func rowLineSortsPKFirst() throws {
        let line = ManifestRowLine(pk: 3, values: ["zeta": .null, "alpha": .int(1), "trip": .reference(pk: 2, id: nil)])
        #expect(try json(line) == #"{"_pk":3,"alpha":{"i":1},"trip":{"r":{"id":null,"pk":2}},"zeta":null}"#)
        let back = try JSONDecoder().decode(ManifestRowLine.self, from: Data(try json(line).utf8))
        #expect(back.pk == 3)
        #expect(back.values == line.values)
    }

    @Test func evidenceRecordShape() throws {
        let record = LegacyMirrorEvidenceRecord(
            recordName: "R1", recordType: "CD_Trip", entity: "Trip", pk: 12, changeTag: nil,
            zoneName: "com.apple.coredata.cloudkit.zone", rowExists: true, needsUpload: false, needsCloudDelete: false)
        #expect(try json(record) == #"{"_pk":12,"changeTag":null,"entity":"Trip","needsCloudDelete":false,"needsUpload":false,"recordName":"R1","recordType":"CD_Trip","rowExists":true,"zoneName":"com.apple.coredata.cloudkit.zone"}"#)
        #expect(try JSONDecoder().decode(LegacyMirrorEvidenceRecord.self, from: Data(try json(record).utf8)) == record)
    }

    @Test func enumShapes() throws {
        #expect(try json(LegacyDefault.uniformUnspecified) == #"{"uniformUnspecified":{}}"#)
        #expect(try json(LegacyDefault.value(.int(0))) == #"{"value":{"_0":{"i":0}}}"#)
        #expect(try json(LegacyMirroringEvidence.records(count: 2)) == #"{"records":{"count":2}}"#)
        #expect(try json(LegacyMirroringEvidence.noMirroringTables) == #"{"noMirroringTables":{}}"#)
        #expect(try json(LegacySchemaVersion.v14) == "14")
    }

    @Test func retryableClassification() {
        #expect(LegacyStoreError.io(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError).isRetryable)
        #expect(LegacyStoreError.sqlite(code: 5, operation: "count").isRetryable)
        #expect(LegacyStoreError.sqlite(code: 261, operation: "count").isRetryable) // BUSY_RECOVERY
        #expect(!LegacyStoreError.sqlite(code: 11, operation: "count").isRetryable) // CORRUPT
        #expect(LegacyStoreError.migrationFailed(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError).isRetryable)
        #expect(!LegacyStoreError.migrationFailed(domain: NSCocoaErrorDomain, code: 134110).isRetryable)
        #expect(!LegacyStoreError.unknownSchema.isRetryable)
        #expect(!LegacyStoreError.countMismatch(entity: "Trip", reflected: 1, raw: 2).isRetryable)
        #expect(LegacyStoreError.loadFailed(domain: NSCocoaErrorDomain, code: 134090).isRetryable) // store timeout
        #expect(LegacyStoreError.fetchFailed(entity: "Trip", domain: NSCocoaErrorDomain, code: NSManagedObjectContextLockingError).isRetryable)
        #expect(LegacyStoreError.migrationFailed(domain: NSCocoaErrorDomain, code: NSPersistentStoreCoordinatorLockingError).isRetryable)
    }

    @Test func wrappedTransientCausesWin() {
        let busy = NSError(domain: NSCocoaErrorDomain, code: 134110, userInfo: ["NSSQLiteErrorDomain": NSNumber(value: 5)])
        #expect(LegacyStoreError.frameworkCode(busy) == ("NSSQLiteErrorDomain", 5))
        let io = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "x", code: 1, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))])])
        #expect(LegacyStoreError.frameworkCode(io) == (NSPOSIXErrorDomain, Int(EIO)))
        let corrupt = NSError(domain: NSCocoaErrorDomain, code: 259, userInfo: ["NSSQLiteErrorDomain": NSNumber(value: 11)])
        #expect(LegacyStoreError.frameworkCode(corrupt) == (NSCocoaErrorDomain, 259))
    }
}
