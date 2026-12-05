//
//  FixtureTests.swift
//  LegacyStoreKitTests
//
//  Stores written by the released builds themselves (WP0): the bundled small
//  ones always run, WP0's full set when TRAVELLOG_LEGACY_FIXTURES names its
//  `fixtures/out`. A store from release 1.3 (V14) onward runs the whole
//  pipeline on a copy; an older one (1.0-1.2) must be refused untouched.
//

import Foundation
import Testing
@testable import LegacyStoreKit

@Suite(.enabled(if: TestSupport.hasFixtures, "No bundled fixtures and TRAVELLOG_LEGACY_FIXTURES unset"))
struct FixtureTests {
    struct Metadata: Decodable {
        var schema: String
        var auxiliaryTables: [String: Int]?
    }

    struct Counts: Decodable {
        var rawZTableCounts: [String: Int]
    }

    /// Discovery is tolerant, so this pins what it must find: every bundled
    /// fixture, and an explicitly configured root that is readable and holds
    /// only whole fixtures.
    @Test func fixtureSourcesAreComplete() throws {
        let bundledRoot = try #require(TestSupport.bundledFixtureRoot)
        let bundled = try FileManager.default.contentsOfDirectory(
            at: bundledRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        #expect(Set(bundled.filter(TestSupport.isCompleteFixture).map(\.lastPathComponent)) == TestSupport.bundledFixtureNames)
        if let external = TestSupport.externalFixtureRoot {
            let children = try FileManager.default.contentsOfDirectory(
                at: external, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            let directories = try children.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            #expect(!directories.isEmpty, "TRAVELLOG_LEGACY_FIXTURES has no fixtures")
            for directory in directories {
                #expect(TestSupport.isCompleteFixture(directory), "Incomplete fixture \(directory.lastPathComponent)")
            }
        }
        let names = Set(TestSupport.fixtureDirectories.map(\.lastPathComponent))
        #expect(names.isSuperset(of: TestSupport.bundledFixtureNames))
    }

    @Test(arguments: TestSupport.fixtureDirectories)
    func fixture(directory: URL) throws {
        let root = try TestSupport.temporaryDirectory("fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: directory.appendingPathComponent("metadata.json")))
        let counts = try JSONDecoder().decode(Counts.self, from: Data(contentsOf: directory.appendingPathComponent("counts.json")))
        let store = try TestSupport.extractFixture(directory, into: root.appendingPathComponent("fixture"))
        let fixtureDigests = try TestSupport.dataDigests(of: store)
        let schemaNumber = try #require(Int(metadata.schema.dropFirst()), "schema \(metadata.schema)")

        guard let version = LegacySchemaVersion(rawValue: schemaNumber) else {
            // Releases 1.0-1.2: unsupported, refused before anything is read.
            #expect(schemaNumber < LegacySchemaVersion.allCases[0].rawValue)
            #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.detectVersion(storeAt: store) }
            #expect(try LegacyStoreReader.mirroringEvidence(storeAt: store, to: root.appendingPathComponent("evidence"))
                == .unreadable(reason: "unknownSchema"))
            #expect(throws: LegacyStoreError.unknownSchema) { try LegacyStoreReader.migrateWorkingCopy(at: store) }
            #expect(try TestSupport.dataDigests(of: store) == fixtureDigests, "A refused store keeps its bytes")
            return
        }

        let run = try PipelineRun(store: store, workDirectory: root.appendingPathComponent("work"))
        #expect(run.detected == version)
        #expect(try TestSupport.dataDigests(of: store) == fixtureDigests, "The fixture must keep its bytes")
        try StageCheck.verify(pre: run.preDirectory, post: run.postDirectory, from: run.detected)

        for (entity, count) in counts.rawZTableCounts {
            #expect(run.pre.entity(named: entity)?.rowCount == count, "\(entity) pre count")
            #expect(run.post.entity(named: entity)?.rowCount == count, "\(entity) post count")
        }
        #expect(run.pre.entities.allSatisfy { counts.rawZTableCounts[$0.name] == $0.rowCount },
                "Every entity of the store is counted")

        switch metadata.auxiliaryTables?["ANSCKRECORDMETADATA"] {
        case nil:
            #expect(run.evidence == .noMirroringTables)
        case 0?:
            #expect(run.evidence == .noRecordMetadata(entityRowCount: counts.rawZTableCounts.values.reduce(0, +)))
        case let records?:
            guard case .records(let count) = run.evidence else {
                Issue.record("A mirrored fixture must yield records, got \(run.evidence)")
                return
            }
            #expect(count == records)
            let evidence = try LegacyStoreReader.evidenceRecords(
                at: root.appendingPathComponent("work").appendingPathComponent(LegacyMirrorEvidenceRecord.fileName))
            #expect(evidence.count == count)
            #expect(evidence.allSatisfy { $0.changeTag != nil }, "Every mirrored record decodes a change tag")
        }
    }
}
