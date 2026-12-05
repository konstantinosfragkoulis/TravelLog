//
//  MirroringEvidenceTests.swift
//  LegacyStoreKitTests
//
//  Evidence from crafted CloudKit metadata tables, laid out as a 1.10 store
//  on iOS 26 has them (and as older systems had them). WP0's mirrored
//  fixture covers a real mirror in FixtureTests.
//

import CloudKit
import Foundation
import SQLite3
import Testing
@testable import LegacyStoreKit

struct MirroringEvidenceTests {
    static let zone = "com.apple.coredata.cloudkit.zone"

    @Test func localStoreHasNoMirroringTables() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21)
        let output = root.appendingPathComponent("evidence.ndjson")
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: output) == .noMirroringTables)
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func emptyMetadataTablesCountEntityRows() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21, rowsPerEntity: 3)
        try CraftedMirror.createTables(in: store)
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e"))
            == .noRecordMetadata(entityRowCount: 15 * 3))

        let empty = root.appendingPathComponent("empty/TravelLog.store")
        try SyntheticLegacyStore.make(at: empty, version: .v21, rowsPerEntity: 0)
        try CraftedMirror.createTables(in: empty)
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: empty, to: root.appendingPathComponent("e2"))
            == .noRecordMetadata(entityRowCount: 0))
    }

    @Test func unexpectedMetadataLayoutIsUnreadable() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21)
        try CraftedMirror.execute(in: store, "CREATE TABLE ANSCKRECORDMETADATA (Z_PK INTEGER PRIMARY KEY, ZENTITYID INTEGER, ZENTITYPK INTEGER)")
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e"))
            == .unreadable(reason: "metadataColumns"))
    }

    @Test func partialMirroringTablesAreUnreadable() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21)
        try CraftedMirror.execute(in: store, "CREATE TABLE ANSCKRECORDZONEMETADATA (Z_PK INTEGER PRIMARY KEY, ZCKRECORDZONENAME VARCHAR)")
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e"))
            == .unreadable(reason: "metadataTable"))
    }

    @Test func outputAndStoreErrorsThrow() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21)
        let existing = root.appendingPathComponent("existing")
        try Data().write(to: existing)
        #expect(throws: LegacyStoreError.destinationExists) {
            try LegacyStoreReader.mirroringEvidence(storeAt: store, to: existing)
        }
        #expect(throws: LegacyStoreError.storeMissing) {
            try LegacyStoreReader.mirroringEvidence(storeAt: root.appendingPathComponent("none.store"), to: root.appendingPathComponent("e"))
        }
    }

    @Test func recordsCarryDecodedChangeTags() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21, rowsPerEntity: 4)
        try CraftedMirror.createTables(in: store)
        let trip = try CraftedMirror.entityID("Trip", in: store)
        let stay = try CraftedMirror.entityID("Stay", in: store)
        let visit = try CraftedMirror.entityID("Visit", in: store)

        // Current layout: encoded record asset, LZFSE, archive root.
        try CraftedMirror.addRecord(in: store, pk: 1, name: "A-trip", entityID: trip, entityPK: 1,
                                    encodedRecord: CraftedMirror.compressed(CraftedMirror.rootArchive("A-trip", type: "CD_Trip", tag: "tag-trip-1")))
        // System-fields asset, coder form, uncompressed.
        try CraftedMirror.addRecord(in: store, pk: 2, name: "B-stay", entityID: stay, entityPK: 2,
                                    systemFields: CraftedMirror.systemFieldsArchive("B-stay", type: "CD_Stay", tag: "tag-stay-2"))
        // A deleted row awaiting its cloud delete, with no archive.
        try CraftedMirror.addRecord(in: store, pk: 3, name: "C-gone", entityID: stay, entityPK: 999, needsCloudDelete: true)
        // An archive for another record name: not trusted.
        try CraftedMirror.addRecord(in: store, pk: 4, name: "D-trip", entityID: trip, entityPK: 2,
                                    encodedRecord: CraftedMirror.rootArchive("someone-else", type: "CD_Trip", tag: "tag-x"))
        // Garbage.
        try CraftedMirror.addRecord(in: store, pk: 5, name: "E-trip", entityID: trip, entityPK: 3,
                                    encodedRecord: Data("bvx2 not really".utf8), needsUpload: true)
        // External storage.
        let file = "8D1F3C2A-0000-4000-8000-000000000001"
        let external = MirroringEvidenceReader.externalDataDirectory(forStoreAt: store)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try CraftedMirror.compressed(CraftedMirror.rootArchive("F-visit", type: "CD_Visit", tag: "tag-ext"))
            .write(to: external.appendingPathComponent(file))
        try CraftedMirror.addRecord(in: store, pk: 6, name: "F-visit", entityID: visit, entityPK: 1,
                                    externalEncodedRecord: Data([2]) + Data(file.utf8) + Data([0]))

        let before = try TestSupport.dataDigests(of: store)
        let output = root.appendingPathComponent(LegacyMirrorEvidenceRecord.fileName)
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: output) == .records(count: 6))
        #expect(try TestSupport.dataDigests(of: store) == before)

        let records = try LegacyStoreReader.evidenceRecords(at: output)
        #expect(records.map(\.recordName) == ["A-trip", "B-stay", "C-gone", "D-trip", "E-trip", "F-visit"])
        #expect(records.map(\.changeTag) == ["tag-trip-1", "tag-stay-2", nil, nil, nil, "tag-ext"])
        #expect(records.map(\.entity) == ["Trip", "Stay", "Stay", "Trip", "Trip", "Visit"])
        #expect(records.map(\.recordType) == ["CD_Trip", "CD_Stay", "CD_Stay", "CD_Trip", "CD_Trip", "CD_Visit"])
        #expect(records.map(\.pk) == [1, 2, 999, 2, 3, 1])
        #expect(records.map(\.rowExists) == [true, true, false, true, true, true])
        #expect(records.map(\.needsCloudDelete) == [false, false, true, false, false, false])
        #expect(records.map(\.needsUpload) == [false, false, false, false, true, false])
        #expect(records.allSatisfy { $0.zoneName == Self.zone })
    }

    @Test func inlineSystemFieldsOfOlderSystemsDecode() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v15, rowsPerEntity: 2)
        try CraftedMirror.execute(in: store, """
            CREATE TABLE ANSCKRECORDMETADATA (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
              ZENTITYID INTEGER, ZENTITYPK INTEGER, ZNEEDSUPLOAD INTEGER, ZCKRECORDNAME VARCHAR,
              ZCKRECORDSYSTEMFIELDS BLOB)
            """)
        let trip = try CraftedMirror.entityID("Trip", in: store)
        try CraftedMirror.execute(in: store,
            "INSERT INTO ANSCKRECORDMETADATA (Z_PK, ZENTITYID, ZENTITYPK, ZNEEDSUPLOAD, ZCKRECORDNAME, ZCKRECORDSYSTEMFIELDS) VALUES (1, \(trip), 2, 0, 'old-1', ?)",
            blob: CraftedMirror.systemFieldsArchive("old-1", type: "CD_Trip", tag: "tag-old"))
        let output = root.appendingPathComponent("e")
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: output) == .records(count: 1))
        let record = try #require(LegacyStoreReader.evidenceRecords(at: output).first)
        #expect(record.changeTag == "tag-old")
        #expect(record.zoneName == Self.zone)
        #expect(record.rowExists)
    }
}

