//
//  LegacyStoreKitCoexistenceTests.swift
//  TravelLogTestSupport
//
//  Compiles into all four test bundles. Each hosted bundle must use the
//  app's single copy of LegacyStoreKit (a dynamic framework inside
//  TravelLog.app) and never load a second one, and the package's SwiftData
//  models must work beside the app's own store types in one process.
//

import Foundation
import MachO
import Testing
@testable import TravelLog

struct LegacyStoreKitCoexistenceTests {
    /// Paths of every loaded image that is the package.
    private static func packageImages() -> [String] {
        (0..<_dyld_image_count()).compactMap { index in
            guard let name = _dyld_get_image_name(index) else { return nil }
            let path = String(cString: name)
            return path.hasSuffix("/LegacyStoreKit") || path.hasSuffix("/LegacyStoreKit.dylib") ? path : nil
        }
    }

    @Test func thePackageLoadsOnceAndIsEmbedded() throws {
        // Touch the package through the gateway, so the image is surely in use.
        #expect(try LegacyStoreGateway.stageChanges(from: .v21).isEmpty)
        let images = Self.packageImages()
        #expect(images.count == 1, "LegacyStoreKit loaded \(images.count) times")
        // The app embeds the framework, so an installed app (whose only rpath
        // that exists is @executable_path/Frameworks) loads it from there.
        // A Debug build's rpath lists the build products first, so the loaded
        // copy's location is not asserted.
        let appFrameworks = try #require(Bundle.main.privateFrameworksURL)
        let embedded = appFrameworks.appendingPathComponent("LegacyStoreKit.framework/LegacyStoreKit")
        #expect(FileManager.default.fileExists(atPath: embedded.path), "TravelLog.app/Frameworks embeds LegacyStoreKit")
    }

    @Test func legacyReaderAndAppStoreShareAProcess() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyCoexistence-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("legacy/TravelLog.store")

        // The package's SwiftData Trip, Stay, ... write and read a V17 store.
        let counts = try LegacyStoreGateway.makeSyntheticStore(at: legacy, version: .v17, rowsPerEntity: 3)
        #expect(try LegacyStoreGateway.detectVersion(storeAt: legacy) == .v17)
        let pre = try LegacyStoreGateway.writeManifest(
            storeAt: legacy, version: .v17, to: root.appendingPathComponent("manifest-pre"))
        #expect(pre.entities.map(\.name) == counts.keys.sorted())

        // Meanwhile the app's own Trip and store work as usual.
        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: TestSupport.temporaryStoreURL()))
        let context = ModelContext(container)
        context.insert(Trip(startDate: Date(timeIntervalSinceReferenceDate: 800_000_000)))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<Trip>()) == 1)

        #expect(try LegacyStoreGateway.migrateWorkingCopy(at: legacy) == .v17)
        let post = try LegacyStoreGateway.writeManifest(
            storeAt: legacy, version: .v21, to: root.appendingPathComponent("manifest-post"))
        #expect(post.entity(named: "Trip")?.rowCount == 3)
        #expect(post.entity(named: "TemporaryHome")?.rowCount == 0)
        let reader = try LegacyStoreGateway.manifestRows(
            in: root.appendingPathComponent("manifest-post"), entity: #require(post.entity(named: "Stay")))
        var stays = 0
        while let row = try reader.next() {
            stays += 1
            #expect(row.values["timeZoneIdentifier"] != nil)
            #expect(row.values["temporaryHomeRevision"] == .null)
        }
        #expect(stays == 3)
        #expect(try LegacyStoreGateway.mirroringEvidence(
            storeAt: legacy, to: root.appendingPathComponent("evidence")) == .noMirroringTables)
        #expect(try context.fetchCount(FetchDescriptor<Trip>()) == 1)
    }

    @Test func failuresCrossTheGatewayIntact() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).store")
        #expect(throws: LegacyStoreGateway.Failure.storeMissing) {
            try LegacyStoreGateway.detectVersion(storeAt: missing)
        }
        #expect(LegacyStoreGateway.Failure.io(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError).isRetryable)
        #expect(!LegacyStoreGateway.Failure.unknownSchema.isRetryable)
        #expect(!LegacyStoreGateway.Failure.contractMismatch.isRetryable)
        let changes = try LegacyStoreGateway.stageChanges(from: .v20)
        #expect(changes.contains(.attributeAdded(entity: "TemporaryHome", attribute: "coverageRevision", type: .int64, defaultValue: .value(.int(0)))))
    }
}
