//
//  MirroringEvidenceReader.swift
//  LegacyStoreKit
//
//  Reads NSPersistentCloudKitContainer's record metadata from a store, read
//  only: every mirrored row's record name, entity, primary key and the change
//  tag of the last server record it saw. The change tag sits in an archived
//  CKRecord, stored inline in `ZCKRECORDSYSTEMFIELDS` by older systems and in
//  a system-fields or encoded-record asset row (LZFSE-compressed, possibly in
//  external storage) by current ones; all three layouts are read.
//

import CloudKit
import Foundation

enum MirroringEvidenceReader {
    static let metadataTable = "ANSCKRECORDMETADATA"

    static func read(storeAt url: URL, to fileURL: URL) throws -> LegacyMirroringEvidence {
        guard !FileManager.default.fileExists(atPath: fileURL.path) else { throw LegacyStoreError.destinationExists }
        let version: LegacySchemaVersion
        do {
            version = try LegacySourceVersion.detect(storeAt: url)
        } catch .storeMissing {
            throw LegacyStoreError.storeMissing
        } catch .unknownSchema {
            return .unreadable(reason: "unknownSchema")
        } catch {
            if error.isRetryable { throw error }
            return .unreadable(reason: "metadata")
        }
        do {
            return try readRecords(storeAt: url, version: version, to: fileURL)
        } catch let error as LegacyStoreError {
            if error.isRetryable { throw error }
            switch error {
            case .sqlite(let code, let operation): return .unreadable(reason: "sqlite.\(operation).\(code)")
            case .missingTable: return .unreadable(reason: "missingEntityTable")
            default: throw error
            }
        }
    }

    private static func readRecords(
        storeAt url: URL, version: LegacySchemaVersion, to fileURL: URL
    ) throws -> LegacyMirroringEvidence {
        let db = try SQLiteReadOnly(url: url)
        let tables = try db.tableNames()
        guard tables.contains(metadataTable) else {
            // Only a store with no CloudKit metadata at all proves it never
            // mirrored; a partial set is not that proof.
            return tables.contains { $0.hasPrefix("ANSCK") } ? .unreadable(reason: "metadataTable") : .noMirroringTables
        }

        let columns = try db.columnNames(of: metadataTable)
        guard columns.isSuperset(of: ["Z_PK", "ZENTITYID", "ZENTITYPK", "ZCKRECORDNAME"]) else {
            return .unreadable(reason: "metadataColumns")
        }

        let model = LegacySchemas.managedObjectModel(for: version)
        var entityRowCount = 0
        for entity in model.entities {
            let table = ModelDescription.tableName(of: entity)
            guard tables.contains(table) else { throw LegacyStoreError.missingTable(entity: entity.name ?? "") }
            entityRowCount += try db.count(table: table)
        }
        guard try db.count(table: metadataTable) > 0 else {
            return .noRecordMetadata(entityRowCount: entityRowCount)
        }

        var entityNames: [Int64: String] = [:]
        try db.query("SELECT Z_ENT, Z_NAME FROM Z_PRIMARYKEY", operation: "primaryKeys") { row throws(LegacyStoreError) in
            if let ent = row.int(0), let name = row.text(1) { entityNames[ent] = name }
        }
        let modelEntities = Set(model.entities.compactMap(\.name))

        var zoneNames: [Int64: String] = [:]
        let zoneTable = "ANSCKRECORDZONEMETADATA"
        if columns.contains("ZRECORDZONE"), tables.contains(zoneTable),
           try db.columnNames(of: zoneTable).contains("ZCKRECORDZONENAME") {
            try db.query("SELECT Z_PK, ZCKRECORDZONENAME FROM \(zoneTable)", operation: "zones") { row throws(LegacyStoreError) in
                if let pk = row.int(0), let name = row.text(1) { zoneNames[pk] = name }
            }
        }

        // Archive sources, in preference order: system fields, then the full
        // encoded record. Each contributes an inline and an external column.
        var select = ["m.Z_PK", "m.ZENTITYID", "m.ZENTITYPK", "m.ZCKRECORDNAME"]
        func optionalColumn(_ name: String) -> Int32? {
            guard columns.contains(name) else { return nil }
            select.append("m.\(name)")
            return Int32(select.count - 1)
        }
        let zoneColumn = optionalColumn("ZRECORDZONE")
        let needsUploadColumn = optionalColumn("ZNEEDSUPLOAD")
        let needsCloudDeleteColumn = optionalColumn("ZNEEDSCLOUDDELETE")
        let inlineSystemFieldsColumn = optionalColumn("ZCKRECORDSYSTEMFIELDS")
        var joins: [String] = []
        var assetColumns: [(inline: Int32, external: Int32?)] = []
        for (pointer, table) in [("ZSYSTEMFIELDSASSET", "ANSCKRECORDMETADATASYSTEMFIELDSASSET"),
                                 ("ZENCODEDRECORDASSET", "ANSCKRECORDMETADATAENCODEDRECORDASSET")]
        where columns.contains(pointer) && tables.contains(table) {
            let assetColumnNames = try db.columnNames(of: table)
            guard assetColumnNames.contains("ZBINARYDATA") else { continue }
            let alias = "a\(joins.count)"
            joins.append("LEFT JOIN \(table) \(alias) ON \(alias).Z_PK = m.\(pointer)")
            select.append("\(alias).ZBINARYDATA")
            let inline = Int32(select.count - 1)
            var external: Int32?
            if assetColumnNames.contains("ZEXTERNALBINARYDATA") {
                select.append("\(alias).ZEXTERNALBINARYDATA")
                external = Int32(select.count - 1)
            }
            assetColumns.append((inline, external))
        }

        let sql = "SELECT \(select.joined(separator: ", ")) FROM \(metadataTable) m \(joins.joined(separator: " ")) "
            + "WHERE m.ZCKRECORDNAME IS NOT NULL ORDER BY m.ZCKRECORDNAME, m.Z_PK"
        let externalDirectory = externalDataDirectory(forStoreAt: url)
        var existingKeys: [String: Set<Int64>] = [:]
        var records: [LegacyMirrorEvidenceRecord] = []

        try db.query(sql, operation: "recordMetadata") { row throws(LegacyStoreError) in
            guard let recordName = row.text(3), let entityID = row.int(1), let pk = row.int(2) else { return }
            let entity = entityNames[entityID] ?? "Z_ENT\(entityID)"

            var rowExists = false
            if modelEntities.contains(entity) {
                if existingKeys[entity] == nil {
                    var keys = Set<Int64>()
                    try db.query("SELECT Z_PK FROM \(SQLiteReadOnly.quoted("Z" + entity.uppercased()))", operation: "entityKeys") { keyRow throws(LegacyStoreError) in
                        if let key = keyRow.int(0) { keys.insert(key) }
                    }
                    existingKeys[entity] = keys
                }
                rowExists = existingKeys[entity]?.contains(pk) ?? false
            }

            var archives: [Data] = []
            if let column = inlineSystemFieldsColumn, let blob = row.blob(column) { archives.append(blob) }
            for asset in assetColumns {
                if let blob = row.blob(asset.inline) { archives.append(blob) }
                if let column = asset.external, let blob = row.blob(column),
                   let data = externalBinaryData(blob, directory: externalDirectory) {
                    archives.append(data)
                }
            }
            let record = archives.lazy.compactMap { decodeRecord($0) }.first { $0.recordID.recordName == recordName }

            records.append(LegacyMirrorEvidenceRecord(
                recordName: recordName,
                recordType: record?.recordType ?? "CD_\(entity)",
                entity: entity,
                pk: pk,
                changeTag: record?.recordChangeTag,
                zoneName: zoneColumn.flatMap { row.int($0) }.flatMap { zoneNames[$0] }
                    ?? record?.recordID.zoneID.zoneName,
                rowExists: rowExists,
                needsUpload: needsUploadColumn.flatMap { row.int($0) }.map { $0 != 0 } ?? false,
                needsCloudDelete: needsCloudDeleteColumn.flatMap { row.int($0) }.map { $0 != 0 } ?? false))
        }

        guard !records.isEmpty else { return .noRecordMetadata(entityRowCount: entityRowCount) }
        try writeEvidence(records, to: fileURL)
        return .records(count: records.count)
    }