/// Builds Core Data CloudKit metadata tables with made-up records.
enum CraftedMirror {
    static func createTables(in store: URL) throws {
        try execute(in: store, """
            CREATE TABLE ANSCKRECORDMETADATA (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
              ZENTITYID INTEGER, ZENTITYPK INTEGER, ZLASTEXPORTEDTRANSACTIONNUMBER INTEGER,
              ZNEEDSCLOUDDELETE INTEGER, ZNEEDSLOCALDELETE INTEGER, ZNEEDSUPLOAD INTEGER,
              ZPENDINGEXPORTCHANGETYPENUMBER INTEGER, ZPENDINGEXPORTTRANSACTIONNUMBER INTEGER,
              ZENCODEDRECORDASSET INTEGER, ZRECORDZONE INTEGER, ZSYSTEMFIELDSASSET INTEGER, ZCKRECORDNAME VARCHAR)
            """)
        for table in ["ANSCKRECORDMETADATAENCODEDRECORDASSET", "ANSCKRECORDMETADATASYSTEMFIELDSASSET"] {
            try execute(in: store, """
                CREATE TABLE \(table) (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
                  ZRECORD INTEGER, ZBINARYDATA BLOB, ZEXTERNALBINARYDATA BLOB)
                """)
        }
        try execute(in: store, """
            CREATE TABLE ANSCKRECORDZONEMETADATA (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
              ZDATABASE INTEGER, ZCKOWNERNAME VARCHAR, ZCKRECORDZONENAME VARCHAR)
            """)
        try execute(in: store, "INSERT INTO ANSCKRECORDZONEMETADATA (Z_PK, ZCKOWNERNAME, ZCKRECORDZONENAME) VALUES (1, '__defaultOwner__', '\(MirroringEvidenceTests.zone)')")
    }

