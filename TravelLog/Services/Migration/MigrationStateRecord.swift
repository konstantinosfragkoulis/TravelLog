//
//  MigrationStateRecord.swift
//  TravelLog
//
//  `Application Support/LegacyMigration/state.json`: where the one-time move
//  from the SwiftData store stands on this device (plan 1.2). The launch
//  coordinator reads it before anything opens the store; every change is
//  written atomically (temp file, F_FULLFSYNC, rename, directory fsync), so a
//  crash leaves either the old or the new record, never a torn one.
//
//  Kept in the removal release: it uses no LegacyStoreKit or gateway types.
//

import Foundation
import os

nonisolated struct MigrationStateRecord: Codable, Equatable, Sendable {
    static let currentVersion = 1

    enum State: String, Codable, Sendable {
        /// A run is under way at `phase` (or waits to resume there).
        case pending
        /// Staging was verified and closed; the rename into place may or may
        /// not have happened (roll forward, plan 1.3).
        case activating
        /// `TravelLog.sqlite` is the store; open it must-exist.
        case active
        /// The run stopped; `failure` says whether it retries by itself.
        case failed
    }

    enum Phase: String, Codable, Sendable, CaseIterable, Comparable {
        case preflight, copy, preManifest, migrateCopy, postManifest, build
        case `import`, verify, activate

        static func < (lhs: Phase, rhs: Phase) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }

        var next: Phase? {
            let index = Phase.allCases.firstIndex(of: self)!
            return index + 1 < Phase.allCases.count ? Phase.allCases[index + 1] : nil
        }

        var receiptPhase: MigrationReceipt.Phase {
            switch self {
            case .preflight: .preflight
            case .copy: .copy
            case .preManifest: .preManifest
            case .migrateCopy: .migrateCopy
            case .postManifest: .postManifest
            case .build: .build
            case .import: .import
            case .verify: .verify
            case .activate: .activate
            }
        }
    }

    enum SourceKind: String, Codable, Sendable {
        case appGroup, appContainer, oldZoneMirror
        /// No legacy data: an empty store (fresh install, or Continue
        /// Without Older Trips).
        case none

        var receiptKind: MigrationReceipt.Source.Kind {
            switch self {
            case .appGroup: .appGroup
            case .appContainer: .appContainer
            case .oldZoneMirror: .oldZoneMirror
            case .none: .none
            }
        }
    }

    /// One file of the legacy family as copied. Paths are never stored: the
    /// app container's path can change across updates, so the family is
    /// located again on every launch.
    struct SourceFile: Codable, Equatable, Sendable {
        /// Relative to the family's directory (`TravelLog.store-wal`,
        /// `.TravelLog_SUPPORT/_EXTERNAL_DATA/<name>`).
        var name: String
        var size: Int64
        /// `st_mtimespec` in nanoseconds since 1970.
        var modifiedNanoseconds: Int64
        /// Hex SHA-256 of the bytes copied; nil until the copy phase hashed it.
        var sha256: String?
    }

    struct Source: Codable, Equatable, Sendable {
        var kind: SourceKind
        var files: [SourceFile]
        /// The detected schema version (14...21); nil until preManifest.
        var schemaVersion: Int?

        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    enum FailureKind: String, Codable, Sendable {
        case retryable, deterministic
    }

    struct Failure: Codable, Equatable, Sendable {
        var kind: FailureKind
        var code: MigrationFailureCode
        var phase: Phase?
    }

    /// The error behind the last failure: domain and code only, never a message.
    struct ErrorInfo: Codable, Equatable, Sendable {
        var domain: String
        var code: Int
        var phase: Phase?
    }

    var version = MigrationStateRecord.currentVersion
    var state: State
    var runID: UUID?
    var phase: Phase?
    /// Runs started on this device, the first included.
    var attempts = 0
    var source: Source?
    /// `store_meta.store_id` of the activated store.
    var activatedStoreID: UUID?
    /// The run whose receipt the activated store carries
    /// (`store_meta.migration_receipt`); nil for an adopted store.
    var receiptRunID: UUID?
    /// The legacy store's mirroring evidence (WP1's gateway JSON, in WP6's
    /// type); the evidence file sits in the run folder.
    var mirroringEvidence: OldZoneEvidenceSummary?
    /// The account a hydration read (`oldZoneMirror` runs).
    var hydrationAccount: String?
    /// Sync's side of the activated store (WP6: ownership, handoff),
    /// written through `MigrationSyncGate.saveCloudState`.
    var cloud: MigrationCloudState?
    var lastError: ErrorInfo?
    var failure: Failure?
    /// A populated SQLite store was already there and was kept.
    var adoptedExisting = false
    /// The person chose Continue Without Older Trips: the legacy family is
    /// kept but was not imported.
    var continuedWithoutOlderTrips = false
    /// The person chose Continue Without iCloud Data while probing (WP6).
    var deferredProbe = false
    /// The last committed wipe receipt whose retirement finished (plan 1.11).
    var retiredWipeID: String?
    var retired = false
    /// Why a run activated empty (WP6 D4): set for `freshEmpty` (the probe's
    /// answer) and `continuedWithoutICloudData` (`.userContinued`).
    var emptyReason: MigrationCloudFacts.EmptyReason?
    /// The active record a rehydration of an empty store replaces (WP6 D4),
    /// at most one: it is put back whenever the swap has not published the
    /// hydrated store yet.
    var superseded: [MigrationStateRecord]?

    init(state: State) {
        self.state = state
    }

    /// Legacy files (the legacy store, the v15 backup) must stay: iCloud
    /// replaced migrated rows the person has not resolved yet (WP6 D3).
    var blocksLegacyRetirement: Bool { cloud?.blocksLegacyRetirement ?? false }
}

