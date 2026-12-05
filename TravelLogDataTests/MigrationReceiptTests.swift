//
//  MigrationReceiptTests.swift
//  TravelLogDataTests
//
//  The update report: it never carries names, coordinates, record names or
//  ids other than its own run, its file round-trips and is only ever changed
//  in place, Settings offers it only once one exists, the legacy notices
//  persist until dismissed, and every update string is translated.
//

import Foundation
import Testing
@testable import TravelLog

@Suite("Migration receipt")
struct MigrationReceiptTests {

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "MigrationReceiptTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// A receipt with every field set, fed hostile values wherever text goes in.
    private static func hostileReceipt(runID: UUID) -> MigrationReceipt {
        var receipt = MigrationReceipt(runID: runID, deviceClass: .phone)
        receipt.outcome = .failed
        receipt.attempts = 3
        receipt.source = .init(kind: .appGroup, schemaVersion: 21,
                               size: .init(bytes: 48_000_000), freeSpace: .init(bytes: 9_000_000_000))
        receipt.recordPhase(.copy, seconds: 1.25)
        receipt.recordPhase(.copy, seconds: 0.5)
        receipt.recordPhase(.verify, seconds: .nan)
        receipt.recordInterruption(at: .migrateCopy)
        receipt.recordCounts(["Trip": 34, "trip": 2, "Stay": 1908, "Lisbon": 3, "Alice Example": 1], at: .postManifest)
        receipt.recordCounts(["location_ping": 6714], at: .staged)
        receipt.recordArchived(5, reason: .duplicateUUID)
        receipt.recordArchived(2, reason: .unselectedTitleVariant)
        receipt.recordDuplicates(2, entity: "TripTitleVariant")
        receipt.recordDuplicates(4, entity: "Weekend in Lisbon")
        receipt.recordMismatch(entity: "Trip", column: "customName")
        receipt.recordMismatch(entity: "stay", column: "centroidLatitude")
        receipt.recordMismatch(entity: "Trip", column: "Port Elara")
        receipt.recordMismatch(entity: "44.3,12.9", column: "x")
        let error = NSError(
            domain: "alice@example.com 44.312 Lisbon", code: 7,
            userInfo: [NSLocalizedDescriptionKey: "Trip to Lisbon at 44.3123, 12.9456"])
        receipt.recordError(error, phase: .verify, kind: .deterministic, reason: .verifyMismatch)
        receipt.sync = .init(status: .needsConfirmation, ownership: .sampledNoMatch, handoff: .coverageGap,
                             coverageGapCount: 1, hydrationRounds: 2, monitor: .changesSeen)
        receipt.inbox = .init(committed: 12, rejected: 1, retryRequired: 2)
        receipt.downgradeDetected = true
        return receipt
    }

    /// Every string in a JSON document, keys included.
    private static func strings(in json: Any) -> [String] {
        switch json {
        case let object as [String: Any]:
            return object.flatMap { [$0.key] + strings(in: $0.value) }
        case let array as [Any]:
            return array.flatMap { strings(in: $0) }
        case let string as String:
            return [string]
        default:
            return []
        }
    }