    static func addRecord(
        in store: URL, pk: Int, name: String, entityID: Int64, entityPK: Int64,
        encodedRecord: Data? = nil, systemFields: Data? = nil, externalEncodedRecord: Data? = nil,
        needsUpload: Bool = false, needsCloudDelete: Bool = false
    ) throws {
        var encodedAsset = "NULL"
        var systemAsset = "NULL"
        if let encodedRecord {
            try execute(in: store, "INSERT INTO ANSCKRECORDMETADATAENCODEDRECORDASSET (Z_PK, ZRECORD, ZBINARYDATA) VALUES (\(pk), \(pk), ?)", blob: encodedRecord)
            encodedAsset = "\(pk)"
        } else if let externalEncodedRecord {
            try execute(in: store, "INSERT INTO ANSCKRECORDMETADATAENCODEDRECORDASSET (Z_PK, ZRECORD, ZEXTERNALBINARYDATA) VALUES (\(pk), \(pk), ?)", blob: externalEncodedRecord)
            encodedAsset = "\(pk)"
        }
        if let systemFields {
            try execute(in: store, "INSERT INTO ANSCKRECORDMETADATASYSTEMFIELDSASSET (Z_PK, ZRECORD, ZBINARYDATA) VALUES (\(pk), \(pk), ?)", blob: systemFields)
            systemAsset = "\(pk)"
        }
        try execute(in: store, """
            INSERT INTO ANSCKRECORDMETADATA (Z_PK, ZENTITYID, ZENTITYPK, ZNEEDSUPLOAD, ZNEEDSCLOUDDELETE,
              ZENCODEDRECORDASSET, ZSYSTEMFIELDSASSET, ZRECORDZONE, ZCKRECORDNAME)
            VALUES (\(pk), \(entityID), \(entityPK), \(needsUpload ? 1 : 0), \(needsCloudDelete ? 1 : 0),
              \(encodedAsset), \(systemAsset), 1, '\(name)')
            """)
    }

    static func entityID(_ name: String, in store: URL) throws -> Int64 {
        var id: Int64 = -1
        try SQLiteReadOnly(url: store).query("SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = '\(name)'", operation: "test") { row throws(LegacyStoreError) in
            id = row.int(0) ?? -1
        }
        return id
    }

    static func record(_ name: String, type: String) -> CKRecord {
        CKRecord(recordType: type, recordID: CKRecord.ID(
            recordName: name, zoneID: CKRecordZone.ID(zoneName: MirroringEvidenceTests.zone, ownerName: CKCurrentUserDefaultName)))
    }

    /// The record as the archive's root object, as Core Data on iOS 26 stores it.
    static func rootArchive(_ name: String, type: String, tag: String) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.setClassName("CKRecord", for: TaggedRecord.self)
        archiver.encode(TaggedRecord(record(name, type: type), tag: tag), forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    /// `encodeSystemFields(with:)` form: the fields straight in the coder.
    static func systemFieldsArchive(_ name: String, type: String, tag: String) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        TaggedRecord(record(name, type: type), tag: tag).encode(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func compressed(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .lzfse) as Data
    }

    /// Encodes like a CKRecord whose server change tag (`ETag`) is set; a
    /// client cannot set one on a real CKRecord.
    @objc(LegacyStoreKitTestsTaggedRecord)
    final class TaggedRecord: NSObject, NSSecureCoding {
        static var supportsSecureCoding: Bool { true }
        let record: CKRecord
        let tag: String
        init(_ record: CKRecord, tag: String) {
            self.record = record
            self.tag = tag
        }
        required init?(coder: NSCoder) { nil }
        func encode(with coder: NSCoder) {
            record.encode(with: coder)
            coder.encode(tag as NSString, forKey: "ETag")
        }
    }

    static func execute(in store: URL, _ sql: String, blob: Data? = nil) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw LegacyStoreError.sqlite(code: sqlite3_errcode(db), operation: "testOpen")
        }
        defer { sqlite3_close_v2(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw LegacyStoreError.sqlite(code: sqlite3_errcode(db), operation: "testPrepare")
        }
        defer { sqlite3_finalize(statement) }
        if let blob {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = blob.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(blob.count), transient) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw LegacyStoreError.sqlite(code: sqlite3_errcode(db), operation: "testStep")
        }
    }
}