/// Why a run stopped. Persisted, and mapped onto the receipt's closed
/// vocabulary.
nonisolated enum MigrationFailureCode: String, Codable, Sendable, CaseIterable {
    // Retryable: the same run can succeed later.
    case io, busy, full, diskSpace, checkpointBusy, closeFailed, interrupted
    /// The legacy family changed while it was copied or before activation.
    case sourceChanged
    /// Protected data is not readable yet (before the first unlock).
    case notReady
    case probeNetwork
    // Deterministic: the same input fails the same way.
    /// The legacy store's schema is older than V14 (releases 1.0-1.2) or
    /// unknown: the files are kept and nothing starts empty.
    case unsupportedLegacyVersion
    case corrupt, strictViolation, stageMismatch, verifyMismatch
    case storeMissingOrMismatched, unknownRecordType
    /// state.json could not be decoded, or a newer build wrote it.
    case stateUnreadable
    /// The verification steps (WP4) are not wired into this build.
    case pipelineUnavailable
    /// The legacy family vanished after the run started.
    case sourceMissing

    var isRetryable: Bool {
        switch self {
        case .io, .busy, .full, .diskSpace, .checkpointBusy, .closeFailed, .interrupted,
             .sourceChanged, .notReady, .probeNetwork:
            true
        default:
            false
        }
    }

    var receiptReason: MigrationReceipt.FailureReason {
        switch self {
        case .io, .sourceChanged, .notReady: .io
        case .busy: .busy
        case .full: .full
        case .diskSpace: .diskSpace
        case .checkpointBusy: .checkpointBusy
        case .closeFailed: .closeFailed
        case .interrupted: .interrupted
        case .probeNetwork: .probeNetwork
        case .unsupportedLegacyVersion: .unknownSchema
        case .corrupt, .stateUnreadable, .sourceMissing: .corrupt
        case .strictViolation: .strictViolation
        case .stageMismatch: .stageMismatch
        case .verifyMismatch, .pipelineUnavailable: .verifyMismatch
        case .storeMissingOrMismatched: .storeMissingOrMismatched
        case .unknownRecordType: .unknownRecordType
        }
    }
}

// MARK: - Store

