//
//  SyntheticLegacyStore.swift
//  LegacyStoreKit
//
//  DEBUG only: writes a store at any released schema, filled with made-up
//  rows, for tests that run before (or without) real-build fixtures. SwiftData
//  creates the file at the version, exactly as the released app did; Core
//  Data then inserts rows generically through the version's model.
//

#if DEBUG
public import Foundation
@preconcurrency import CoreData
import SwiftData

public enum SyntheticLegacyStore {
    /// Creates a store at `url` (which must not exist) at `version` with
    /// `rowsPerEntity` rows in every entity, and returns the row count per
    /// entity. Values derive from entity, attribute and row index only.
    /// Every third optional is nil; every fourth stay has no trip.
    @discardableResult
    public static func make(at url: URL, version: LegacySchemaVersion, rowsPerEntity: Int = 4) throws -> [String: Int] {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw LegacyStoreError.destinationExists }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        try autoreleasepool {
            let schema = Schema(versionedSchema: LegacySchemas.versionedSchema(version))
            let container = try ModelContainer(
                for: schema, configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)])
            _ = container.configurations
        }

        let model = LegacySchemas.managedObjectModel(for: version)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            type: .sqlite, at: url, options: [NSPersistentHistoryTrackingKey: true])
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator

        return try context.performAndWait {
            var counts: [String: Int] = [:]
            var objects: [String: [NSManagedObject]] = [:]
            let entities = model.entities.sorted { ($0.name ?? "") < ($1.name ?? "") }
            for entity in entities {
                let name = entity.name ?? ""
                var made: [NSManagedObject] = []
                for row in 0..<rowsPerEntity {
                    let object = NSManagedObject(entity: entity, insertInto: context)
                    for attribute in ModelDescription.sortedAttributes(of: entity) {
                        object.setValue(value(for: attribute, entity: name, row: row), forKey: attribute.name)
                    }
                    made.append(object)
                }
                objects[name] = made
                counts[name] = rowsPerEntity
            }
            for entity in entities {
                for relationship in ModelDescription.sortedRelationships(of: entity) where !relationship.isToMany {
                    let targets = objects[relationship.destinationEntity?.name ?? ""] ?? []
                    guard !targets.isEmpty else { continue }
                    for (row, object) in (objects[entity.name ?? ""] ?? []).enumerated() where row % 4 != 3 {
                        object.setValue(targets[row % targets.count], forKey: relationship.name)
                    }
                }
            }
            try context.save()
            return counts
        }
    }

    /// A made-up value for one cell; nil for every third row of an optional.
    static func value(for attribute: NSAttributeDescription, entity: String, row: Int) -> Any? {
        if attribute.isOptional && row % 3 == 2 { return nil }
        let salt = abs((entity + "." + attribute.name).utf8.reduce(0) { $0 &* 31 &+ Int($1) }) % 997
        switch attribute.attributeType {
        case .booleanAttributeType: return NSNumber(value: (row + salt) % 2 == 0)
        case .integer16AttributeType, .integer32AttributeType, .integer64AttributeType:
            return NSNumber(value: row * 7 + salt % 100)
        case .doubleAttributeType: return NSNumber(value: Double(row) + Double(salt % 50) / 10)
        case .dateAttributeType: return Date(timeIntervalSinceReferenceDate: 790_000_000 + Double(row * 3_600 + salt))
        case .stringAttributeType: return "\(entity) \(attribute.name) \(row)"
        case .UUIDAttributeType:
            var bytes = [UInt8](repeating: 0, count: 16)
            bytes[0] = 0x5E
            bytes[1] = UInt8(salt & 0xFF)
            bytes[2] = UInt8((salt >> 8) & 0xFF)
            bytes[15] = UInt8(row & 0xFF)
            bytes[14] = UInt8((row >> 8) & 0xFF)
            bytes[6] = 0x40
            bytes[8] = 0x80
            return NSUUID(uuidBytes: bytes)
        case .binaryDataAttributeType: return Data("\(entity).\(attribute.name).\(row)".utf8)
        default: return attribute.defaultValue
        }
    }
}
#endif
