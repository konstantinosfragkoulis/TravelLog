//
//  ReaderPipelineTests.swift
//  LegacyStoreKitTests
//
//  detect -> pre-manifest -> evidence -> migrate -> post-manifest on a
//  synthetic store at every released version, with the stage changes
//  accounting for every difference between the two manifests.
//

import CoreData
import Foundation
import SQLite3
import SwiftData
import Testing
@testable import LegacyStoreKit

struct ReaderPipelineTests {
    @Test(arguments: LegacySchemaVersion.allCases)
    func pipelineOnSyntheticStore(version: LegacySchemaVersion) throws {
        let root = try TestSupport.temporaryDirectory("pipeline\(version.rawValue)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/TravelLog.store")
        let counts = try SyntheticLegacyStore.make(at: source, version: version)
        let sourceDigests = try TestSupport.dataDigests(of: source)

        let result = try PipelineRun(store: source, workDirectory: root.appendingPathComponent("run"))

        #expect(result.detected == version)
        #expect(result.migratedFrom == version)
        #expect(result.evidence == .noMirroringTables)
        #expect(try TestSupport.dataDigests(of: source) == sourceDigests, "The source family must keep its bytes")

        // Pre-manifest: every entity of the version, counts as generated.
        #expect(result.pre.schemaVersion == version)
        #expect(result.pre.entities.map(\.name) == counts.keys.sorted())
        for entity in result.pre.entities {
            #expect(entity.rowCount == counts[entity.name])
            #expect(entity.rawCount == entity.rowCount)
        }
        // Post-manifest: V21, same rows, plus empty entities the stages add.
        #expect(result.post.schemaVersion == .v21)
        for entity in result.post.entities {
            #expect(entity.rawCount == entity.rowCount)
            #expect(entity.rowCount == (counts[entity.name] ?? 0))
        }
        try StageCheck.verify(pre: result.preDirectory, post: result.postDirectory, from: version)
    }

