//
//  ManifestWriter.swift
//  LegacyStoreKit
//
//  Writes a manifest directory: `manifest.json` plus one `<Entity>.ndjson`
//  per entity of the version's model, every row ascending by `_pk`, read
//  generically through a read-only Core Data stack. Output goes to a hidden
//  sibling directory first and is renamed into place only when complete.
//

@preconcurrency import CoreData
import Foundation

enum ManifestWriter {
    /// Rows fetched per Core Data round trip.
    static let pageSize = 1_000

    static func write(storeAt url: URL, version: LegacySchemaVersion, to directory: URL) throws -> LegacyManifestSummary {
        let found = try LegacySourceVersion.detect(storeAt: url)
        guard found == version else { throw LegacyStoreError.versionMismatch(expected: version, found: found) }

        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: directory.path) else { throw LegacyStoreError.destinationExists }
        let staging = directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent).partial-\(UUID().uuidString)", isDirectory: true)
        try FileIO.createDirectory(staging)
        defer { try? fileManager.removeItem(at: staging) }

        let model = LegacySchemas.managedObjectModel(for: version)
        let store = try ReadOnlyCoreDataStore(url: url, model: model)
        defer { store.close() }
        let sqlite = try SQLiteReadOnly(url: url)
        let tables = try sqlite.tableNames()

        let entities = model.entities.sorted { ($0.name ?? "") < ($1.name ?? "") }
        let destinationIDs = try identifierMaps(for: entities, context: store.context)

        var manifests: [LegacyEntityManifest] = []
        for entity in entities {
            let name = entity.name ?? ""
            let table = ModelDescription.tableName(of: entity)
            guard tables.contains(table) else { throw LegacyStoreError.missingTable(entity: name) }
            let file = "\(name).ndjson"
            let rowCount = try writeRows(
                of: entity, context: store.context, destinationIDs: destinationIDs,
                to: staging.appendingPathComponent(file))
            let rawCount = try sqlite.count(table: table)
            guard rowCount == rawCount else {
                throw LegacyStoreError.countMismatch(entity: name, reflected: rowCount, raw: rawCount)
            }
            manifests.append(LegacyEntityManifest(
                name: name, table: table, file: file, rowCount: rowCount, rawCount: rawCount,
                attributes: try ModelDescription.attributeManifests(of: entity),
                relationships: ModelDescription.relationshipManifests(of: entity)))
        }

        let summary = LegacyManifestSummary(schemaVersion: version, entities: manifests)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileIO.write(try encoder.encode(summary), to: staging.appendingPathComponent(LegacyManifestSummary.fileName))
        try FileIO.moveIntoPlace(staging, at: directory)
        return summary
    }

    /// `Z_PK` to `id` for every entity a to-one relationship points at, so a
    /// reference carries the target's UUID without faulting the target.
    private static func identifierMaps(
        for entities: [NSEntityDescription], context: NSManagedObjectContext
    ) throws -> [String: [Int64: UUID]] {
        let destinations = Set(entities.flatMap { entity in
            entity.relationshipsByName.values.filter { !$0.isToMany }.compactMap { $0.destinationEntity?.name }
        })
        var maps: [String: [Int64: UUID]] = [:]
        for name in destinations.sorted() {
            guard let entity = entities.first(where: { $0.name == name }),
                  entity.attributesByName["id"]?.attributeType == .UUIDAttributeType else {
                maps[name] = [:]
                continue
            }
            maps[name] = try context.performAndWait {
                var map: [Int64: UUID] = [:]
                let request = NSFetchRequest<NSDictionary>(entityName: name)
                request.resultType = .dictionaryResultType
                request.includesSubentities = false
                request.propertiesToFetch = [objectIDDescription(), "id"]
                let rows: [NSDictionary]
                do { rows = try context.fetch(request) } catch { throw fetchError(error, entity: name) }
                for row in rows {
                    guard let objectID = row[objectIDKey] as? NSManagedObjectID else { continue }
                    map[try ModelDescription.primaryKey(of: objectID, entity: name)] = row["id"] as? UUID
                }
                context.reset()
                return map
            }
        }
        return maps
    }

    private static func writeRows(
        of entity: NSEntityDescription, context: NSManagedObjectContext,
        destinationIDs: [String: [Int64: UUID]], to file: URL
    ) throws -> Int {
        let name = entity.name ?? ""
        let attributes = try ModelDescription.sortedAttributes(of: entity).map {
            ($0, try ModelDescription.attributeType($0, entity: name))
        }
        let toOne = ModelDescription.sortedRelationships(of: entity).filter { !$0.isToMany }

        let output = try FileIO.createFile(file)
        defer { try? output.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        return try context.performAndWait {
            let idRequest = NSFetchRequest<NSManagedObjectID>(entityName: name)
            idRequest.resultType = .managedObjectIDResultType
            idRequest.includesSubentities = false
            let objectIDs: [NSManagedObjectID]
            do { objectIDs = try context.fetch(idRequest) } catch { throw fetchError(error, entity: name) }
            let ordered = try objectIDs
                .map { (try ModelDescription.primaryKey(of: $0, entity: name), $0) }
                .sorted { $0.0 < $1.0 }

            var written = 0
            var start = 0
            while start < ordered.count {
                let page = ordered[start..<min(start + pageSize, ordered.count)]
                start += pageSize
                try autoreleasepool {
                    let request = NSFetchRequest<NSDictionary>(entityName: name)
                    request.resultType = .dictionaryResultType
                    request.includesSubentities = false
                    request.predicate = NSPredicate(format: "self IN %@", page.map(\.1))
                    request.propertiesToFetch = [objectIDDescription()] + attributes.map(\.0) + toOne
                    let rows: [NSDictionary]
                    do { rows = try context.fetch(request) } catch { throw fetchError(error, entity: name) }

                    var lines: [(Int64, Data)] = []
                    lines.reserveCapacity(rows.count)
                    for row in rows {
                        guard let objectID = row[objectIDKey] as? NSManagedObjectID else {
                            throw LegacyStoreError.fetchFailed(entity: name, domain: "LegacyStoreKit.objectID", code: 2)
                        }
                        let pk = try ModelDescription.primaryKey(of: objectID, entity: name)
                        var values: [String: LegacyValue] = [:]
                        for (attribute, type) in attributes {
                            values[attribute.name] = try ModelDescription.value(
                                row[attribute.name], type: type, entity: name, attribute: attribute.name)
                        }
                        for relationship in toOne {
                            if let target = row[relationship.name] as? NSManagedObjectID {
                                let destination = relationship.destinationEntity?.name ?? ""
                                let targetPK = try ModelDescription.primaryKey(of: target, entity: destination)
                                values[relationship.name] = .reference(pk: targetPK, id: destinationIDs[destination]?[targetPK])
                            } else {
                                values[relationship.name] = .null
                            }
                        }
                        lines.append((pk, try encoder.encode(ManifestRowLine(pk: pk, values: values))))
                    }
                    guard lines.count == page.count else {
                        throw LegacyStoreError.countMismatch(entity: name, reflected: lines.count, raw: page.count)
                    }
                    var chunk = Data()
                    for (_, line) in lines.sorted(by: { $0.0 < $1.0 }) {
                        chunk.append(line)
                        chunk.append(0x0A)
                    }
                    try FileIO.append(chunk, to: output)
                    written += lines.count
                    context.reset()
                }
            }
            return written
        }
    }

    private static let objectIDKey = "__objectID"

    private static func objectIDDescription() -> NSExpressionDescription {
        let description = NSExpressionDescription()
        description.name = objectIDKey
        description.expression = NSExpression.expressionForEvaluatedObject()
        description.expressionResultType = .objectIDAttributeType
        return description
    }

    private static func fetchError(_ error: any Error, entity: String) -> any Error {
        if error is LegacyStoreError { return error }
        let (domain, code) = LegacyStoreError.frameworkCode(error)
        return LegacyStoreError.fetchFailed(entity: entity, domain: domain, code: code)
    }
}

/// One NDJSON line: `_pk` then every property, keys sorted. Attribute names
/// start lowercase, so `_pk` sorts first.
struct ManifestRowLine: Codable {
    var pk: Int64
    var values: [String: LegacyValue]

    struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static let pkKey = "_pk"

    init(pk: Int64, values: [String: LegacyValue]) {
        self.pk = pk
        self.values = values
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(pk, forKey: Key(stringValue: Self.pkKey))
        for (name, value) in values {
            try container.encode(value, forKey: Key(stringValue: name))
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        var pk: Int64?
        var values: [String: LegacyValue] = [:]
        for key in container.allKeys {
            if key.stringValue == Self.pkKey {
                pk = try container.decode(Int64.self, forKey: key)
            } else if try container.decodeNil(forKey: key) {
                values[key.stringValue] = .null
            } else {
                values[key.stringValue] = try container.decode(LegacyValue.self, forKey: key)
            }
        }
        guard let pk else {
            throw DecodingError.keyNotFound(Key(stringValue: Self.pkKey), .init(
                codingPath: decoder.codingPath, debugDescription: "Row without _pk"))
        }
        self.pk = pk
        self.values = values
    }
}
