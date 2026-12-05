//
//  ModelDescription.swift
//  LegacyStoreKit
//
//  Turns Core Data model descriptions into the contract's manifest types and
//  stored values into `LegacyValue`s.
//

@preconcurrency import CoreData
import Foundation

enum ModelDescription {
    static func tableName(of entity: NSEntityDescription) -> String {
        "Z" + (entity.name ?? "").uppercased()
    }

    static func attributeType(_ attribute: NSAttributeDescription, entity: String) throws -> LegacyAttributeType {
        switch attribute.attributeType {
        case .booleanAttributeType: return .bool
        case .integer16AttributeType: return .int16
        case .integer32AttributeType: return .int32
        case .integer64AttributeType: return .int64
        case .doubleAttributeType: return .double
        case .dateAttributeType: return .date
        case .stringAttributeType: return .string
        case .UUIDAttributeType: return .uuid
        case .binaryDataAttributeType: return .binary
        default: throw LegacyStoreError.unsupportedAttribute(entity: entity, attribute: attribute.name)
        }
    }

    /// The default every row migrated into this attribute receives. A
    /// non-optional `UUID` or `Date` default is an expression evaluated when
    /// the model is built, so its value is unknowable outside that process.
    static func defaultValue(of attribute: NSAttributeDescription, entity: String) throws -> LegacyDefault {
        let type = try attributeType(attribute, entity: entity)
        guard let raw = attribute.defaultValue else { return .value(.null) }
        if type == .uuid || type == .date { return .uniformUnspecified }
        return .value(try value(raw, type: type, entity: entity, attribute: attribute.name))
    }

    static func value(_ raw: Any?, type: LegacyAttributeType, entity: String, attribute: String) throws -> LegacyValue {
        guard let raw, !(raw is NSNull) else { return .null }
        switch type {
        case .bool:
            if let number = raw as? NSNumber { return .bool(number.boolValue) }
        case .int16, .int32, .int64:
            if let number = raw as? NSNumber { return .int(number.int64Value) }
        case .double:
            if let number = raw as? NSNumber { return .double(number.doubleValue.bitPattern) }
        case .date:
            if let date = raw as? Date { return .date(date.timeIntervalSinceReferenceDate.bitPattern) }
        case .string:
            if let string = raw as? String { return .string(string) }
        case .uuid:
            if let uuid = raw as? UUID { return .uuid(uuid) }
            if let uuid = raw as? NSUUID { return .uuid(uuid as UUID) }
        case .binary:
            if let data = raw as? Data { return .data(data) }
        }
        throw LegacyStoreError.unsupportedAttribute(entity: entity, attribute: attribute)
    }

    static func deleteRuleName(_ rule: NSDeleteRule) -> String {
        switch rule {
        case .nullifyDeleteRule: "nullify"
        case .cascadeDeleteRule: "cascade"
        case .denyDeleteRule: "deny"
        case .noActionDeleteRule: "noAction"
        @unknown default: "unknown"
        }
    }

    static func sortedAttributes(of entity: NSEntityDescription) -> [NSAttributeDescription] {
        entity.attributesByName.values.filter { !$0.isTransient }.sorted { $0.name < $1.name }
    }

    static func sortedRelationships(of entity: NSEntityDescription) -> [NSRelationshipDescription] {
        entity.relationshipsByName.values.sorted { $0.name < $1.name }
    }

    static func attributeManifests(of entity: NSEntityDescription) throws -> [LegacyAttributeManifest] {
        let name = entity.name ?? ""
        return try sortedAttributes(of: entity).map { attribute in
            LegacyAttributeManifest(
                name: attribute.name,
                type: try attributeType(attribute, entity: name),
                isOptional: attribute.isOptional,
                defaultValue: try defaultValue(of: attribute, entity: name))
        }
    }

    static func relationshipManifests(of entity: NSEntityDescription) -> [LegacyRelationshipManifest] {
        sortedRelationships(of: entity).map { relationship in
            LegacyRelationshipManifest(
                name: relationship.name,
                destination: relationship.destinationEntity?.name ?? "",
                isToMany: relationship.isToMany,
                inverse: relationship.inverseRelationship?.name,
                deleteRule: deleteRuleName(relationship.deleteRule))
        }
    }

    /// `Z_PK` of a permanent object ID (`x-coredata://<store>/<Entity>/p<pk>`).
    static func primaryKey(of objectID: NSManagedObjectID, entity: String) throws -> Int64 {
        let component = objectID.uriRepresentation().lastPathComponent
        guard !objectID.isTemporaryID, component.hasPrefix("p"), let pk = Int64(component.dropFirst()) else {
            throw LegacyStoreError.fetchFailed(entity: entity, domain: "LegacyStoreKit.objectID", code: 1)
        }
        return pk
    }
}

/// A store opened read-only through Core Data with one version's model.
final class ReadOnlyCoreDataStore {
    let coordinator: NSPersistentStoreCoordinator
    let context: NSManagedObjectContext
    private var store: NSPersistentStore?

    init(url: URL, model: NSManagedObjectModel) throws {
        coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        do {
            store = try coordinator.addPersistentStore(
                type: .sqlite, at: url,
                options: [
                    NSReadOnlyPersistentStoreOption: true,
                    // The released app opened the store with history on; matching it
                    // keeps Core Data from treating this open as a configuration change.
                    NSPersistentHistoryTrackingKey: true,
                    NSMigratePersistentStoresAutomaticallyOption: false,
                    NSInferMappingModelAutomaticallyOption: false,
                ])
        } catch {
            let (domain, code) = LegacyStoreError.frameworkCode(error)
            throw LegacyStoreError.loadFailed(domain: domain, code: code)
        }
        context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        context.undoManager = nil
    }

    func close() {
        let context = self.context
        context.performAndWait { context.reset() }
        if let store {
            try? coordinator.remove(store)
            self.store = nil
        }
    }

    deinit { close() }
}
