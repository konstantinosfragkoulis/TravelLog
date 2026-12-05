//
//  LegacyContract.swift
//  LegacyStoreKit
//
//  The value types the reader hands to the app: schema versions, manifest
//  summaries and rows, stage changes, mirroring evidence and errors. They are
//  Foundation-only and Codable; their JSON shapes are the on-disk contract
//  the app's migration code (manifest, verifier, coverage) reads.
//

public import Foundation

// MARK: - Schema version

/// A store schema the reader recognizes: release 1.3 (V14) onward, plus the
/// unreleased V16, V17, V19 and V20 the plan migrates through. V21 is the last
/// SwiftData schema (app 1.10). Older stores (1.0-1.2: V9, V10, V13) and any
/// other hashes are `unknownSchema`: refused, never migrated.
public enum LegacySchemaVersion: Int, Codable, Sendable, CaseIterable, Comparable, CustomStringConvertible {
    case v14 = 14, v15, v16, v17, v18, v19, v20, v21

    /// The schema every working copy is migrated to.
    public static let latest: LegacySchemaVersion = .v21

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { "V\(rawValue)" }
}

// MARK: - Typed values

/// One stored value, typed, as it appears in manifest rows.
///
/// JSON form (one key per object, or `null`):
/// `{"b":true}` Bool; `{"i":42}` any integer width; `{"d":"3ff0000000000000"}`
/// Double as its IEEE 754 bit pattern in 16 lowercase hex digits; `{"t":"…"}`
/// Date as the bit pattern of `timeIntervalSinceReferenceDate`, same form;
/// `{"s":"…"}` String; `{"u":"E621E1F8-C36C-495A-93FC-0C247A3E6E5F"}` UUID,
/// uppercase; `{"x":"…"}` Data, standard base64; `{"r":{"pk":3,"id":"…"}}` a
/// to-one relationship target, `id` being the target's `id` attribute or
/// `null`; `null` for nil.
public enum LegacyValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    /// `Double.bitPattern`; bit-exact, NaN payloads and signed zero included.
    case double(UInt64)
    /// `Date.timeIntervalSinceReferenceDate.bitPattern`.
    case date(UInt64)
    case string(String)
    case uuid(UUID)
    case data(Data)
    /// A to-one relationship: the target row's `Z_PK` and its `id` attribute.
    case reference(pk: Int64, id: UUID?)

    public static func double(_ value: Double) -> LegacyValue { .double(value.bitPattern) }
    public static func date(_ value: Date) -> LegacyValue { .date(value.timeIntervalSinceReferenceDate.bitPattern) }

    public var doubleValue: Double? {
        if case .double(let bits) = self { return Double(bitPattern: bits) }
        return nil
    }

    public var dateValue: Date? {
        if case .date(let bits) = self { return Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits)) }
        return nil
    }

    private enum Key: String, CodingKey { case b, i, d, t, s, u, x, r }
    private enum ReferenceKey: String, CodingKey { case pk, id }

    public init(from decoder: any Decoder) throws {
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

    public func encode(to encoder: any Encoder) throws {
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

    static func hex(_ bits: UInt64) -> String {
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

// MARK: - Manifest

/// The stored type of one attribute, from the version's Core Data model.
public enum LegacyAttributeType: String, Codable, Sendable, CaseIterable {
    case bool, int16, int32, int64, double, date, string, uuid, binary
}

public struct LegacyAttributeManifest: Codable, Sendable, Hashable {
    public var name: String
    public var type: LegacyAttributeType
    public var isOptional: Bool
    /// The model's default: `.value(.null)` when it has none.
    public var defaultValue: LegacyDefault

    public init(name: String, type: LegacyAttributeType, isOptional: Bool, defaultValue: LegacyDefault) {
        self.name = name
        self.type = type
        self.isOptional = isOptional
        self.defaultValue = defaultValue
    }
}

public struct LegacyRelationshipManifest: Codable, Sendable, Hashable {
    public var name: String
    public var destination: String
    public var isToMany: Bool
    public var inverse: String?
    /// `nullify`, `cascade`, `deny` or `noAction`.
    public var deleteRule: String

    public init(name: String, destination: String, isToMany: Bool, inverse: String?, deleteRule: String) {
        self.name = name
        self.destination = destination
        self.isToMany = isToMany
        self.inverse = inverse
        self.deleteRule = deleteRule
    }
}

/// One entity of a manifest. Rows sit in `file`, one JSON object per line,
/// ascending by `_pk`; every attribute and every to-one relationship is a key
/// on every row. To-many relationships are listed here but not written: they
/// are the inverse of a to-one that is.
public struct LegacyEntityManifest: Codable, Sendable, Hashable {
    public var name: String
    /// The SQLite table, `Z` plus the uppercased entity name.
    public var table: String
    public var file: String
    /// Rows read through Core Data with the version's model.
    public var rowCount: Int
    /// `SELECT COUNT(*)` of `table`. The writer fails unless it equals `rowCount`.
    public var rawCount: Int
    public var attributes: [LegacyAttributeManifest]
    public var relationships: [LegacyRelationshipManifest]

    public init(
        name: String, table: String, file: String, rowCount: Int, rawCount: Int,
        attributes: [LegacyAttributeManifest], relationships: [LegacyRelationshipManifest]
    ) {
        self.name = name
        self.table = table
        self.file = file
        self.rowCount = rowCount
        self.rawCount = rawCount
        self.attributes = attributes
        self.relationships = relationships
    }
}

/// `manifest.json` of a manifest directory.
public struct LegacyManifestSummary: Codable, Sendable, Hashable {
    public static let currentFormat = 1
    public static let fileName = "manifest.json"

    public var format: Int
    public var schemaVersion: LegacySchemaVersion
    /// Sorted by name; every entity of the version's model, empty ones included.
    public var entities: [LegacyEntityManifest]

    public init(format: Int = LegacyManifestSummary.currentFormat, schemaVersion: LegacySchemaVersion, entities: [LegacyEntityManifest]) {
        self.format = format
        self.schemaVersion = schemaVersion
        self.entities = entities
    }

    public func entity(named name: String) -> LegacyEntityManifest? {
        entities.first { $0.name == name }
    }
}

/// One manifest row: `_pk` and every property by its model name.
public struct LegacyManifestRow: Sendable, Hashable {
    public var pk: Int64
    public var values: [String: LegacyValue]

    public init(pk: Int64, values: [String: LegacyValue]) {
        self.pk = pk
        self.values = values
    }
}

// MARK: - Stage changes

/// What lightweight migration from a version to V21 does to stored rows.
public enum LegacyDefault: Codable, Sendable, Hashable {
    /// Every migrated row holds this value (`.null` for an optional without default).
    case value(LegacyValue)
    /// A non-optional `UUID` or `Date` whose default (`UUID()`, `Date.now`) is
    /// evaluated once when the migration builds its model: every migrated row
    /// holds the same value, which no other process can predict.
    case uniformUnspecified
}

public enum LegacyEntityChange: Codable, Sendable, Hashable {
    case entityAdded(entity: String)
    case entityRemoved(entity: String)
    case attributeAdded(entity: String, attribute: String, type: LegacyAttributeType, defaultValue: LegacyDefault)
    case attributeRemoved(entity: String, attribute: String)
    case attributeRenamed(entity: String, from: String, to: String)
    /// The attribute kept its name but its stored type or optionality changed.
    /// No released stage does this; the verifier must fail closed on it.
    case attributeChanged(entity: String, attribute: String)
    case relationshipAdded(entity: String, relationship: String)
    case relationshipRemoved(entity: String, relationship: String)
}

// MARK: - Mirroring evidence

/// What this store knows about its old CloudKit zone.
public enum LegacyMirroringEvidence: Codable, Sendable, Hashable {
    /// The store has no Core Data CloudKit metadata tables: it never mirrored.
    case noMirroringTables
    /// The tables exist but hold no record metadata. `entityRowCount` sums the
    /// model's entity tables.
    case noRecordMetadata(entityRowCount: Int)
    /// `count` records written to the evidence file.
    case records(count: Int)
    /// The tables exist but cannot be read. `reason` is a fixed code, never data.
    case unreadable(reason: String)
}

/// One line of `mirror-evidence.ndjson`, ascending by `recordName`.
public struct LegacyMirrorEvidenceRecord: Codable, Sendable, Hashable {
    public static let fileName = "mirror-evidence.ndjson"

    public var recordName: String
    /// `CD_<Entity>`: the decoded record's type, else derived from `entity`.
    public var recordType: String
    public var entity: String
    /// `Z_PK` of the mirrored row.
    public var pk: Int64
    /// The record's last-known server change tag; nil when the stored record
    /// archive is missing or undecodable.
    public var changeTag: String?
    public var zoneName: String?
    /// Whether the mirrored row still exists in its entity table.
    public var rowExists: Bool
    /// Local changes not yet exported to the old zone.
    public var needsUpload: Bool
    /// A local delete not yet exported to the old zone.
    public var needsCloudDelete: Bool

    private enum CodingKeys: String, CodingKey {
        case recordName, recordType, entity, pk = "_pk", changeTag, zoneName, rowExists, needsUpload, needsCloudDelete
    }

    public init(
        recordName: String, recordType: String, entity: String, pk: Int64, changeTag: String?,
        zoneName: String?, rowExists: Bool, needsUpload: Bool, needsCloudDelete: Bool
    ) {
        self.recordName = recordName
        self.recordType = recordType
        self.entity = entity
        self.pk = pk
        self.changeTag = changeTag
        self.zoneName = zoneName
        self.rowExists = rowExists
        self.needsUpload = needsUpload
        self.needsCloudDelete = needsCloudDelete
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(recordName, forKey: .recordName)
        try container.encode(recordType, forKey: .recordType)
        try container.encode(entity, forKey: .entity)
        try container.encode(pk, forKey: .pk)
        try container.encode(changeTag, forKey: .changeTag)
        try container.encode(zoneName, forKey: .zoneName)
        try container.encode(rowExists, forKey: .rowExists)
        try container.encode(needsUpload, forKey: .needsUpload)
        try container.encode(needsCloudDelete, forKey: .needsCloudDelete)
    }
}

// MARK: - Errors

/// Reader failures. Payloads are codes, names of entities and attributes, and
/// counts; never stored values.
public enum LegacyStoreError: Error, Sendable, Hashable, Codable {
    /// No store file at the URL.
    case storeMissing
    /// The store's metadata could not be read: not a SQLite store, or corrupt.
    case unreadableMetadata(domain: String, code: Int)
    /// The store's version hashes match no schema from V3 to V21.
    case unknownSchema
    /// The store is not at the version the caller named.
    case versionMismatch(expected: LegacySchemaVersion, found: LegacySchemaVersion)
    /// Core Data could not open the store with the version's model.
    case loadFailed(domain: String, code: Int)
    case fetchFailed(entity: String, domain: String, code: Int)
    case unsupportedAttribute(entity: String, attribute: String)
    /// An entity's rows read through Core Data differ from its raw row count.
    case countMismatch(entity: String, reflected: Int, raw: Int)
    case missingTable(entity: String)
    case sqlite(code: Int32, operation: String)
    /// The output already exists; the reader never overwrites.
    case destinationExists
    case io(domain: String, code: Int)
    /// SwiftData failed to migrate the working copy.
    case migrationFailed(domain: String, code: Int)
    /// After migrating, the working copy is not at V21.
    case notMigrated(found: LegacySchemaVersion?)
    case malformedManifest(file: String, line: Int)

    /// Whether retrying later can succeed (I/O, busy, full, out of space).
    /// Everything else is a property of the store and will fail again.
    public var isRetryable: Bool {
        switch self {
        case .io, .destinationExists:
            return true
        case .sqlite(let code, _):
            // BUSY, LOCKED, NOMEM, IOERR, FULL, CANTOPEN (primary codes).
            return [5, 6, 7, 10, 13, 14].contains(code & 0xFF)
        case .loadFailed(let domain, let code), .migrationFailed(let domain, let code),
             .fetchFailed(_, let domain, let code), .unreadableMetadata(let domain, let code):
            return Self.isTransient(domain: domain, code: code)
        default:
            return false
        }
    }

    /// The domain and code to record for a framework error: a transient
    /// cause Core Data wrapped (SQLite busy, POSIX I/O) wins over the outer
    /// error, so retry classification sees it.
    static func frameworkCode(_ error: any Error) -> (domain: String, code: Int) {
        let ns = error as NSError
        if let sqlite = ns.userInfo["NSSQLiteErrorDomain"] as? NSNumber,
           isTransient(domain: "NSSQLiteErrorDomain", code: sqlite.intValue) {
            return ("NSSQLiteErrorDomain", sqlite.intValue)
        }
        var underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        while let cause = underlying {
            if isTransient(domain: cause.domain, code: cause.code) { return (cause.domain, cause.code) }
            underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return (ns.domain, ns.code)
    }

    static func isTransient(domain: String, code: Int) -> Bool {
        switch domain {
        case NSCocoaErrorDomain:
            // File read/write I/O failures and out-of-space, not format errors.
            // Also Core Data's lock contention (context 132000, coordinator
            // 132010) and store timeout (134090), which a busy store raises.
            return [NSFileReadUnknownError, NSFileReadNoPermissionError, NSFileWriteUnknownError,
                    NSFileWriteNoPermissionError, NSFileWriteOutOfSpaceError, NSFileWriteVolumeReadOnlyError,
                    NSFileLockingError, 132000, 132010, 134090].contains(code)
        case "NSSQLiteErrorDomain":
            return [5, 6, 7, 10, 13, 14].contains(code & 0xFF)
        case NSPOSIXErrorDomain:
            return [Int(EIO), Int(ENOSPC), Int(EBUSY), Int(EAGAIN), Int(EACCES), Int(EPERM), Int(EINTR)].contains(code)
        default:
            return false
        }
    }
}