/// Reads and writes state.json. Writes are serialized in-process.
nonisolated final class MigrationStateStore: Sendable {
    enum LoadError: Error, Equatable {
        /// Protected data is not readable yet (EPERM/EACCES before the first
        /// unlock).
        case notReady
        /// The file exists but does not decode, or a newer build wrote it.
        case unreadable
    }

    static let shared = MigrationStateStore(
        directory: URL.applicationSupportDirectory.appending(path: "LegacyMigration", directoryHint: .isDirectory),
        finalStoreURL: URL.applicationSupportDirectory.appending(path: "TravelLog.sqlite"))

    /// `Application Support/LegacyMigration`.
    let directory: URL
    /// state.json is excluded from backup exactly when this file is.
    let finalStoreURL: URL
    private let lock = NSLock()

    init(directory: URL, finalStoreURL: URL) {
        self.directory = directory
        self.finalStoreURL = finalStoreURL
    }

    var fileURL: URL { directory.appending(path: "state.json") }

    /// For legacy-file retirement (WP7): true while an unresolved iCloud
    /// divergence keeps the legacy files, and whenever the state cannot be
    /// read now (fail closed). Check it right before removing anything.
    func legacyRetirementBlocked() -> Bool {
        do {
            return try load()?.blocksLegacyRetirement ?? false
        } catch {
            return true
        }
    }

    /// state.json names a version this build does not know: a later build
    /// wrote it, and it is never written over by this one.
    func writtenByNewerBuild() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (try? Data(contentsOf: fileURL)).map(Self.isNewer) ?? false
    }

    private static func isNewer(_ data: Data) -> Bool {
        struct VersionProbe: Decodable { var version: Int }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data) else { return false }
        return probe.version > MigrationStateRecord.currentVersion
    }

    /// Replaces an unreadable state.json with `record`, keeping its bytes:
    /// they are first written durably to `state.unreadable-<time>.json`
    /// beside it (never over another file), then `record` replaces
    /// state.json atomically. There is never a moment without a state.json,
    /// and nothing is deleted. Throws, changing nothing, when the file can't
    /// be read or now decodes (another writer fixed it).
    func replaceUnreadable(with record: MigrationStateRecord, now: Date = .now) throws {
        lock.lock(); defer { lock.unlock() }
        let bytes = try Data(contentsOf: fileURL)
        // Checked again under the lock: still unreadable, still not a later build's.
        guard !Self.isNewer(bytes) else { throw POSIXError(.EPERM) }
        let stillUnreadable: Bool
        do {
            _ = try read()
            stillUnreadable = false
        } catch .unreadable {
            stillUnreadable = true
        } catch {
            throw error
        }
        guard stillUnreadable else { throw POSIXError(.EAGAIN) }
        let stamp = Int(now.timeIntervalSince1970)
        var target = directory.appending(path: "state.unreadable-\(stamp).json")
        var suffix = 1
        while FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
            target = directory.appending(path: "state.unreadable-\(stamp)-\(suffix).json")
            suffix += 1
        }
        try DurableFile.write(bytes, to: target)
        try write(record)
    }

    /// Removes the temp files a killed write of state.json left
    /// (`.state.json.tmp-<UUID>`), serialized with this store's writes so a
    /// write in flight keeps its own. True once none is left.
    @discardableResult
    func removeTemporaryFiles() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let prefix = ".\(fileURL.lastPathComponent).tmp-"
        return PrivateFileCleanup.removeEntries(in: directory) {
            $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil
        }
    }

    /// The record, or nil when there is none.
    func load() throws(LoadError) -> MigrationStateRecord? {
        lock.lock(); defer { lock.unlock() }
        return try read()
    }

    func save(_ record: MigrationStateRecord) throws {
        lock.lock(); defer { lock.unlock() }
        try write(record)
    }

    /// Read-modify-write of an existing record; throws when there is none.
    @discardableResult
    func update(_ change: (inout MigrationStateRecord) -> Void) throws -> MigrationStateRecord {
        lock.lock(); defer { lock.unlock() }
        guard var record = try read() else { throw LoadError.unreadable }
        change(&record)
        try write(record)
        return record
    }

    private func read() throws(LoadError) -> MigrationStateRecord? {
        let path = fileURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if MigrationErrorClassifier.isProtectionDenied(error) { throw .notReady }
            if !FileManager.default.fileExists(atPath: path) { return nil }
            throw .unreadable
        }
        struct VersionProbe: Decodable { var version: Int }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
              probe.version <= MigrationStateRecord.currentVersion,
              let record = try? JSONDecoder().decode(MigrationStateRecord.self, from: data) else {
            throw .unreadable
        }
        return record
    }

    private func write(_ record: MigrationStateRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let excluded = (try? finalStoreURL.resourceValues(forKeys: [.isExcludedFromBackupKey]))?
            .isExcludedFromBackup ?? false
        try DurableFile.write(data, to: fileURL, excludedFromBackup: excluded)
    }
}

// MARK: - Durable files

/// Whole-file replacement that survives a crash at any point: the old or the
/// new contents, never a mix.
nonisolated enum DurableFile {
    /// Writes `data` to a temp file beside `url`, `F_FULLFSYNC`s and closes
    /// it, renames it over `url` and fsyncs the directory. The file is
    /// `.completeUntilFirstUserAuthentication`.
    static func write(_ data: Data, to url: URL, excludedFromBackup: Bool? = nil) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appending(path: ".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let tempPath = temp.path(percentEncoded: false)
        guard FileManager.default.createFile(
            atPath: tempPath, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw POSIXError.current
        }
        do {
            let fd = open(tempPath, O_WRONLY | O_TRUNC | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError.current }
            var failure: Error?
            data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        failure = POSIXError.current
                        return
                    }
                    offset += written
                }
            }
            if failure == nil, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
                failure = POSIXError.current
            }
            if close(fd) != 0, failure == nil { failure = POSIXError.current }
            if let failure { throw failure }
            guard rename(tempPath, url.path(percentEncoded: false)) == 0 else { throw POSIXError.current }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        try syncDirectory(directory)
        if let excludedFromBackup {
            var values = URLResourceValues()
            values.isExcludedFromBackup = excludedFromBackup
            var target = url
            try? target.setResourceValues(values)
        }
    }

    /// Makes a directory's entries (a rename, a new file) durable.
    static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError.current }
    }
}

// MARK: - Error classification

nonisolated enum MigrationErrorClassifier {
    /// EPERM/EACCES, directly or underneath a Cocoa error: a data-protected
    /// file before the first unlock.
    static func isProtectionDenied(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) { return true }
            if ns.domain == NSCocoaErrorDomain,
               ns.code == CocoaError.fileReadNoPermission.rawValue
                || ns.code == CocoaError.fileWriteNoPermission.rawValue {
                return true
            }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// ENOSPC/EDQUOT or Cocoa's out-of-space, directly or underneath.
    static func isOutOfSpace(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) { return true }
            if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
