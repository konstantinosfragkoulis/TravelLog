//
//  LegacyManifest.swift
//  TravelLog
//
//  A manifest directory LegacyStoreKit wrote (`manifest-pre/` at the source
//  schema, `manifest-post/` at V21), read through `LegacyStoreGateway`: the
//  rows the stage verifier, the v15 builder and the verifier work from.
//  Ships in the migration release only.
//

import Foundation

/// Why a migration check could not run. A mismatch is not an error: the
/// stage verifier and the verifier return those in their reports.
nonisolated enum MigrationCheckError: Error, Sendable, Equatable {
    /// Reading a manifest directory failed.
    case manifest(LegacyStoreGateway.Failure)
    /// A manifest row lacks an attribute the V21 model has, or holds a value
    /// of another type: the manifest and this build disagree.
    case malformedRow(entity: String, attribute: String)
    /// Reading the staging store failed.
    case sqlite(code: Int32)
    /// Writing the v15 file or the archive failed.
    case io(domain: String, code: Int)
    /// A value did not encode (never expected).
    case encoding

    var isRetryable: Bool {
        switch self {
        case .manifest(let failure): failure.isRetryable
        case .sqlite(let code): SQLiteError(code: code, message: "", sql: nil).isRetryable
        case .io: true
        case .malformedRow, .encoding: false
        }
    }

    init(_ error: any Error) {
        switch error {
        case let error as MigrationCheckError: self = error
        case let error as LegacyStoreGateway.Failure: self = .manifest(error)
        case let error as SQLiteError: self = .sqlite(code: error.code)
        case is EncodingError: self = .encoding
        default:
            let ns = error as NSError
            self = .io(domain: ns.domain, code: ns.code)
        }
    }
}

/// One disagreement, by names and a count only: never a value.
nonisolated struct MigrationMismatch: Codable, Hashable, Sendable, CustomStringConvertible {
    /// The model name (`Stay`), or `store` for store-level checks.
    var entity: String
    /// An attribute (stage verifier), a staging column (verifier), or one of
    /// the `_`-prefixed markers.
    var column: String
    var count: Int

    var description: String { "\(entity).\(column) x\(count)" }

    /// Folds equal (entity, column) pairs, summing counts, in a stable order.
    static func folded(_ mismatches: [MigrationMismatch]) -> [MigrationMismatch] {
        var counts: [String: [String: Int]] = [:]
        for mismatch in mismatches { counts[mismatch.entity, default: [:]][mismatch.column, default: 0] += mismatch.count }
        return counts.keys.sorted().flatMap { entity in
            counts[entity]!.keys.sorted().map { MigrationMismatch(entity: entity, column: $0, count: counts[entity]![$0]!) }
        }
    }
}

/// A loaded manifest directory: its summary, and its rows on demand.
nonisolated struct LegacyManifest: Sendable {
    typealias Value = LegacyStoreGateway.Value
    typealias Row = LegacyStoreGateway.ManifestRow

    let directory: URL
    let summary: LegacyStoreGateway.ManifestSummary

    init(directory: URL) throws(MigrationCheckError) {
        self.directory = directory
        do {
            summary = try LegacyStoreGateway.manifestSummary(in: directory)
        } catch {
            throw .manifest(error)
        }
    }

    var schemaVersion: LegacyStoreGateway.SchemaVersion { summary.schemaVersion }

    func entity(_ entity: BackupEntity) -> LegacyStoreGateway.EntityManifest? {
        summary.entity(named: entity.rawValue)
    }

    /// Entity name -> `SELECT COUNT(*)` of its table when the manifest was written.
    var rawCounts: [String: Int] {
        Dictionary(summary.entities.map { ($0.name, $0.rawCount) }, uniquingKeysWith: { first, _ in first })
    }

    /// A cursor over the rows of `name` in ascending `_pk`, or nil when the
    /// manifest has no such entity.
    func rowCursor(named name: String) throws(MigrationCheckError) -> RowCursor? {
        guard let entity = summary.entity(named: name) else { return nil }
        do { return RowCursor(reader: try LegacyStoreGateway.manifestRows(in: directory, entity: entity)) } catch {
            throw .manifest(error)
        }
    }

    final class RowCursor {
        private let reader: LegacyStoreGateway.ManifestRowReader

        fileprivate init(reader: LegacyStoreGateway.ManifestRowReader) { self.reader = reader }

        func next() throws(MigrationCheckError) -> Row? {
            do { return try reader.next() } catch { throw .manifest(error) }
        }
    }

    /// Streams every row of `entity` in ascending `_pk`; an entity the
    /// manifest lacks has no rows.
    func forEachRow(named name: String, _ body: (Row) throws -> Void) throws {
        guard let cursor = try rowCursor(named: name) else { return }
        while let row = try cursor.next() { try body(row) }
    }

    func forEachRow(of entity: BackupEntity, _ body: (Row) throws -> Void) throws {
        try forEachRow(named: entity.rawValue, body)
    }

    func rows(of entity: BackupEntity) throws(MigrationCheckError) -> [Row] {
        var rows: [Row] = []
        do { try forEachRow(of: entity) { rows.append($0) } } catch { throw MigrationCheckError(error) }
        return rows
    }
}

