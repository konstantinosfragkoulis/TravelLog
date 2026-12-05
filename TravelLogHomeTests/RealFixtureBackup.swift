//
//  RealFixtureBackup.swift
//  TravelLogHomeTests
//
//  The external replay fixture: `TRAVELLOG_REAL_FIXTURE` names a v15 backup
//  (the app's JSON export). It is only read, never written; each replay
//  restores it with `TripDataImporter` into a fresh in-memory store, so
//  nothing derived from it touches the disk. Without the variable every
//  replay skips.
//

import Foundation
import Testing
@testable import TravelLog

enum RealFixtureBackup {
    nonisolated static var url: URL? {
        guard let raw = ProcessInfo.processInfo.environment["TRAVELLOG_REAL_FIXTURE"],
              !raw.isEmpty else { return nil }
        let url = URL(fileURLWithPath: raw)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// A fresh store holding the fixture's rows. The importer's side stores
    /// (alias log, reconciliation queue, Removed Trips, backfill markers) go
    /// to a throwaway suite and directory, removed afterwards.
    static func restore() async throws -> ModelContainer {
        let fixture = try #require(url, "TRAVELLOG_REAL_FIXTURE unset")
        let payload = try TripDataImporter.parse(Data(contentsOf: fixture))
        let container = try TestSupport.makeInMemoryContainer()
        let importer = TripDataImporter(modelContainer: container)
        let suite = "RealFixtureBackup-\(UUID().uuidString)"
        let removedTrips = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: removedTrips)
        }
        await importer.setHomeAliasDefaultsSuiteForTesting(suite)
        await importer.setReconciliationDefaultsSuiteForTesting(suite)
        await importer.setRemovedTripsDirectoryForTesting(removedTrips)
        let outcome = await TripDataImporter.BackfillTestScope.$defaultsSuiteName
            .withValue(suite) {
                await importer.importTrips(from: payload)
            }
        try #require(!outcome.saveFailed, "restoring the fixture backup failed")
        return container
    }
}