    @Test("the report holds no names, coordinates, record names or ids beyond its run")
    func reportIsRedacted() throws {
        let runID = UUID()
        let receipt = Self.hostileReceipt(runID: runID)
        let data = try receipt.reportData()
        let text = String(decoding: data, as: UTF8.self)

        for leaked in ["Lisbon", "Alice", "Port Elara", "alice", "@", "44.3", "12.9", "Weekend", "CD_"] {
            #expect(!text.contains(leaked), "\(leaked) leaked into the report")
        }
        let uuids = text.matches(of: /[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/)
            .map { String($0.output) }
        #expect(uuids == [runID.uuidString])

        // Every string is a schema name, a closed-vocabulary token, a bucket,
        // the build or OS version, or the run id: short and sentence-free.
        let json = try JSONSerialization.jsonObject(with: data)
        for string in Self.strings(in: json) where string != runID.uuidString {
            #expect(string.wholeMatch(of: /[A-Za-z0-9_.()<>=\- ]{0,64}/) != nil, "unexpected text \(string)")
        }

        let decoded = try JSONDecoder().decode(MigrationReceipt.self, from: data)
        #expect(decoded.entityCounts[.postManifest] == ["Trip": 36, "Stay": 1908, "other": 4])
        #expect(decoded.entityCounts[.staged] == ["LocationPing": 6714])
        #expect(decoded.duplicatesByEntity == ["TripTitleVariant": 2, "other": 4])
        #expect(decoded.mismatchedColumns == ["Stay.centroid_latitude", "Trip.custom_name", "Trip.other", "other.other"])
        #expect(decoded.lastError == .init(domain: "other", code: 7, phase: .verify, kind: .deterministic, reason: .verifyMismatch))
        #expect(decoded.phaseMilliseconds == [.copy: 1750])
        #expect(decoded.interruptions == [.migrateCopy: 1])
        #expect(decoded.archivedByReason == [.duplicateUUID: 5, .unselectedTitleVariant: 2])
        #expect(decoded.source?.size == .from10MB && decoded.source?.freeSpace == .from1GB)
        #expect(decoded == receipt.sanitized())
    }

    @Test("system domains and the app's own error types survive; anything else reads other")
    func errorDomains() {
        func recordedDomain(_ error: any Error) -> String? {
            var receipt = MigrationReceipt(runID: UUID(), deviceClass: .phone)
            receipt.recordError(error, phase: nil, kind: .retryable, reason: nil)
            return receipt.lastError?.domain
        }
        #expect(recordedDomain(CocoaError(.fileWriteOutOfSpace)) == NSCocoaErrorDomain)
        #expect(recordedDomain(StoreError.notActive) == String(reflecting: StoreError.self))
        #expect(String(reflecting: StoreError.self).hasPrefix("TravelLog."))
        // A made-up domain shaped like an app type is not that error's type.
        #expect(recordedDomain(NSError(domain: "TravelLog.Alice_Example", code: 1)) == "other")
        #expect(recordedDomain(NSError(domain: "Lisbon", code: 1)) == "other")

        #expect(MigrationReceipt.sanitizedDomain("CKErrorDomain") == "CKErrorDomain")
        #expect(MigrationReceipt.sanitizedDomain("TravelLog.StoreError") == "TravelLog.StoreError")
        #expect(MigrationReceipt.sanitizedDomain("TravelLog.Trip to Lisbon") == "other")
        #expect(MigrationReceipt.sanitizedDomain("TravelLog.Alice_Example.44.3123.12.9456") == "other")
    }

    @Test("a decoded receipt keeps only version-shaped build and OS values")
    func decodedVersions() throws {
        let runID = UUID()
        let receipt = MigrationReceipt(runID: runID, deviceClass: .phone)
        var json = try #require(JSONSerialization.jsonObject(with: try receipt.reportData()) as? [String: Any])
        json["build"] = "Alice 44.3123 (12.9456)"
        json["os"] = "Lisbon"
        let hostile = try JSONDecoder().decode(
            MigrationReceipt.self, from: try JSONSerialization.data(withJSONObject: json))
        let report = String(decoding: try hostile.reportData(), as: UTF8.self)
        #expect(!report.contains("Alice") && !report.contains("Lisbon") && !report.contains("44.3"))
    }

    @Test("mismatches name real columns, are unique and sorted, and stop at the cap")
    func mismatchCap() {
        var receipt = MigrationReceipt(runID: UUID(), deviceClass: .pad)
        receipt.recordMismatch(entity: "Trip", column: "end_date")
        receipt.recordMismatch(entity: "Trip", column: "endDate")
        receipt.recordMismatch(entity: "Stay", column: "temporaryHomeID")
        receipt.recordMismatch(entity: "Stay", column: "pingIDsString")
        receipt.recordMismatch(entity: "Entity1", column: "column1")
        #expect(receipt.mismatchedColumns == ["Stay.ping_ids_string", "Stay.temporary_home_id", "Trip.end_date", "other.other"])

        func columns<M: PersistentModel>(_ type: M.Type) -> [String] {
            M.table.columns.map { "\(M.entityName).\($0.name)" }
        }
        let all = StoreModelTypes.all.flatMap { columns($0) }
        #expect(all.count > MigrationReceipt.mismatchLimit + 10)
        for entry in all {
            let parts = entry.split(separator: ".").map(String.init)
            receipt.recordMismatch(entity: parts[0], column: parts[1])
        }
        #expect(receipt.mismatchedColumns.count == MigrationReceipt.mismatchLimit)
        #expect(receipt.mismatchedColumns == receipt.mismatchedColumns.sorted())
    }

    @Test("sizes fall into decade buckets")
    func sizeBuckets() {
        #expect(MigrationReceipt.SizeBucket(bytes: 0) == .under1MB)
        #expect(MigrationReceipt.SizeBucket(bytes: 999_999) == .under1MB)
        #expect(MigrationReceipt.SizeBucket(bytes: 1_000_000) == .from1MB)
        #expect(MigrationReceipt.SizeBucket(bytes: 99_999_999) == .from10MB)
        #expect(MigrationReceipt.SizeBucket(bytes: 100_000_000) == .from100MB)
        #expect(MigrationReceipt.SizeBucket(bytes: 9_999_999_999) == .from1GB)
        #expect(MigrationReceipt.SizeBucket(bytes: 10_000_000_000) == .from10GB)
    }

    @Test("the receipt round-trips through its file and changes only in place")
    func storeRoundTrip() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MigrationReceiptStore(directory: directory)

        #expect(store.load() == nil)
        #expect(try store.update { $0.attempts += 1 } == false)
        #expect(!FileManager.default.fileExists(atPath: store.receiptURL.path(percentEncoded: false)))

        let receipt = Self.hostileReceipt(runID: UUID())
        try store.save(receipt)
        #expect(store.load() == receipt.sanitized())

        #expect(try store.update { $0.outcome = .active; $0.verified = true })
        let updated = try #require(store.load())
        #expect(updated.outcome == .active && updated.verified && updated.attempts == 3)

        try Data("{ not json".utf8).write(to: store.receiptURL)
        #expect(store.load() == nil)
        #expect(store.artifacts() == nil)
    }

