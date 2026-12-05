//
//  LegacySourceVersion.swift
//  LegacyStoreKit
//
//  Which released schema a store was written at: its metadata's
//  `NSStoreModelVersionHashes` against each version's
//  `NSManagedObjectModel.makeManagedObjectModel(for: VN.models)`, the form
//  main used (AppDelegate+Persistence.swift, CloudKit schema initializer).
//

import CoreData
import Foundation
import SwiftData
import Synchronization

enum LegacySchemas {
    static func versionedSchema(_ version: LegacySchemaVersion) -> any VersionedSchema.Type {
        switch version {
        case .v14: TravelLogSchemaV14.self
        case .v15: TravelLogSchemaV15.self
        case .v16: TravelLogSchemaV16.self
        case .v17: TravelLogSchemaV17.self
        case .v18: TravelLogSchemaV18.self
        case .v19: TravelLogSchemaV19.self
        case .v20: TravelLogSchemaV20.self
        case .v21: TravelLogSchemaV21.self
        }
    }

    /// One Core Data model per version for the life of the process. Core Data
    /// warns when several models claim one entity class, and a model is
    /// immutable once a coordinator has used it.
    private static let models = Mutex<[LegacySchemaVersion: ModelBox]>([:])

    private final class ModelBox: @unchecked Sendable {
        let model: NSManagedObjectModel
        init(_ model: NSManagedObjectModel) { self.model = model }
    }

    static func managedObjectModel(for version: LegacySchemaVersion) -> NSManagedObjectModel {
        models.withLock { cache in
            if let box = cache[version] { return box.model }
            guard let model = NSManagedObjectModel.makeManagedObjectModel(for: versionedSchema(version).models) else {
                // The schemas are compiled into this module; no input can make this fail.
                preconditionFailure("No Core Data model for \(version)")
            }
            cache[version] = ModelBox(model)
            return model
        }
    }

    static func versionHashes(for version: LegacySchemaVersion) -> [String: Data] {
        managedObjectModel(for: version).entityVersionHashesByName
    }

    /// The version whose entity hashes equal `hashes`, or nil.
    static func version(matching hashes: [String: Data]) -> LegacySchemaVersion? {
        // Newest first: should two versions ever share hashes, SwiftData's
        // plan would treat the store as the later one too.
        LegacySchemaVersion.allCases.reversed().first { versionHashes(for: $0) == hashes }
    }
}

enum LegacySourceVersion {
    /// Reads the store's metadata without opening it for writing and matches
    /// its entity version hashes.
    static func detect(storeAt url: URL) throws(LegacyStoreError) -> LegacySchemaVersion {
        let hashes = try storedVersionHashes(storeAt: url)
        guard let version = LegacySchemas.version(matching: hashes) else { throw .unknownSchema }
        return version
    }

    static func storedVersionHashes(storeAt url: URL) throws(LegacyStoreError) -> [String: Data] {
        guard FileManager.default.fileExists(atPath: url.path) else { throw .storeMissing }
        let metadata: [String: Any]
        do {
            metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                type: .sqlite, at: url, options: [NSReadOnlyPersistentStoreOption: true])
        } catch {
            let (domain, code) = LegacyStoreError.frameworkCode(error)
            throw .unreadableMetadata(domain: domain, code: code)
        }
        guard let hashes = metadata[NSStoreModelVersionHashesKey] as? [String: Data] else {
            throw .unknownSchema
        }
        return hashes
    }
}