    @Test func readOnlyCallsAreIdempotentAndByteStable() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v16, rowsPerEntity: 6)
        let before = try TestSupport.dataDigests(of: store)

        let first = root.appendingPathComponent("m1")
        let second = root.appendingPathComponent("m2")
        let a = try LegacyStoreReader.writeManifest(storeAt: store, version: .v16, to: first)
        let b = try LegacyStoreReader.writeManifest(storeAt: store, version: .v16, to: second)
        #expect(a == b)
        #expect(try TestSupport.tree(first) == TestSupport.tree(second))
        #expect(try LegacyStoreReader.detectVersion(storeAt: store) == .v16)
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e")) == .noMirroringTables)
        #expect(try TestSupport.dataDigests(of: store) == before)
        #expect(try LegacyStoreReader.manifestSummary(in: first) == a)

        // Never overwrites, and leaves no partial output behind.
        #expect(throws: LegacyStoreError.destinationExists) {
            try LegacyStoreReader.writeManifest(storeAt: store, version: .v16, to: first)
        }
        #expect(throws: LegacyStoreError.versionMismatch(expected: .v21, found: .v16)) {
            try LegacyStoreReader.writeManifest(storeAt: store, version: .v21, to: root.appendingPathComponent("m3"))
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("partial") }
        #expect(leftovers.isEmpty)
    }

    /// A copy taken from a running app often has committed rows only in the
    /// -wal. The reader must see them and leave main and -wal untouched.
    @Test func uncheckpointedWALIsReadAndKept() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: original, version: .v21, rowsPerEntity: 3)
        let store = try WALWriter.copyWithWAL(
            of: original, to: root.appendingPathComponent("live"),
            after: "UPDATE ZTRIP SET ZCUSTOMNAME = 'Only in the WAL' WHERE Z_PK = 1")
        let walSize = try FileManager.default.attributesOfItem(atPath: store.path + "-wal")[.size] as? Int ?? 0
        #expect(walSize > 0)
        let before = try TestSupport.dataDigests(of: store)
        #expect(before["-wal"] != nil)

        let directory = root.appendingPathComponent("m")
        let summary = try LegacyStoreReader.writeManifest(storeAt: store, version: .v21, to: directory)
        let trips = try TestSupport.rows(in: directory, entity: #require(summary.entity(named: "Trip")))
        #expect(trips.first { $0.pk == 1 }?.values["customName"] == .string("Only in the WAL"))
        #expect(try LegacyStoreReader.detectVersion(storeAt: store) == .v21)
        _ = try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e"))
        #expect(try TestSupport.dataDigests(of: store) == before)

        // The migrated copy keeps the row too.
        let copy = try TestSupport.copyFamily(store, to: root.appendingPathComponent("copy"))
        _ = try LegacyStoreReader.migrateWorkingCopy(at: copy)
        let post = root.appendingPathComponent("post")
        let postSummary = try LegacyStoreReader.writeManifest(storeAt: copy, version: .v21, to: post)
        let postTrips = try TestSupport.rows(in: post, entity: #require(postSummary.entity(named: "Trip")))
        #expect(postTrips.first { $0.pk == 1 }?.values["customName"] == .string("Only in the WAL"))
    }

    @Test func migratingAV21CopyAgainChangesNoRow() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v14)
        #expect(try LegacyStoreReader.migrateWorkingCopy(at: store) == .v14)
        let once = root.appendingPathComponent("once")
        _ = try LegacyStoreReader.writeManifest(storeAt: store, version: .v21, to: once)
        #expect(try LegacyStoreReader.migrateWorkingCopy(at: store) == .v21)
        let twice = root.appendingPathComponent("twice")
        _ = try LegacyStoreReader.writeManifest(storeAt: store, version: .v21, to: twice)
        #expect(try TestSupport.tree(once) == TestSupport.tree(twice))
    }

    @Test func rowsCarryTypedValuesAndReferences() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v21, rowsPerEntity: 8)
        let directory = root.appendingPathComponent("m")
        let summary = try LegacyStoreReader.writeManifest(storeAt: store, version: .v21, to: directory)

        let trips = try TestSupport.rows(in: directory, entity: #require(summary.entity(named: "Trip")))
        let tripIDs = Dictionary(uniqueKeysWithValues: trips.map { ($0.pk, $0.values["id"]) })
        let stayEntity = try #require(summary.entity(named: "Stay"))
        #expect(stayEntity.attributes.map(\.name).contains("temporaryHomeRevision"))
        #expect(stayEntity.relationships.map(\.name) == ["trip"])
        let stays = try TestSupport.rows(in: directory, entity: stayEntity)
        #expect(stays.map(\.pk) == stays.map(\.pk).sorted())
        var tripless = 0
        for stay in stays {
            // Every attribute and the to-one relationship is a key on every row.
            #expect(Set(stay.values.keys) == Set(stayEntity.attributes.map(\.name) + ["trip"]))
            switch stay.values["trip"] {
            case .reference(let pk, let id)?:
                #expect(tripIDs[pk].flatMap { $0 } == id.map(LegacyValue.uuid))
            case .null?:
                tripless += 1
            default:
                Issue.record("trip must be a reference or null")
            }
            if case .date = stay.values["startTime"] {} else { Issue.record("startTime must be a date") }
            if case .double = stay.values["centroidLatitude"] {} else { Issue.record("latitude must be a double") }
            if case .int = stay.values["durationMinutes"] {} else { Issue.record("duration must be an int") }
            if case .bool = stay.values["isAirport"] {} else { Issue.record("isAirport must be a bool") }
        }
        #expect(tripless == 2)
        let trip = try #require(summary.entity(named: "Trip"))
        #expect(trip.relationships.map(\.name) == ["localizedTitles", "stays"])
        #expect(trip.relationships.allSatisfy { $0.isToMany })
        let firstTripKeys = try #require(trips.first).values.keys
        #expect(!firstTripKeys.contains("stays"))
    }

    /// Releases 1.0-1.2 wrote V9, V10 and V13. Those stores are refused
    /// before anything reads or migrates them, and keep their bytes.
    @Test(arguments: ["V9", "V10", "V13"])
    func storesFromBeforeRelease13AreRefused(schema: String) throws {
        let root = try TestSupport.temporaryDirectory("refused\(schema)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v14, rowsPerEntity: 2)
        let golden = try #require(TestSupport.goldens()[schema])
        let hashes = golden.compactMapValues { Data(base64Encoded: $0) }
        #expect(hashes.count == golden.count)
        #expect(LegacySchemas.version(matching: hashes) == nil)
        var metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: store)
        metadata[NSStoreModelVersionHashesKey] = hashes
        try NSPersistentStoreCoordinator.setMetadata(metadata, forPersistentStoreOfType: NSSQLiteStoreType, at: store, options: nil)
        let digests = try TestSupport.dataDigests(of: store)

        #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.detectVersion(storeAt: store) }
        #expect(throws: LegacyStoreError.unknownSchema) {
            try LegacyStoreReader.writeManifest(storeAt: store, version: .v14, to: root.appendingPathComponent("m"))
        }
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("e"))
            == .unreadable(reason: "unknownSchema"))
        #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.migrateWorkingCopy(at: store) }
        #expect(try TestSupport.dataDigests(of: store) == digests)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("m").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("e").path))
    }

    @Test func detectReportsMissingCorruptAndUnknownStores() throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: LegacyStoreError.storeMissing) {
            try LegacyStoreReader.detectVersion(storeAt: root.appendingPathComponent("none.store"))
        }
        let garbage = root.appendingPathComponent("garbage.store")
        try Data("not a database".utf8).write(to: garbage)
        #expect {
            try LegacyStoreReader.detectVersion(storeAt: garbage)
        } throws: { error in
            if case .unreadableMetadata = error as? LegacyStoreError { return true }
            return false
        }

        // A Core Data store of some other model: readable, but no version.
        let foreign = root.appendingPathComponent("foreign.store")
        let model = NSManagedObjectModel()
        let entity = NSEntityDescription()
        entity.name = "Trip"
        let attribute = NSAttributeDescription()
        attribute.name = "name"
        attribute.attributeType = .stringAttributeType
        entity.properties = [attribute]
        model.entities = [entity]
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(type: .sqlite, at: foreign)
        try coordinator.remove(store)
        #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.detectVersion(storeAt: foreign) }
        #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.migrateWorkingCopy(at: foreign) }
        #expect(try LegacyStoreReader.mirroringEvidence(storeAt: foreign, to: root.appendingPathComponent("e"))
            == .unreadable(reason: "unknownSchema"))
    }

    @Test func workingCopyOpensWithCloudKitOff() throws {
        let schema = Schema(versionedSchema: TravelLogSchemaV21.self)
        let url = URL(fileURLWithPath: "/tmp/never-created.store")
        let configuration = WorkingCopyMigration.configuration(url: url, schema: schema)
        let none = String(describing: ModelConfiguration.CloudKitDatabase.none)
        #expect(String(describing: configuration.cloudKitDatabase) == none)
        #expect(String(describing: ModelConfiguration.CloudKitDatabase.automatic) != none)
        #expect(String(describing: ModelConfiguration.CloudKitDatabase.private("iCloud.example")) != none)
        #expect(configuration.cloudKitContainerIdentifier == nil)
        #expect(configuration.url == url)
        #expect(configuration.allowsSave)

        // And no mirroring tables appear on a migrated copy.
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appendingPathComponent("s/TravelLog.store")
        try SyntheticLegacyStore.make(at: store, version: .v20)
        _ = try LegacyStoreReader.migrateWorkingCopy(at: store)
        #expect(try !SQLiteReadOnly(url: store).tableNames().contains { $0.hasPrefix("ANSCK") })
    }
}

