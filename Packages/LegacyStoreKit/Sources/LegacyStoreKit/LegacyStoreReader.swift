//
//  LegacyStoreReader.swift
//  LegacyStoreKit
//
//  The package's public facade. Foundation value types in and out; SwiftData,
//  Core Data and CloudKit stay inside the module. Every call works on files
//  the caller owns (the migration's private copy) and is synchronous: run it
//  off the main actor.
//
//  Read-only calls (`detectVersion`, `writeManifest`, `mirroringEvidence`)
//  open the store with SQLITE_OPEN_READONLY or Core Data's read-only option:
//  the main file and the -wal keep their bytes. Outputs are written under a
//  temporary name and renamed into place complete; an existing output is
//  never overwritten (`destinationExists`).
//

public import Foundation

public enum LegacyStoreReader {
    /// The schema the store was written at, from its metadata's entity
    /// version hashes. Throws `.unknownSchema` when no V3...V21 matches.
    public static func detectVersion(storeAt url: URL) throws(LegacyStoreError) -> LegacySchemaVersion {
        try LegacySourceVersion.detect(storeAt: url)
    }

    /// Writes a manifest directory at `directory` (which must not exist):
    /// `manifest.json` and one `<Entity>.ndjson` per entity of `version`'s
    /// model. Throws `.versionMismatch` when the store is at another version
    /// and `.countMismatch` when Core Data sees a different number of rows
    /// than the raw table holds.
    public static func writeManifest(
        storeAt url: URL, version: LegacySchemaVersion, to directory: URL
    ) throws(LegacyStoreError) -> LegacyManifestSummary {
        try mapped { try ManifestWriter.write(storeAt: url, version: version, to: directory) }
    }

    /// Migrates the store at `url` in place to V21 with the released plan and
    /// `cloudKitDatabase: .none`. Returns the version it started at.
    public static func migrateWorkingCopy(at url: URL) throws(LegacyStoreError) -> LegacySchemaVersion {
        try mapped { try WorkingCopyMigration.migrate(at: url) }
    }

    /// What migrating from `version` to V21 does to stored rows, computed
    /// from the two models. Empty for V21.
    public static func stageChanges(from version: LegacySchemaVersion) -> [LegacyEntityChange] {
        StageChanges.changes(from: version)
    }

    /// The store's CloudKit mirroring evidence. Writes `fileURL` (which must
    /// not exist) only for `.records`. Throws only for retryable failures
    /// and a missing store or existing output; a store whose metadata cannot
    /// be interpreted is `.unreadable`.
    public static func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(LegacyStoreError) -> LegacyMirroringEvidence {
        try mapped { try MirroringEvidenceReader.read(storeAt: url, to: fileURL) }
    }

    // MARK: Reading outputs back

    public static func manifestSummary(in directory: URL) throws(LegacyStoreError) -> LegacyManifestSummary {
        try ManifestReader.summary(in: directory)
    }

    /// Streams `entity`'s rows from a manifest directory.
    public static func manifestRows(
        in directory: URL, entity: LegacyEntityManifest
    ) throws(LegacyStoreError) -> LegacyManifestRowReader {
        try LegacyManifestRowReader(url: directory.appendingPathComponent(entity.file))
    }

    public static func evidenceRecords(at fileURL: URL) throws(LegacyStoreError) -> [LegacyMirrorEvidenceRecord] {
        try ManifestReader.evidence(at: fileURL)
    }

    private static func mapped<T>(_ body: () throws -> T) throws(LegacyStoreError) -> T {
        do {
            return try body()
        } catch {
            throw FileIO.ioError(error)
        }
    }
}
