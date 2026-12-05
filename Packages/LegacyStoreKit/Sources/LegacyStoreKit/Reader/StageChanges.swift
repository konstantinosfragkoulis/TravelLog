//
//  StageChanges.swift
//  LegacyStoreKit
//
//  What migrating a store from one version to V21 does to its rows, computed
//  from the two Core Data models: entities and properties added, removed or
//  renamed (`renamingIdentifier`), and attributes whose stored shape changed.
//

import CoreData
import Foundation

enum StageChanges {
    static func changes(from version: LegacySchemaVersion) -> [LegacyEntityChange] {
        let source = LegacySchemas.managedObjectModel(for: version).entitiesByName
        let target = LegacySchemas.managedObjectModel(for: .latest).entitiesByName
        var changes: [LegacyEntityChange] = []

        for name in Set(source.keys).subtracting(target.keys).sorted() {
            changes.append(.entityRemoved(entity: name))
        }
        for name in Set(target.keys).subtracting(source.keys).sorted() {
            changes.append(.entityAdded(entity: name))
        }
        for name in Set(source.keys).intersection(target.keys).sorted() {
            guard let old = source[name], let new = target[name] else { continue }
            changes += attributeChanges(entity: name, old: old, new: new)
            changes += relationshipChanges(entity: name, old: old, new: new)
        }
        return changes
    }

    private static func attributeChanges(
        entity: String, old: NSEntityDescription, new: NSEntityDescription
    ) -> [LegacyEntityChange] {
        let oldAttributes = old.attributesByName.filter { !$0.value.isTransient }
        let newAttributes = new.attributesByName.filter { !$0.value.isTransient }
        var matchedOld = Set<String>()
        var changes: [LegacyEntityChange] = []

        for name in newAttributes.keys.sorted() {
            guard let attribute = newAttributes[name] else { continue }
            if let previous = oldAttributes[name] {
                matchedOld.insert(name)
                if !sameStoredShape(previous, attribute) {
                    changes.append(.attributeChanged(entity: entity, attribute: name))
                }
            } else if let renamedFrom = attribute.renamingIdentifier, renamedFrom != name,
                      let previous = oldAttributes[renamedFrom] {
                matchedOld.insert(renamedFrom)
                changes.append(.attributeRenamed(entity: entity, from: renamedFrom, to: name))
                if !sameStoredShape(previous, attribute) {
                    changes.append(.attributeChanged(entity: entity, attribute: name))
                }
            } else {
                // A type outside the contract is reported as changed, so the
                // stage verifier fails closed instead of guessing a default.
                guard let type = try? ModelDescription.attributeType(attribute, entity: entity),
                      let defaultValue = try? ModelDescription.defaultValue(of: attribute, entity: entity) else {
                    changes.append(.attributeChanged(entity: entity, attribute: name))
                    continue
                }
                changes.append(.attributeAdded(entity: entity, attribute: name, type: type, defaultValue: defaultValue))
            }
        }
        for name in Set(oldAttributes.keys).subtracting(matchedOld).sorted() {
            changes.append(.attributeRemoved(entity: entity, attribute: name))
        }
        return changes
    }

    private static func relationshipChanges(
        entity: String, old: NSEntityDescription, new: NSEntityDescription
    ) -> [LegacyEntityChange] {
        let oldNames = Set(old.relationshipsByName.keys)
        let newNames = Set(new.relationshipsByName.keys)
        return newNames.subtracting(oldNames).sorted().map { .relationshipAdded(entity: entity, relationship: $0) }
            + oldNames.subtracting(newNames).sorted().map { .relationshipRemoved(entity: entity, relationship: $0) }
    }

    private static func sameStoredShape(_ a: NSAttributeDescription, _ b: NSAttributeDescription) -> Bool {
        a.attributeType == b.attributeType && a.isOptional == b.isOptional
    }
}
