//
//  LegacyStoreGateway.swift
//  TravelLog
//
//  The app's only door to LegacyStoreKit, the package that reads the released
//  SwiftData store (schemas V3 through V21). No other app file imports the
//  package, and this one imports neither SwiftData nor Core Data.
//
//  `MemberImportVisibility` hides a module's members from files that do not
//  import it, so the package's value types cannot be passed around the app as
//  they are. The gateway mirrors them here with identical JSON shapes (the
//  on-disk contract), converting at the boundary. Ships in the migration
//  release only, together with the package.
//

import Foundation
internal import LegacyStoreKit

nonisolated enum LegacyStoreGateway {
    // MARK: - Contract types

    /// A supported store schema: release 1.3 (V14) onward. V21 is app 1.10's.
    enum SchemaVersion: Int, Codable, Sendable, CaseIterable, Comparable, CustomStringConvertible {
        case v14 = 14, v15, v16, v17, v18, v19, v20, v21

        static let latest: SchemaVersion = .v21
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
        var description: String { "V\(rawValue)" }
    }

    /// One stored value. JSON: `{"b":true}`, `{"i":42}`, `{"d":"<16 hex>"}`
    /// (Double bit pattern), `{"t":"<16 hex>"}` (bit pattern of
    /// `timeIntervalSinceReferenceDate`), `{"s":"…"}`, `{"u":"<UUID>"}`,
    /// `{"x":"<base64>"}`, `{"r":{"pk":3,"id":"<UUID>"|null}}`, or `null`.
    enum Value: Sendable, Hashable, Codable {
        case null
        case bool(Bool)
        case int(Int64)
        case double(UInt64)
        case date(UInt64)
        case string(String)
        case uuid(UUID)
        case data(Data)
        case reference(pk: Int64, id: UUID?)

        static func double(_ value: Double) -> Value { .double(value.bitPattern) }
        static func date(_ value: Date) -> Value { .date(value.timeIntervalSinceReferenceDate.bitPattern) }

        var doubleValue: Double? {
            if case .double(let bits) = self { return Double(bitPattern: bits) }
            return nil
        }

        var dateValue: Date? {
            if case .date(let bits) = self { return Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)) }
            return nil
        }

        private enum Key: String, CodingKey { case b, i, d, t, s, u, x, r }
        private enum ReferenceKey: String, CodingKey { case pk, id }

        init(from decoder: any Decoder) throws {
            if let single = try? decoder.singleValueContainer(), single.decodeNil() {
                self = .null
                return
            }
            let container = try decoder.container(keyedBy: Key.self)
            guard container.allKeys.count == 1, let key = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: "A typed value has exactly one key"))
            }
            switch key {
            case .b: self = .bool(try container.decode(Bool.self, forKey: key))
            case .i: self = .int(try container.decode(Int64.self, forKey: key))
            case .d: self = .double(try Self.bits(container.decode(String.self, forKey: key), decoder))
            case .t: self = .date(try Self.bits(container.decode(String.self, forKey: key), decoder))
            case .s: self = .string(try container.decode(String.self, forKey: key))
            case .u: self = .uuid(try container.decode(UUID.self, forKey: key))
            case .x:
                guard let data = Data(base64Encoded: try container.decode(String.self, forKey: key)) else {
                    throw DecodingError.dataCorrupted(.init(
                        codingPath: decoder.codingPath, debugDescription: "Invalid base64"))
                }
                self = .data(data)
            case .r:
                let reference = try container.nestedContainer(keyedBy: ReferenceKey.self, forKey: key)
                self = .reference(
                    pk: try reference.decode(Int64.self, forKey: .pk),
                    id: try reference.decodeIfPresent(UUID.self, forKey: .id))
            }
        }

        func encode(to encoder: any Encoder) throws {
            if case .null = self {
                var single = encoder.singleValueContainer()
                try single.encodeNil()
                return
            }
            var container = encoder.container(keyedBy: Key.self)
            switch self {
            case .null: break
            case .bool(let value): try container.encode(value, forKey: .b)
            case .int(let value): try container.encode(value, forKey: .i)
            case .double(let bits): try container.encode(Self.hex(bits), forKey: .d)
            case .date(let bits): try container.encode(Self.hex(bits), forKey: .t)
            case .string(let value): try container.encode(value, forKey: .s)
            case .uuid(let value): try container.encode(value.uuidString, forKey: .u)
            case .data(let value): try container.encode(value.base64EncodedString(), forKey: .x)
            case .reference(let pk, let id):
                var reference = container.nestedContainer(keyedBy: ReferenceKey.self, forKey: .r)
                try reference.encode(pk, forKey: .pk)
                if let id { try reference.encode(id.uuidString, forKey: .id) } else { try reference.encodeNil(forKey: .id) }
            }
        }

        private static func hex(_ bits: UInt64) -> String {
            let digits = String(bits, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }

        private static func bits(_ text: String, _ decoder: any Decoder) throws -> UInt64 {
            guard text.count == 16, let bits = UInt64(text, radix: 16) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: "Expected 16 hex digits"))
            }
            return bits
        }
    }

    enum AttributeType: String, Codable, Sendable, CaseIterable {
        case bool, int16, int32, int64, double, date, string, uuid, binary
    }

    /// The value lightweight migration writes into a new attribute.
    enum Default: Codable, Sendable, Hashable {
        /// Every migrated row holds this value (`.null` without a default).
        case value(Value)
        /// A non-optional `UUID` or `Date` default evaluated once per
        /// migration: every migrated row holds one shared, unpredictable value.
        case uniformUnspecified
    }

    struct AttributeManifest: Codable, Sendable, Hashable {
        var name: String
        var type: AttributeType
        var isOptional: Bool
        var defaultValue: Default
    }

    struct RelationshipManifest: Codable, Sendable, Hashable {
        var name: String
        var destination: String
        var isToMany: Bool
        var inverse: String?
        /// `nullify`, `cascade`, `deny` or `noAction`.
        var deleteRule: String
    }

    /// One entity of a manifest directory. Rows are in `file`, one JSON
    /// object per line ascending by `_pk`, keys sorted: `_pk` then every
    /// attribute and to-one relationship by model name.
    struct EntityManifest: Codable, Sendable, Hashable {
        var name: String
        /// `Z` plus the uppercased entity name.
        var table: String
        var file: String
        var rowCount: Int
        /// `SELECT COUNT(*)`; always equal to `rowCount` in a written manifest.
        var rawCount: Int
        var attributes: [AttributeManifest]
        var relationships: [RelationshipManifest]
    }

    /// `manifest.json`.
    struct ManifestSummary: Codable, Sendable, Hashable {
        static let fileName = "manifest.json"

        var format: Int
        var schemaVersion: SchemaVersion
        /// Every entity of the version's model, sorted by name.
        var entities: [EntityManifest]

        func entity(named name: String) -> EntityManifest? { entities.first { $0.name == name } }
    }

    struct ManifestRow: Sendable, Hashable {
        var pk: Int64
        /// Every attribute and to-one relationship by model name.
        var values: [String: Value]
    }

    enum EntityChange: Codable, Sendable, Hashable {
        case entityAdded(entity: String)
        case entityRemoved(entity: String)
        case attributeAdded(entity: String, attribute: String, type: AttributeType, defaultValue: Default)
        case attributeRemoved(entity: String, attribute: String)
        case attributeRenamed(entity: String, from: String, to: String)
        /// Same name, different stored type or optionality. Fail closed.
        case attributeChanged(entity: String, attribute: String)
        case relationshipAdded(entity: String, relationship: String)
        case relationshipRemoved(entity: String, relationship: String)
    }

    enum MirroringEvidence: Codable, Sendable, Hashable {
        case noMirroringTables
        case noRecordMetadata(entityRowCount: Int)
        case records(count: Int)
        /// `reason` is a fixed code, never data.
        case unreadable(reason: String)
    }

    /// One line of `mirror-evidence.ndjson`, ascending by `recordName`.
    struct MirrorEvidenceRecord: Codable, Sendable, Hashable {
        static let fileName = "mirror-evidence.ndjson"

        var recordName: String
        var recordType: String
        var entity: String
        var pk: Int64
        /// Nil when the stored record archive is missing or undecodable.
        var changeTag: String?
        var zoneName: String?
        var rowExists: Bool
        var needsUpload: Bool
        var needsCloudDelete: Bool

        private enum CodingKeys: String, CodingKey {
            case recordName, recordType, entity, pk = "_pk", changeTag, zoneName, rowExists, needsUpload, needsCloudDelete
        }
    }

    /// The package's `LegacyStoreError`, case for case.
    enum Failure: Error, Sendable, Hashable, Codable {
        case storeMissing
        case unreadableMetadata(domain: String, code: Int)
        case unknownSchema
        case versionMismatch(expected: SchemaVersion, found: SchemaVersion)
        case loadFailed(domain: String, code: Int)
        case fetchFailed(entity: String, domain: String, code: Int)
        case unsupportedAttribute(entity: String, attribute: String)
        case countMismatch(entity: String, reflected: Int, raw: Int)
        case missingTable(entity: String)
        case sqlite(code: Int32, operation: String)
        case destinationExists
        case io(domain: String, code: Int)
        case migrationFailed(domain: String, code: Int)
        case notMigrated(found: SchemaVersion?)
        case malformedManifest(file: String, line: Int)
        /// A package value did not convert: the two sides of this file disagree.
        case contractMismatch

        /// Whether retrying later can succeed (I/O, busy, full, out of space),
        /// as the package classifies it. Everything else fails again.
        var isRetryable: Bool {
            guard let error = try? LegacyStoreGateway.convert(self, to: LegacyStoreError.self) else { return false }
            return error.isRetryable
        }
    }

    /// Streams one entity's rows from a manifest directory.
    final class ManifestRowReader {
        private let rows: LegacyManifestRowReader

        fileprivate init(_ rows: LegacyManifestRowReader) { self.rows = rows }

        /// The next row, or nil at the end of the file.
        func next() throws(Failure) -> ManifestRow? {
            let row: LegacyManifestRow?
            do { row = try rows.next() } catch { throw LegacyStoreGateway.failure(error) }
            guard let row else { return nil }
            return ManifestRow(pk: row.pk, values: row.values.mapValues(LegacyStoreGateway.value))
        }
    }

    // MARK: - Reader

    /// The schema the store was written at. `.unknownSchema` when no
    /// V14...V21 matches its version hashes: releases 1.0-1.2 (V9, V10, V13)
    /// and anything unrecognized, which the caller refuses
    /// (`unsupportedLegacyVersion`: keep the files, never start empty or sync).
    static func detectVersion(storeAt url: URL) throws(Failure) -> SchemaVersion {
        let version: LegacySchemaVersion
        do { version = try LegacyStoreReader.detectVersion(storeAt: url) } catch { throw failure(error) }
        return try schemaVersion(version)
    }

    /// Writes `manifest.json` and `<Entity>.ndjson` files into `directory`,
    /// which must not exist. Read-only on the store.
    static func writeManifest(storeAt url: URL, version: SchemaVersion, to directory: URL) throws(Failure) -> ManifestSummary {
        let packageVersion = try packageVersion(version)
        let summary: LegacyManifestSummary
        do {
            summary = try LegacyStoreReader.writeManifest(storeAt: url, version: packageVersion, to: directory)
        } catch { throw failure(error) }
        return try convert(summary, to: ManifestSummary.self)
    }

    /// Migrates the working copy at `url` in place to V21 (CloudKit off) and
    /// returns the version it started at.
    static func migrateWorkingCopy(at url: URL) throws(Failure) -> SchemaVersion {
        let source: LegacySchemaVersion
        do { source = try LegacyStoreReader.migrateWorkingCopy(at: url) } catch { throw failure(error) }
        return try schemaVersion(source)
    }

    /// What migrating from `version` to V21 does to stored rows.
    static func stageChanges(from version: SchemaVersion) throws(Failure) -> [EntityChange] {
        try convert(LegacyStoreReader.stageChanges(from: packageVersion(version)), to: [EntityChange].self)
    }

    /// The store's CloudKit mirroring evidence; writes `fileURL` (which must
    /// not exist) only for `.records`. Throws only retryable failures, a
    /// missing store or an existing output.
    static func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(Failure) -> MirroringEvidence {
        let evidence: LegacyMirroringEvidence
        do { evidence = try LegacyStoreReader.mirroringEvidence(storeAt: url, to: fileURL) } catch { throw failure(error) }
        return try convert(evidence, to: MirroringEvidence.self)
    }

    static func manifestSummary(in directory: URL) throws(Failure) -> ManifestSummary {
        let summary: LegacyManifestSummary
        do { summary = try LegacyStoreReader.manifestSummary(in: directory) } catch { throw failure(error) }
        return try convert(summary, to: ManifestSummary.self)
    }

    static func manifestRows(in directory: URL, entity: EntityManifest) throws(Failure) -> ManifestRowReader {
        let packageEntity = try convert(entity, to: LegacyEntityManifest.self)
        do {
            return ManifestRowReader(try LegacyStoreReader.manifestRows(in: directory, entity: packageEntity))
        } catch { throw failure(error) }
    }

    static func evidenceRecords(at fileURL: URL) throws(Failure) -> [MirrorEvidenceRecord] {
        let records: [LegacyMirrorEvidenceRecord]
        do { records = try LegacyStoreReader.evidenceRecords(at: fileURL) } catch { throw failure(error) }
        return try convert(records, to: [MirrorEvidenceRecord].self)
    }

    // MARK: - Mirror (WP6)

    /// Why a hydration mirror round failed. Every case is retried later.
    enum MirrorFailure: Error, Sendable, Hashable {
        case loadFailed(domain: String, code: Int)
        case importFailed(domain: String, code: Int)
        case timedOut
        case releaseFailed(domain: String, code: Int)

        /// A short code for logs and failure reasons (no personal data).
        var code: String {
            switch self {
            case .loadFailed(let domain, let code): "load.\(domain).\(code)"
            case .importFailed(let domain, let code): "import.\(domain).\(code)"
            case .timedOut: "timedOut"
            case .releaseFailed(let domain, let code): "release.\(domain).\(code)"
            }
        }
    }

    /// One hydration import round: loads the mirror store at `url` (created
    /// if missing) with Core Data's CloudKit mirroring of the old zone,
    /// waits for an import to finish, releases the store. Never writes to the
    /// old zone (no schema initialization, no saves).
    static func importMirror(storeAt url: URL, containerIdentifier: String, timeout: Duration) async throws(MirrorFailure) {
        do {
            try await LegacyMirrorHydrator.importRound(
                storeAt: url, containerIdentifier: containerIdentifier, timeout: timeout)
        } catch {
            switch error {
            case .loadFailed(let domain, let code): throw .loadFailed(domain: domain, code: code)
            case .importFailed(let domain, let code): throw .importFailed(domain: domain, code: code)
            case .timedOut: throw .timedOut
            case .releaseFailed(let domain, let code): throw .releaseFailed(domain: domain, code: code)
            }
        }
    }

    // MARK: - Conversion

    private static func schemaVersion(_ version: LegacySchemaVersion) throws(Failure) -> SchemaVersion {
        guard let converted = SchemaVersion(rawValue: version.rawValue) else { throw .contractMismatch }
        return converted
    }

    private static func packageVersion(_ version: SchemaVersion) throws(Failure) -> LegacySchemaVersion {
        guard let converted = LegacySchemaVersion(rawValue: version.rawValue) else { throw .contractMismatch }
        return converted
    }

    fileprivate static func value(_ value: LegacyValue) -> Value {
        switch value {
        case .null: .null
        case .bool(let v): .bool(v)
        case .int(let v): .int(v)
        case .double(let bits): .double(bits)
        case .date(let bits): .date(bits)
        case .string(let v): .string(v)
        case .uuid(let v): .uuid(v)
        case .data(let v): .data(v)
        case .reference(let pk, let id): .reference(pk: pk, id: id)
        }
    }

    fileprivate static func failure(_ error: LegacyStoreError) -> Failure {
        (try? convert(error, to: Failure.self)) ?? .contractMismatch
    }

    /// Converts between a package type and its mirror through their shared
    /// JSON form, which is the contract both sides must keep.
    fileprivate static func convert<Source: Encodable, Target: Decodable>(
        _ value: Source, to _: Target.Type
    ) throws(Failure) -> Target {
        do {
            return try JSONDecoder().decode(Target.self, from: JSONEncoder().encode(value))
        } catch {
            throw .contractMismatch
        }
    }
}

#if DEBUG
nonisolated extension LegacyStoreGateway {
    /// Writes a store at `version` (a SwiftData store, as the released app
    /// wrote it) with made-up rows, for tests that run without WP0's
    /// real-build fixtures. Returns the row count per entity.
    @discardableResult
    static func makeSyntheticStore(at url: URL, version: SchemaVersion, rowsPerEntity: Int = 4) throws -> [String: Int] {
        try SyntheticLegacyStore.make(at: url, version: packageVersion(version), rowsPerEntity: rowsPerEntity)
    }
}
#endif