// MARK: - Typed reads

/// Reads a row's attributes as the V21 model types them; a missing key or a
/// value of another type throws `malformedRow`.
nonisolated struct LegacyRowReader {
    let entity: BackupEntity
    let row: LegacyManifest.Row

    init(_ entity: BackupEntity, _ row: LegacyManifest.Row) {
        self.entity = entity
        self.row = row
    }

    var pk: Int64 { row.pk }

    private func value(_ name: String) throws(MigrationCheckError) -> LegacyManifest.Value {
        guard let value = row.values[name] else { throw .malformedRow(entity: entity.rawValue, attribute: name) }
        return value
    }

    private func bad(_ name: String) -> MigrationCheckError { .malformedRow(entity: entity.rawValue, attribute: name) }

    func uuid(_ name: String) throws(MigrationCheckError) -> UUID {
        guard let value = try uuidOrNil(name) else { throw bad(name) }
        return value
    }

    func uuidOrNil(_ name: String) throws(MigrationCheckError) -> UUID? {
        switch try value(name) {
        case .null: return nil
        case .uuid(let value): return value
        default: throw bad(name)
        }
    }

    func string(_ name: String) throws(MigrationCheckError) -> String {
        guard let value = try stringOrNil(name) else { throw bad(name) }
        return value
    }

    func stringOrNil(_ name: String) throws(MigrationCheckError) -> String? {
        switch try value(name) {
        case .null: return nil
        case .string(let value): return value
        default: throw bad(name)
        }
    }

    func double(_ name: String) throws(MigrationCheckError) -> Double {
        guard let value = try doubleOrNil(name) else { throw bad(name) }
        return value
    }

    func doubleOrNil(_ name: String) throws(MigrationCheckError) -> Double? {
        switch try value(name) {
        case .null: return nil
        case .double(let bits): return Double(bitPattern: bits)
        default: throw bad(name)
        }
    }

    func date(_ name: String) throws(MigrationCheckError) -> Date {
        guard let value = try dateOrNil(name) else { throw bad(name) }
        return value
    }

    func dateOrNil(_ name: String) throws(MigrationCheckError) -> Date? {
        switch try value(name) {
        case .null: return nil
        case .date(let bits): return Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))
        default: throw bad(name)
        }
    }

    func int(_ name: String) throws(MigrationCheckError) -> Int {
        guard let value = try intOrNil(name) else { throw bad(name) }
        return value
    }

    func intOrNil(_ name: String) throws(MigrationCheckError) -> Int? {
        switch try value(name) {
        case .null: return nil
        case .int(let value):
            guard let int = Int(exactly: value) else { throw bad(name) }
            return int
        default: throw bad(name)
        }
    }

    func bool(_ name: String) throws(MigrationCheckError) -> Bool {
        switch try value(name) {
        case .bool(let value): return value
        default: throw bad(name)
        }
    }

    func dataOrNil(_ name: String) throws(MigrationCheckError) -> Data? {
        switch try value(name) {
        case .null: return nil
        case .data(let value): return value
        default: throw bad(name)
        }
    }

    /// A to-one relationship: the target's `_pk` and `id`, or nil.
    func referenceOrNil(_ name: String) throws(MigrationCheckError) -> (pk: Int64, id: UUID?)? {
        switch try value(name) {
        case .null: return nil
        case .reference(let pk, let id): return (pk, id)
        default: throw bad(name)
        }
    }
}

// MARK: - Staging names

nonisolated extension BackupEntity {
    /// The staging store's table for this model.
    var stagingTable: String {
        StoreModelTypes.type(named: rawValue)?.tableName ?? rawValue
    }

    /// The staging column a V21 attribute or to-one relationship lands in:
    /// snake_case, a relationship as `<name>_id` (the target's UUID).
    static func stagingColumn(forAttribute name: String) -> String {
        if let special = irregularColumns[name] { return special }
        var result = ""
        let scalars = Array(name.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            let isUpper = CharacterSet.uppercaseLetters.contains(scalar)
            if isUpper, index > 0 {
                let previous = scalars[index - 1]
                let previousIsUpper = CharacterSet.uppercaseLetters.contains(previous)
                let nextIsLower = index + 1 < scalars.count
                    && CharacterSet.lowercaseLetters.contains(scalars[index + 1])
                if !previousIsUpper || nextIsLower { result += "_" }
            }
            result += String(scalar).lowercased()
        }
        return result
    }

    static func stagingColumn(forRelationship name: String) -> String { stagingColumn(forAttribute: name) + "_id" }

    /// Names the plain rule splits wrongly ("IDs" is one word).
    private static let irregularColumns: [String: String] = [
        "pingIDsString": "ping_ids_string",
        "keptTripIDs": "kept_trip_ids",
    ]
}
