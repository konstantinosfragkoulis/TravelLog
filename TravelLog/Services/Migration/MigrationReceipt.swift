//
//  MigrationReceipt.swift
//  TravelLog
//
//  The update report: what the move from the SwiftData store to the SQLite
//  store did on this device, kept as versioned JSON in
//  `Application Support/LegacyMigration/receipt.json` and shared from Settings
//  and the migration failure screen. It holds closed vocabularies, numbers and
//  flags only: no names, coordinates, record names, hashes, data ids or account
//  identifiers. The one identifier is `runID`, a random per-run UUID the
//  migration itself makes. Entity and column names are kept only when the
//  store schema knows them, so a value can never smuggle user text into the
//  report. Delete All Data's retirement removes it together with the run
//  folder (and with it the pre-update backup).
//

import CoreTransferable
import Foundation
import UIKit
import UniformTypeIdentifiers
import os

nonisolated struct MigrationReceipt: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = MigrationReceipt.currentVersion
    /// The migration run this receipt describes (random; names `runs/<runID>/`).
    let runID: UUID
    /// "1.11 (12)": the app version and build that ran the migration.
    private(set) var build: String
    /// "26.2.0".
    private(set) var os: String
    var deviceClass: DeviceClass

    var outcome: Outcome = .inProgress
    /// The staging store passed every check before activation.
    var verified = false
    /// A populated SQLite store was already there and was kept (no import ran).
    var adoptedExisting = false
    /// A legacy family existed but the adopted store won (`adoptedExisting`).
    var legacyIgnored = false
    /// The legacy family changed after activation: the old app ran again here.
    var downgradeDetected = false

    var source: Source?

    /// Runs started, the first included.
    var attempts = 0
    /// Wall-clock milliseconds per phase, summed over attempts.
    private(set) var phaseMilliseconds: [Phase: Int] = [:]
    /// Background expirations and process deaths per phase.
    private(set) var interruptions: [Phase: Int] = [:]
    /// The phase a run is working on, set when it starts and cleared when
    /// the run stops in-process: a run that finds it set died there.
    private(set) var runningPhase: Phase?

    /// Rows per entity at each stage. Entity names outside the store schema
    /// count under `Self.otherName`.
    private(set) var entityCounts: [CountStage: [String: Int]] = [:]
    private(set) var archivedByReason: [ArchiveReason: Int] = [:]
    private(set) var duplicatesByEntity: [String: Int] = [:]
    /// "Entity.column" of every verifier mismatch, sorted, at most
    /// `Self.mismatchLimit`; unknown parts read `other`.
    private(set) var mismatchedColumns: [String] = []

    private(set) var lastError: ErrorRecord?

    var sync = SyncSummary()
    var inbox = InboxCounts()

    init(runID: UUID, deviceClass: DeviceClass, bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) {
        self.runID = runID
        self.deviceClass = deviceClass
        let info = bundle.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let number = info["CFBundleVersion"] as? String ?? "?"
        build = Self.sanitizedVersion("\(short) (\(number))", pattern: .build)
        let osVersion = processInfo.operatingSystemVersion
        os = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"
    }

    // MARK: Recording

    mutating func recordPhase(_ phase: Phase, seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        phaseMilliseconds[phase, default: 0] += Int((seconds * 1000).rounded())
    }

    mutating func recordInterruption(at phase: Phase) {
        interruptions[phase, default: 0] += 1
        // Counted once: a kill after the expiry is the same interruption.
        runningPhase = nil
    }

    mutating func beginPhase(_ phase: Phase) {
        runningPhase = phase
    }

    mutating func endPhase() {
        runningPhase = nil
    }

    /// A run that finds the previous one's phase still running: the process
    /// died in it (a kill, a crash or the system's). Counts it once.
    mutating func recordDeathInRunningPhase() -> Phase? {
        guard let phase = runningPhase else { return nil }
        recordInterruption(at: phase)
        return phase
    }

    /// Replaces the counts of `stage`. Unknown entity names are summed under `other`.
    mutating func recordCounts(_ counts: [String: Int], at stage: CountStage) {
        entityCounts[stage] = Self.sanitizedCounts(counts)
    }

    mutating func recordArchived(_ count: Int, reason: ArchiveReason) {
        guard count > 0 else { return }
        archivedByReason[reason, default: 0] += count
    }

    mutating func recordDuplicates(_ count: Int, entity: String) {
        guard count > 0 else { return }
        duplicatesByEntity[Self.sanitizedEntity(entity), default: 0] += count
    }

    /// `column` may be the store's snake_case name or the model's camelCase attribute.
    mutating func recordMismatch(entity: String, column: String) {
        let entry = Self.sanitizedColumn(entity: entity, column: column)
        guard !mismatchedColumns.contains(entry), mismatchedColumns.count < Self.mismatchLimit else { return }
        mismatchedColumns.append(entry)
        mismatchedColumns.sort()
    }

    /// Keeps the error's code and its domain when the domain is a system one
    /// or the name of the Swift error type itself, never its message.
    mutating func recordError(_ error: any Error, phase: Phase?, kind: FailureKind, reason: FailureReason?) {
        let ns = error as NSError
        // A Swift error bridges with its type's name as the domain; an NSError
        // built with a made-up "TravelLog.…" domain does not match its type.
        let domain = Self.systemDomains.contains(ns.domain) || ns.domain == String(reflecting: type(of: error))
            ? ns.domain : Self.otherName
        lastError = ErrorRecord(
            domain: Self.sanitizedDomain(domain), code: ns.code, phase: phase, kind: kind, reason: reason)
    }

    mutating func clearError() { lastError = nil }

    // MARK: Report

    /// The shared form: sorted, pretty JSON of the sanitized receipt.
    func reportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(sanitized())
    }

    /// Every free-form string reduced to what the schema and the closed
    /// vocabularies allow. Recording already sanitizes; this guards the file
    /// and the report against a receipt decoded from elsewhere.
    func sanitized() -> MigrationReceipt {
        var copy = self
        copy.build = Self.sanitizedVersion(build, pattern: .build)
        copy.os = Self.sanitizedVersion(os, pattern: .os)
        copy.entityCounts = entityCounts.mapValues(Self.sanitizedCounts)
        var duplicates: [String: Int] = [:]
        for (entity, count) in duplicatesByEntity { duplicates[Self.sanitizedEntity(entity), default: 0] += count }
        copy.duplicatesByEntity = duplicates
        copy.mismatchedColumns = Array(Set(mismatchedColumns.map { entry in
            let parts = entry.split(separator: ".", maxSplits: 1).map(String.init)
            return Self.sanitizedColumn(entity: parts.first ?? "", column: parts.count > 1 ? parts[1] : "")
        })).sorted().prefix(Self.mismatchLimit).map { $0 }
        if let error = lastError {
            copy.lastError?.domain = Self.sanitizedDomain(error.domain)
        }
        return copy
    }

    // MARK: Sanitizing

    static let otherName = "other"
    static let mismatchLimit = 100

    /// Entity names and table names of the store schema.
    private static let knownEntities: [String: String] = {
        var map: [String: String] = [:]
        for type in StoreModelTypes.all {
            map[type.entityName] = type.entityName
            map[type.tableName] = type.entityName
        }
        return map
    }()

    /// Column names per entity name, keyed by `columnKey`.
    private static let knownColumns: [String: [String: String]] = {
        func names<M: PersistentModel>(_ type: M.Type) -> [String: String] {
            Dictionary(M.table.columns.map { (columnKey($0.name), $0.name) }, uniquingKeysWith: { first, _ in first })
        }
        var map: [String: [String: String]] = [:]
        for type in StoreModelTypes.all { map[type.entityName] = names(type) }
        return map
    }()

    static func sanitizedEntity(_ name: String) -> String {
        knownEntities[name] ?? otherName
    }

    static func sanitizedColumn(entity: String, column: String) -> String {
        let entityName = sanitizedEntity(entity)
        let columnName = knownColumns[entityName]?[columnKey(column)] ?? otherName
        return "\(entityName).\(columnName)"
    }

    private static func sanitizedCounts(_ counts: [String: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (name, count) in counts { result[sanitizedEntity(name), default: 0] += count }
        return result
    }

    private static let systemDomains: Set<String> = [
        NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSMachErrorDomain, NSURLErrorDomain,
        "NSSQLiteErrorDomain", "CKErrorDomain",
    ]

    /// Domains of Swift errors bridged from these modules read "Module.Type".
    private static let modulePrefixes = ["TravelLog.", "LegacyStoreKit.", "SwiftData.", "Swift.", "Foundation."]

    /// A system domain or a "Module.Type" of a known module; anything else is `other`.
    static func sanitizedDomain(_ domain: String) -> String {
        if systemDomains.contains(domain) { return domain }
        guard domain.count <= 64,
              modulePrefixes.contains(where: { domain.hasPrefix($0) }),
              (try? #/[A-Za-z]+(?:\.[A-Z][A-Za-z0-9]*){1,3}/#.wholeMatch(in: domain)) != nil else { return otherName }
        return domain
    }

    private enum VersionShape { case build, os }

    /// `value` when it is a plain version: "1.11 (12)" for a build, "26.2.0"
    /// for the OS; else `other`.
    private static func sanitizedVersion(_ value: String, pattern: VersionShape) -> String {
        let matches = switch pattern {
        case .build: (try? #/[0-9]{1,4}(?:\.[0-9]{1,4}){0,3} \([0-9]{1,6}(?:\.[0-9]{1,4}){0,3}\)/#.wholeMatch(in: value)) != nil
        case .os: (try? #/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/#.wholeMatch(in: value)) != nil
        }
        return matches ? value : otherName
    }

    /// "temporary_home_id" and "temporaryHomeID" alike: lowercased, without underscores.
    private static func columnKey(_ name: String) -> String {
        name.lowercased().replacing("_", with: "")
    }
}

// MARK: - Vocabularies

nonisolated extension MigrationReceipt {
    enum DeviceClass: String, Codable, Sendable {
        case phone, pad, mac, other
    }

    enum Outcome: String, Codable, Sendable {
        case inProgress, active, failed, deferredFailed, continuedWithoutOlderTrips
    }

    enum Phase: String, Codable, CaseIterable, CodingKeyRepresentable, Sendable {
        case probe, hydrate
        case preflight, copy, preManifest, migrateCopy, postManifest, build, `import`, verify, activate
    }

    enum CountStage: String, Codable, CaseIterable, CodingKeyRepresentable, Sendable {
        /// Raw rows of the source family (pre-manifest).
        case preManifest
        /// After SwiftData migrated the copy to V21 (post-manifest).
        case postManifest
        /// Entries the v15 builder wrote.
        case built
        /// Rows in the verified staging store.
        case staged
    }

    enum ArchiveReason: String, Codable, CaseIterable, CodingKeyRepresentable, Sendable {
        /// Stage 1: lost a duplicate-UUID resolution.
        case duplicateUUID
        /// Stage 2: merged into a hex_visit or year_wrapped natural key.
        case naturalKeyMerge
        /// Stage 3: a title variant `BackupLocalizedTitle.selected` did not pick.
        case unselectedTitleVariant
        /// A value the store cannot hold (NaN or infinity in a NOT NULL REAL).
        case unstorableValue
        /// An attribute or entity a lightweight stage removed.
        case removedAttribute, removedEntity
    }

    enum FailureKind: String, Codable, Sendable {
        case retryable, deterministic
    }

    /// The coordinator's failure codes (plan 1.13).
    enum FailureReason: String, Codable, CaseIterable, Sendable {
        // Retryable.
        case io, busy, full, checkpointBusy, closeFailed, diskSpace, probeNetwork, interrupted
        // Deterministic.
        case unknownSchema, corrupt, strictViolation, stageMismatch, verifyMismatch
        case storeMissingOrMismatched, unknownRecordType
    }

    struct ErrorRecord: Codable, Equatable, Sendable {
        var domain: String
        var code: Int
        var phase: Phase?
        var kind: FailureKind
        var reason: FailureReason?
    }

    struct Source: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case appGroup, appContainer, oldZoneMirror, none
        }

        var kind: Kind
        /// The detected schema version (3...21); nil when unknown.
        var schemaVersion: Int?
        var size: SizeBucket
        var freeSpace: SizeBucket
    }

    /// Byte counts in decades, so a report never carries an exact size.
    enum SizeBucket: String, Codable, Sendable {
        case under1MB = "<1MB"
        case from1MB = "1-10MB"
        case from10MB = "10-100MB"
        case from100MB = "100MB-1GB"
        case from1GB = "1-10GB"
        case from10GB = ">=10GB"

        init(bytes: Int64) {
            let megabyte: Int64 = 1_000_000
            switch bytes {
            case ..<megabyte: self = .under1MB
            case ..<(10 * megabyte): self = .from1MB
            case ..<(100 * megabyte): self = .from10MB
            case ..<(1000 * megabyte): self = .from100MB
            case ..<(10_000 * megabyte): self = .from1GB
            default: self = .from10GB
            }
        }
    }

    struct SyncSummary: Codable, Equatable, Sendable {
        enum Status: String, Codable, Sendable {
            case off, waiting, running, needsConfirmation, failed
        }

        /// Plan 1.9 item 7. `ownerCurrent`: a hydration source; `unchanged`: an adopted store.
        enum Ownership: String, Codable, Sendable {
            case provenLocalOnly, sampledMatch, sampledNoMatch, unknown, undecided, ownerCurrent, unchanged
        }

        enum Handoff: String, Codable, Sendable {
            case notApplicable, pending, coverageGap, done
        }

        enum Monitor: String, Codable, Sendable {
            case notStarted, baselined, quiet, changesSeen, unavailable
        }

        /// `MigrationCloudState.EmptyStoreRecheck.Outcome`, plus the look itself.
        enum EmptyStoreRecheck: String, Codable, Sendable {
            case looking, handoffExists, userRowsPresent, nothingToHydrate, hydrated
        }

        var status: Status?
        var ownership: Ownership?
        var handoff: Handoff?
        /// Old-zone records missing from, or newer than, the evidence (with `.coverageGap`).
        var coverageGapCount: Int?
        var hydrationRounds = 0
        var monitor: Monitor?
        /// Migrated rows iCloud replaced on first contact (their values kept
        /// on this device), apart from `coverageGapCount`.
        var divergedCount: Int?
        /// Of those, not yet resolved ("Use iCloud Versions").
        var divergedUnresolved: Int?
        /// The legacy store's unsent deletes standing as tombstones in the new zone.
        var legacyDeleteTombstones: Int?
        var emptyStoreRecheck: EmptyStoreRecheck?
        /// Why sync has not started, when it is held back on purpose.
        var waiting: Waiting?
        /// The legacy store's unsent deletes were definitely unknowable: sync
        /// went on without them (the reason, and a corrupt file's size and
        /// SHA-256). Rows the old app deleted offline may reappear.
        var legacyDeletesUnknown: MigrationCloudState.LegacyDeletesUnknown?

        enum Waiting: String, Codable, Sendable {
            /// The legacy store's unsent deletes could not be read (data
            /// protection before the first unlock, or a damaged file): no
            /// fetch may run before they stand as tombstones.
            case legacyDeleteEvidence
        }
    }

    struct InboxCounts: Codable, Equatable, Sendable {
        var committed = 0
        var rejected = 0
        var retryRequired = 0
    }
}

nonisolated extension MigrationReceipt.DeviceClass {
    /// This device's class.
    @MainActor static var current: Self {
        if ProcessInfo.processInfo.isiOSAppOnMac { return .mac }
        switch UIDevice.current.userInterfaceIdiom {
        case .phone: return .phone
        case .pad: return .pad
        case .mac: return .mac
        default: return .other
        }
    }
}

// MARK: - Store

/// The receipt file and the run's pre-update backup. Reads and writes are
/// serialized, so the coordinator and the sync side can both record.
nonisolated final class MigrationReceiptStore: Sendable {
    static let shared = MigrationReceiptStore(
        directory: URL.applicationSupportDirectory.appending(path: "LegacyMigration", directoryHint: .isDirectory))

    /// The file name of the v15 backup each run writes into its run folder.
    static let preUpdateBackupFileName = "TravelLog-pre-update.travellogbackup"

    /// `Application Support/LegacyMigration`.
    let directory: URL
    private let lock = NSLock()
    private static let logger = Logger(subsystem: "com.travellog.app", category: "Migration")

    init(directory: URL) {
        self.directory = directory
    }

    var receiptURL: URL { directory.appending(path: "receipt.json") }

    /// `runs/<runID>/`.
    func runDirectory(for runID: UUID) -> URL {
        directory.appending(path: "runs", directoryHint: .isDirectory)
            .appending(path: runID.uuidString, directoryHint: .isDirectory)
    }

    func preUpdateBackupURL(for runID: UUID) -> URL {
        runDirectory(for: runID).appending(path: Self.preUpdateBackupFileName)
    }

    /// The receipt, or nil when none was written or it cannot be read.
    func load() -> MigrationReceipt? {
        lock.withLock { read() }
    }

    /// Replaces the receipt (a run begins).
    func save(_ receipt: MigrationReceipt) throws {
        try lock.withLock { try write(receipt) }
    }

    /// Changes the existing receipt in place. Returns false, writing nothing,
    /// when there is none (a fresh install that never migrated).
    @discardableResult
    func update(_ change: (inout MigrationReceipt) -> Void) throws -> Bool {
        try lock.withLock {
            guard var receipt = read() else { return false }
            change(&receipt)
            try write(receipt)
            return true
        }
    }

    /// Removes the temp files a killed write of the receipt left
    /// (`receipt.json.sb-…`), serialized with this store's writes. True once
    /// none is left.
    @discardableResult
    func removeTemporaryFiles() -> Bool {
        lock.withLock {
            PrivateFileCleanup.removeEntries(in: directory) {
                MigrationFiles.isAtomicWriteName($0, of: receiptURL.lastPathComponent)
            }
        }
    }

    /// Deletes the receipt (Delete All Data's retirement), serialized with
    /// `update`, so an update in flight can't write it back. True once it is
    /// gone, including when there was none.
    func remove() -> Bool {
        lock.withLock { PrivateFileCleanup.remove(receiptURL) }
    }

    /// What Settings and the failure screen can offer: nil without a receipt.
    func artifacts() -> MigrationUpdateArtifacts? {
        guard let receipt = load() else { return nil }
        let backup = preUpdateBackupURL(for: receipt.runID)
        let backupExists = FileManager.default.fileExists(atPath: backup.path(percentEncoded: false))
        return MigrationUpdateArtifacts(report: MigrationUpdateReport(receipt: receipt, store: self),
                                        preUpdateBackupURL: backupExists ? backup : nil)
    }

    private func read() -> MigrationReceipt? {
        guard let data = try? Data(contentsOf: receiptURL) else { return nil }
        return try? JSONDecoder().decode(MigrationReceipt.self, from: data)
    }

    private func write(_ receipt: MigrationReceipt) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try receipt.reportData()
        try data.write(to: receiptURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let error = receipt.lastError
        Self.logger.info("""
            Migration receipt: outcome \(receipt.outcome.rawValue, privacy: .public), \
            attempts \(receipt.attempts, privacy: .public), verified \(receipt.verified, privacy: .public), \
            error \(error?.reason?.rawValue ?? "none", privacy: .public) \
            \(error?.domain ?? "", privacy: .public) \(error?.code ?? 0, privacy: .public) \
            in \(error?.phase?.rawValue ?? "none", privacy: .public), \
            staged \(receipt.entityCounts[.staged]?.values.reduce(0, +) ?? 0, privacy: .public) rows, \
            archived \(receipt.archivedByReason.values.reduce(0, +), privacy: .public), \
            mismatches \(receipt.mismatchedColumns.count, privacy: .public)
            """)
    }
}

/// The receipt and the run's pre-update backup, when it still exists.
nonisolated struct MigrationUpdateArtifacts: Equatable, Sendable {
    let report: MigrationUpdateReport
    let preUpdateBackupURL: URL?
}

/// The receipt as a shareable JSON file ("Send Update Report"). Sharing
/// reads the file again, so a receipt updated while the screen was open is
/// sent as it is now.
nonisolated struct MigrationUpdateReport: Equatable, Sendable, Transferable {
    static let fileName = "TravelLog-update-report.json"

    /// The receipt when the screen loaded it; sent if the file has gone since.
    let receipt: MigrationReceipt
    let store: MigrationReceiptStore

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.receipt == rhs.receipt && lhs.store === rhs.store
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { report in
            try (report.store.load() ?? report.receipt).reportData()
        }
        .suggestedFileName(fileName)
    }
}