    @Test("Settings offers nothing without a receipt, and the backup only while it exists")
    func settingsArtifacts() throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MigrationReceiptStore(directory: directory)
        #expect(store.artifacts() == nil)

        let runID = UUID()
        try store.save(MigrationReceipt(runID: runID, deviceClass: .phone))
        let reportOnly = try #require(store.artifacts())
        #expect(reportOnly.report.receipt.runID == runID)
        #expect(reportOnly.preUpdateBackupURL == nil)

        let backup = store.preUpdateBackupURL(for: runID)
        #expect(backup.lastPathComponent == "TravelLog-pre-update.travellogbackup")
        #expect(backup.deletingLastPathComponent() == store.runDirectory(for: runID))
        try FileManager.default.createDirectory(at: store.runDirectory(for: runID), withIntermediateDirectories: true)
        try Data("backup".utf8).write(to: backup)
        #expect(store.artifacts()?.preUpdateBackupURL == backup)

        // Delete All Data removes the run folder; the receipt stays.
        try FileManager.default.removeItem(at: directory.appending(path: "runs"))
        #expect(store.artifacts()?.preUpdateBackupURL == nil)
        #expect(store.artifacts()?.report.receipt.runID == runID)
    }
}

@MainActor
@Suite("Legacy notices")
struct LegacyNoticeCenterTests {

    private static func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suite = "LegacyNoticeCenterTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test("a raised notice shows until dismissed and returns only for a new occurrence")
    func raiseAndDismiss() {
        Self.withDefaults { defaults in
            let center = LegacyNoticeCenter(defaults: defaults)
            #expect(center.current == nil)
            center.raise(.oldAppActivity, occurrence: "a")
            #expect(center.current == .oldAppActivity)
            center.dismiss(.oldAppActivity)
            #expect(center.current == nil)
            center.raise(.oldAppActivity, occurrence: "a")
            #expect(center.current == nil)
            center.raise(.oldAppActivity, occurrence: "b")
            #expect(center.current == .oldAppActivity)
            center.withdraw(.oldAppActivity)
            #expect(center.current == nil)
        }
    }

    @Test("the old-app warning comes first; the one-time notice stays dismissed")
    func priorityAndOnce() {
        Self.withDefaults { defaults in
            let center = LegacyNoticeCenter(defaults: defaults)
            center.raise(.otherDevices)
            center.raise(.oldAppActivity, occurrence: "1")
            #expect(center.current == .oldAppActivity)
            center.dismiss(.oldAppActivity)
            #expect(center.current == .otherDevices)
            center.dismiss(.otherDevices)
            center.raise(.otherDevices)
            #expect(center.current == nil)
        }
    }

    @Test("notices and dismissals survive a relaunch")
    func persistence() {
        Self.withDefaults { defaults in
            let first = LegacyNoticeCenter(defaults: defaults)
            first.raise(.otherDevices)
            first.raise(.oldAppActivity, occurrence: "x")
            first.dismiss(.oldAppActivity)
            let relaunched = LegacyNoticeCenter(defaults: defaults)
            #expect(relaunched.current == .otherDevices)
            relaunched.raise(.oldAppActivity, occurrence: "x")
            #expect(relaunched.current == .otherDevices)
        }
    }
}

@Suite("Update strings")
struct MigrationTextTests {

    /// The keys the migration screens, banners, Settings and intents use (plan 1.14).
    static let keys = [
        "migration.progress.title", "migration.progress.detail",
        "migration.probing.title", "migration.probing.detail", "migration.probing.continue",
        "migration.space.title", "migration.space.message",
        "migration.failed.title", "migration.failed.message",
        "migration.action.retry", "migration.action.send-report", "migration.action.save-backup",
        "migration.action.continue-without",
        "migration.continue-without.confirm.title", "migration.continue-without.confirm.message",
        "migration.continue-without.confirm.button",
        "migration.store-mismatch.message",
        "migration.done.other-devices.title", "migration.done.other-devices.message",
        "sync.old-app-warning.title", "sync.old-app-warning.message",
        "settings.update.section", "settings.update-report.row", "settings.update-report.footer",
        "settings.pre-update-backup.row",
        "app-intent.data-updating",
        "migration.guard.title", "migration.guard.message",
    ]

    @Test("every update string is translated in every language")
    func translated() throws {
        let languages = Bundle.main.localizations.filter { $0 != "Base" }
        #expect(languages.count >= 18)
        for language in languages {
            let folder = try #require(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language)")
            let bundle = try #require(Bundle(path: folder))
            for key in Self.keys {
                let value = bundle.localizedString(forKey: key, value: "\u{1}", table: "Localizable")
                #expect(value != "\u{1}" && value != key && !value.isEmpty, "\(key) in \(language)")
                #expect(!value.contains("—") && !value.contains("–"), "\(key) in \(language) has a dash")
            }
        }
    }

    @Test("the space message names the space needed")
    func spaceMessage() {
        #expect(MigrationText.spaceMessage(needed: "1.2 GB").contains("1.2 GB"))
        #expect(!MigrationText.failedTitle.isEmpty)
    }
}