    private static func writeEvidence(_ records: [LegacyMirrorEvidenceRecord], to fileURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for record in records {
            data.append(try encoder.encode(record))
            data.append(0x0A)
        }
        let staging = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).partial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileIO.write(data, to: staging)
        try FileIO.moveIntoPlace(staging, at: fileURL)
    }

    // MARK: - Archives

    /// A stored CKRecord archive: optionally LZFSE-compressed, either the
    /// record as the archive's root object or its system fields written
    /// straight into the coder (`encodeSystemFields(with:)`).
    static func decodeRecord(_ stored: Data) -> CKRecord? {
        var data = stored
        if data.starts(with: [0x62, 0x76, 0x78]) { // "bvx": an LZFSE block
            guard let decompressed = try? (data as NSData).decompressed(using: .lzfse) as Data else { return nil }
            data = decompressed
        }
        if let record = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: data) {
            return record
        }
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    /// Core Data's external-storage column: a leading 1 means the bytes
    /// follow inline, a leading 2 means a file name in the store's
    /// `_EXTERNAL_DATA` directory follows.
    static func externalBinaryData(_ column: Data, directory: URL) -> Data? {
        guard let marker = column.first else { return nil }
        let rest = column.dropFirst()
        switch marker {
        case 1:
            return Data(rest)
        case 2:
            let nameBytes = rest.prefix { $0 != 0 }
            guard let name = String(data: Data(nameBytes), encoding: .utf8), !name.isEmpty,
                  !name.contains("/") else { return nil }
            return try? Data(contentsOf: directory.appendingPathComponent(name))
        default:
            return nil
        }
    }

    static func externalDataDirectory(forStoreAt url: URL) -> URL {
        let base = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent()
            .appendingPathComponent(".\(base)_SUPPORT", isDirectory: true)
            .appendingPathComponent("_EXTERNAL_DATA", isDirectory: true)
    }
}