// MARK: - Text

/// The update's user-visible text: the migration and probing screens, the
/// failure screen and its actions, the removal release's guard, the Siri
/// answer while the store is not active, and the Settings rows. One place, so
/// the screens built elsewhere share keys, English and translator comments.
nonisolated enum MigrationText {
    static var progressTitle: String {
        String(localized: "migration.progress.title", defaultValue: "Updating Travel Log",
               comment: "Title of the full-screen progress shown once while Travel Log moves trips saved by the previous version into the new one.")
    }

    static var progressDetail: String {
        String(localized: "migration.progress.detail", defaultValue: "Your trips are moving to the new version of Travel Log. This happens once and can take a few minutes.",
               comment: "Detail under the update progress title. The update runs once per device; nothing is deleted.")
    }

    static var probingTitle: String {
        String(localized: "migration.probing.title", defaultValue: "Checking iCloud",
               comment: "Title shown on a fresh install while Travel Log looks in iCloud for trips saved by an earlier version.")
    }

    static var probingDetail: String {
        String(localized: "migration.probing.detail", defaultValue: "Looking for trips that an earlier version of Travel Log saved in iCloud.",
               comment: "Detail under the Checking iCloud title on a fresh install.")
    }

    static var probingContinue: String {
        String(localized: "migration.probing.continue", defaultValue: "Continue Without iCloud Data",
               comment: "Button offered after two minutes of checking iCloud offline: start without the trips saved in iCloud. A confirmation follows.")
    }

    static var spaceTitle: String {
        String(localized: "migration.space.title", defaultValue: "Not Enough Space",
               comment: "Title shown when the device lacks the free space the update needs.")
    }

    /// `needed`: a formatted byte count, such as "1.2 GB".
    static func spaceMessage(needed: String) -> String {
        String(localized: "migration.space.message", defaultValue: "Travel Log needs \(needed) of free space to update. Free up some space and the update continues by itself.",
               comment: "Message when the device lacks space for the update. The placeholder is the space needed, such as 1.2 GB. The update retries on its own.")
    }

    /// The space screen when the update is done and the device is too full
    /// to open the updated store: no figure, it needs little.
    static var spaceOpenMessage: String {
        String(localized: "migration.space.open-message", defaultValue: "Travel Log needs more free space to open your trips. Free up some space and they open by themselves.",
               comment: "Message when the device is too full to open the trips after the update finished. The app retries on its own.")
    }

    static var openFailedTitle: String {
        String(localized: "migration.open-failed.title", defaultValue: "Your Trips Couldn't Open",
               comment: "Title of the failure screen when the update finished but the trips didn't open at launch. Nothing was changed.")
    }

    static var failedTitle: String {
        String(localized: "migration.failed.title", defaultValue: "The Update Couldn't Finish",
               comment: "Title of the screen shown when moving trips to the new version failed in a way that retrying alone won't fix.")
    }

    static var failedMessage: String {
        String(localized: "migration.failed.message", defaultValue: "Your trips are safe and nothing was deleted. Try again, or send the update report so the problem can be fixed.",
               comment: "Message of the update failure screen. The older trips and every file are kept.")
    }

    static var retry: String {
        String(localized: "migration.action.retry", defaultValue: "Try Again",
               comment: "Update failure screen button that runs the update again.")
    }

    static var sendReport: String {
        String(localized: "migration.action.send-report", defaultValue: "Send Update Report",
               comment: "Update failure screen button that shares the update report (counts and error codes only, no trip data).")
    }

    static var saveBackup: String {
        String(localized: "migration.action.save-backup", defaultValue: "Save Pre-Update Backup",
               comment: "Update failure screen button that saves the backup of the trips made before the update.")
    }

    static var continueWithout: String {
        String(localized: "migration.action.continue-without", defaultValue: "Continue Without Older Trips",
               comment: "Update failure screen button that starts Travel Log without the trips the update couldn't move. A confirmation follows.")
    }

    static var continueWithoutConfirmTitle: String {
        String(localized: "migration.continue-without.confirm.title", defaultValue: "Continue Without Older Trips?",
               comment: "Title of the confirmation before starting Travel Log without the trips the update couldn't move.")
    }

    static var continueWithoutConfirmMessage: String {
        String(localized: "migration.continue-without.confirm.message", defaultValue: "Travel Log will start with no trips. Your older trips aren't deleted and stay on this device, but they won't appear in the app.",
               comment: "Message of the confirmation before starting without the older trips: the app starts empty and the older data is kept on the device.")
    }

    static var continueWithoutConfirmButton: String {
        String(localized: "migration.continue-without.confirm.button", defaultValue: "Start Without Them",
               comment: "Destructive button that confirms starting Travel Log without the older trips.")
    }

    static var storeMismatchMessage: String {
        String(localized: "migration.store-mismatch.message", defaultValue: "Travel Log found a different data file from the one it updated, so it hasn't opened it. Try again, or send the update report.",
               comment: "Update failure message when the store file on disk is missing or is not the one the update produced. Nothing was changed.")
    }

    static var otherDevicesTitle: String {
        String(localized: "migration.done.other-devices.title", defaultValue: "Update Your Other Devices",
               comment: "Title of the one-time notice after the update, when iCloud sync is on.")
    }

    static var otherDevicesMessage: String {
        String(localized: "migration.done.other-devices.message", defaultValue: "Install this version of Travel Log on every device that uses your iCloud, so your trips stay in sync.",
               comment: "Message of the one-time notice after the update: devices still on the previous version no longer sync with this one.")
    }

    static var oldAppWarningTitle: String {
        String(localized: "sync.old-app-warning.title", defaultValue: "An Older Travel Log Is Still in Use",
               comment: "Banner title when a device, possibly this one, changed trips with the previous version of Travel Log after this device updated.")
    }

    static var oldAppWarningMessage: String {
        String(localized: "sync.old-app-warning.message", defaultValue: "Changes made with the older version don't appear here. Update Travel Log on all your devices.",
               comment: "Banner message when the previous version of Travel Log is still in use on a device.")
    }

    static var iCloudVersionsDifferTitle: String {
        String(localized: "sync.icloud-versions-differ.title", defaultValue: "iCloud Has Other Versions",
               comment: "Banner title after the update when iCloud holds other versions of some trips this device moved to the new version.")
    }

    static var iCloudVersionsDifferMessage: String {
        String(localized: "sync.icloud-versions-differ.message", defaultValue: "Some trips this device updated look different in iCloud. Travel Log shows the iCloud versions and keeps this device's versions in the pre-update backup.",
               comment: "Banner message after the update when iCloud holds other versions of some trips this device moved to the new version. Nothing is deleted.")
    }

    static var iCloudVersionsDifferAction: String {
        String(localized: "sync.icloud-versions-differ.action", defaultValue: "Use iCloud Versions",
               comment: "Banner button and confirmation button: keep the iCloud versions of trips that iCloud holds differently from what this device updated.")
    }

    static var iCloudVersionsDifferConfirm: String {
        String(localized: "sync.icloud-versions-differ.confirm", defaultValue: "Travel Log keeps showing the iCloud versions. This device's versions stay in the pre-update backup, which you can save in Settings.",
               comment: "Message of the confirmation before Travel Log keeps the iCloud versions of trips this device updated. This device's versions stay in the pre-update backup.")
    }

    static var settingsSection: String {
        String(localized: "settings.update.section", defaultValue: "Update",
               comment: "Header of the Settings Import & Export section about the move to the new version. Shown only after an update ran.")
    }

    static var settingsReportRow: String {
        String(localized: "settings.update-report.row", defaultValue: "Share Update Report",
               comment: "Settings button that shares the update report.")
    }

    static var settingsReportFooter: String {
        String(localized: "settings.update-report.footer", defaultValue: "The update report lists counts, timings and error codes from moving your trips to this version. It contains no places or names.",
               comment: "Footer of the Settings Update section: what the update report contains.")
    }

    static var settingsBackupRow: String {
        String(localized: "settings.pre-update-backup.row", defaultValue: "Save Pre-Update Backup",
               comment: "Settings button that shares the backup of the trips made before the update.")
    }

    static var intentUpdating: LocalizedStringResource {
        LocalizedStringResource("app-intent.data-updating", defaultValue: "Travel Log is updating your trips. Try again in a few minutes.",
                                comment: "Siri and Shortcuts response while Travel Log moves trips to the new version, so no answer is given yet.")
    }

    static var guardTitle: String {
        String(localized: "migration.guard.title", defaultValue: "Trips From an Earlier Version",
               comment: "Title of the screen in a later release when trips saved by an earlier version were never moved to the new one.")
    }

    static var guardMessage: String {
        String(localized: "migration.guard.message", defaultValue: "Your trips were saved by an earlier version of Travel Log that this one can't update. They're safe and haven't been changed.",
               comment: "Message of the screen in a later release that cannot move trips saved by an earlier version. Nothing is deleted.")
    }
}