/// One pass of the pipeline the app's migration run performs.
struct PipelineRun {
    var detected: LegacySchemaVersion
    var migratedFrom: LegacySchemaVersion
    var evidence: LegacyMirroringEvidence
    var pre: LegacyManifestSummary
    var post: LegacyManifestSummary
    var preDirectory: URL
    var postDirectory: URL

    /// Copies `store` into `workDirectory/source`, then runs every step on the copy.
    init(store: URL, workDirectory: URL) throws {
        let copy = try TestSupport.copyFamily(store, to: workDirectory.appendingPathComponent("source"))
        detected = try LegacyStoreReader.detectVersion(storeAt: copy)
        preDirectory = workDirectory.appendingPathComponent("manifest-pre")
        postDirectory = workDirectory.appendingPathComponent("manifest-post")
        let copyDigests = try TestSupport.dataDigests(of: copy)
        pre = try LegacyStoreReader.writeManifest(storeAt: copy, version: detected, to: preDirectory)
        evidence = try LegacyStoreReader.mirroringEvidence(
            storeAt: copy, to: workDirectory.appendingPathComponent(LegacyMirrorEvidenceRecord.fileName))
        guard try TestSupport.dataDigests(of: copy) == copyDigests else {
            throw PipelineFailure.readerChangedTheCopy
        }
        migratedFrom = try LegacyStoreReader.migrateWorkingCopy(at: copy)
        post = try LegacyStoreReader.writeManifest(storeAt: copy, version: .v21, to: postDirectory)
    }

    enum PipelineFailure: Error { case readerChangedTheCopy }
}

/// A minimal pre/post comparison (WP4's stage verifier is the real one):
/// rows matched by `_pk`, shared attributes bit-equal, added attributes at
/// their declared default, nothing else different.
enum StageCheck {
    static func verify(pre: URL, post: URL, from version: LegacySchemaVersion) throws {
        let preSummary = try LegacyStoreReader.manifestSummary(in: pre)
        let postSummary = try LegacyStoreReader.manifestSummary(in: post)
        let changes = LegacyStoreReader.stageChanges(from: version)
        var added: [String: [String: LegacyDefault]] = [:]
        var addedEntities = Set<String>()
        for change in changes {
            switch change {
            case .attributeAdded(let entity, let attribute, _, let defaultValue):
                added[entity, default: [:]][attribute] = defaultValue
            case .entityAdded(let entity):
                addedEntities.insert(entity)
            case .relationshipAdded:
                break
            default:
                Issue.record("Unexpected stage change \(change)")
            }
        }
        #expect(Set(postSummary.entities.map(\.name)) == Set(preSummary.entities.map(\.name)).union(addedEntities))
        for postEntity in postSummary.entities {
            guard let preEntity = preSummary.entity(named: postEntity.name) else {
                #expect(postEntity.rowCount == 0, "An entity a stage adds starts empty")
                continue
            }
            let before = try TestSupport.rows(in: pre, entity: preEntity)
            let after = try TestSupport.rows(in: post, entity: postEntity)
            #expect(before.map(\.pk) == after.map(\.pk), "\(postEntity.name): rows matched by _pk")
            var uniform: [String: Set<LegacyValue>] = [:]
            let expectedKeys = Set(postEntity.attributes.map(\.name))
                .union(postEntity.relationships.filter { !$0.isToMany }.map(\.name))
            for (old, new) in zip(before, after) {
                #expect(Set(new.values.keys) == expectedKeys, "\(postEntity.name) row \(new.pk): every attribute and to-one is a key")
                for (key, value) in new.values {
                    if let defaultValue = added[postEntity.name]?[key] {
                        switch defaultValue {
                        case .value(let expected): #expect(value == expected, "\(postEntity.name).\(key) default")
                        case .uniformUnspecified: uniform[key, default: []].insert(value)
                        }
                    } else {
                        #expect(old.values[key] == value, "\(postEntity.name).\(key) must be bit-equal")
                    }
                }
                #expect(Set(old.values.keys).isSubset(of: Set(new.values.keys)))
            }
            for (key, values) in uniform {
                #expect(values.count == 1, "\(postEntity.name).\(key): one shared migrated value")
            }
        }
    }
}

/// Commits a write that stays in the -wal, the way a live app's family looks
/// when copied: a second connection stays open while the writer closes, so
/// no close-time checkpoint runs, and the family is copied before it closes.
enum WALWriter {
    static func copyWithWAL(of store: URL, to directory: URL, after sql: String) throws -> URL {
        var holder: OpaquePointer?
        var writer: OpaquePointer?
        defer { sqlite3_close_v2(holder) }
        guard sqlite3_open_v2(store.path, &holder, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(holder, "PRAGMA wal_autocheckpoint = 0; SELECT COUNT(*) FROM ZTRIP", nil, nil, nil) == SQLITE_OK,
              sqlite3_open_v2(store.path, &writer, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(writer, "PRAGMA wal_autocheckpoint = 0; \(sql)", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(writer)
            throw LegacyStoreError.sqlite(code: sqlite3_errcode(writer ?? holder), operation: "walWrite")
        }
        sqlite3_close_v2(writer)
        return try TestSupport.copyFamily(store, to: directory)
    }
}
