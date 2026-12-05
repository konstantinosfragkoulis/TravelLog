//
//  StoreRelations.swift
//  TravelLog
//
//  The two relationships (Stay.trip <-> Trip.stays, TripTitleVariant.trip <->
//  Trip.localizedTitles) are a UUID column on the child, tracked like any
//  field. These helpers keep both sides in step like SwiftData's inverses
//  did: through the context when there is one, through the objects
//  themselves before insertion, inserting the other side when only one side
//  is in a context. Delete rules run in `ModelContext.save()`.
//

import CryptoKit
import Foundation

/// Every stored model type, and the relationships between them.
nonisolated enum StoreModelTypes {
    static let all: [any PersistentModel.Type] = [
        LocationPing.self, Stay.self, Trip.self, TripTitleVariant.self, Home.self, TemporaryHome.self,
        RoutinePlace.self, HexVisit.self, HiddenPhoto.self, PinnedPhoto.self, PhotoImportState.self,
        YearWrapped.self, PlannedTrip.self, HomeAreaOverride.self, Visit.self,
    ]

    static let relations: [StoreRelation] = [
        .make("Trip.stays", parent: Trip.self, child: Stay.self, reference: \._tripRef, rule: .nullify,
              children: \Trip.stays, toParent: \Stay.trip),
        .make("Trip.localizedTitles", parent: Trip.self, child: TripTitleVariant.self, reference: \._tripRef,
              rule: .cascade, children: \Trip.localizedTitles, toParent: \TripTitleVariant.trip),
    ]

    private static let byName: [String: any PersistentModel.Type] = {
        var map: [String: any PersistentModel.Type] = [:]
        for type in all { map[type.entityName] = type }
        return map
    }()

    static func type(named entity: String) -> (any PersistentModel.Type)? { byName[entity] }
}

nonisolated extension PersistentModel {
    static var tableName: String { table.tableName }
}

/// A to-many/to-one pair stored as a UUID column on the child.
nonisolated struct StoreRelation: @unchecked Sendable {
    enum DeleteRule: Sendable {
        /// Deleting the parent deletes the children.
        case cascade
        /// Deleting the parent clears the children's reference.
        case nullify
    }

    let name: String
    let parentEntity: String
    let childEntity: String
    let childTable: String
    let column: String
    let columnIndex: Int
    let deleteRule: DeleteRule
    let isChild: (any PersistentModel) -> Bool
    /// The child's current reference.
    let reference: (any PersistentModel) -> UUID?
    /// The reference as stored (its original when changed).
    let storedReference: (any PersistentModel) -> SQLValue
    /// Sets the reference; `asLoad` doesn't dirty the child.
    let setReference: (any PersistentModel, UUID?, _ asLoad: Bool) -> Void
    /// The parent's children (stored, pending and followed).
    let loadChildren: (ModelContext, any PersistentModel) throws -> [any PersistentModel]
    /// The parent's to-many property (`relationshipKeyPathsForPrefetching`).
    let childrenKeyPath: AnyKeyPath
    /// Loads the children of many parents in one query into the context's cache.
    let prefetchChildren: (ModelContext, [any PersistentModel]) throws -> Void
    /// Tells observers of the child's to-one property that its parent changed.
    let notifyParentChanged: (any PersistentModel) -> Void

    static func make<P: PersistentModel, C: PersistentModel>(
        _ name: String, parent: P.Type, child: C.Type, reference: ReferenceWritableKeyPath<C, UUID?>, rule: DeleteRule,
        children childrenKeyPath: KeyPath<P, [C]?>, toParent parentKeyPath: KeyPath<C, P?>
    ) -> StoreRelation {
        guard let index = C.table.column(for: reference) else { preconditionFailure("\(name): no column") }
        let column = C.table.columns[index].name
        return StoreRelation(
            name: name, parentEntity: P.entityName, childEntity: C.entityName, childTable: C.table.tableName,
            column: column, columnIndex: index, deleteRule: rule,
            isChild: { $0 is C },
            reference: { ($0 as? C)?[keyPath: reference] },
            storedReference: { object in
                guard let child = object as? C else { return .null }
                return child.persistentBackingData.originals[index] ?? child[keyPath: reference].sqlValue
            },
            setReference: { object, value, asLoad in
                guard let child = object as? C else { return }
                let backing = child.persistentBackingData
                let wasLoading = backing.isLoading
                if asLoad { backing.isLoading = true }
                child[keyPath: reference] = value
                backing.isLoading = wasLoading
            },
            loadChildren: { context, parent in
                try context.children(
                    C.self, column: column, parent: parent, parentEntity: P.entityName, reference: reference,
                    relation: name)
            },
            childrenKeyPath: childrenKeyPath,
            prefetchChildren: { context, parents in
                try context.prefetchChildren(
                    C.self, column: column, parents: parents, parentEntity: P.entityName, reference: reference,
                    relation: name)
            },
            notifyParentChanged: { object in
                guard let child = object as? C else { return }
                child.persistentBackingData.registrar.withMutation(of: child, keyPath: parentKeyPath) {}
            })
    }
}

nonisolated enum StoreRelations {
    /// The parent a child's reference means: an unattached linked parent, or
    /// the live object holding that UUID; nil for none (or a dangling UUID).
    static func parent<C: PersistentModel, P: PersistentModel>(of child: C, id: UUID?, as type: P.Type) -> P? {
        guard let id else { return nil }
        let backing = child.persistentBackingData
        if let pending = backing.pendingRelated.lazy.compactMap({ $0 as? P }).first(where: { $0.id == id }) {
            return pending
        }
        guard let context = backing.context else { return nil }
        do {
            return try context.object(P.self, withID: id)
        } catch {
            // Last-known value; the context refuses saves until rolled back.
            context.noteReadFailure(error)
            return context.lastKnownObject(P.self, withID: id)
        }
    }

    /// Points a child at `parent` (nil unlinks), keeping the inverse side and
    /// both contexts in step. The reference is a tracked field: saved,
    /// rolled back and logged like any other.
    static func setParent<C: PersistentModel, P: PersistentModel>(
        _ child: C, to parent: P?,
        reference: ReferenceWritableKeyPath<C, UUID?>,
        relation: KeyPath<C, P?>, inverse: KeyPath<P, [C]?>, relationName: String
    ) {
        let old = Self.parent(of: child, id: child[keyPath: reference], as: P.self)
        let childBacking = child.persistentBackingData
        childBacking.registrar.withMutation(of: child, keyPath: relation) {
            child[keyPath: reference] = parent?.id
        }
        // Drop stale unattached links.
        childBacking.pendingRelated.removeAll { ($0 as? P).map { $0 !== parent } ?? false }
        if let old, old !== parent {
            old.persistentBackingData.unattachedChildren[relationName]?.removeAll { $0 === child }
        }
        if let parent {
            let parentBacking = parent.persistentBackingData
            if childBacking.context == nil || parentBacking.context == nil {
                if !childBacking.pendingRelated.contains(where: { $0 === parent }) {
                    childBacking.pendingRelated.append(parent)
                }
                var children = parentBacking.unattachedChildren[relationName] ?? []
                if !children.contains(where: { $0 === child }) { children.append(child) }
                parentBacking.unattachedChildren[relationName] = children
            }
            if let context = childBacking.context, parentBacking.context == nil {
                context.insert(parent)
            } else if let context = parentBacking.context, childBacking.context == nil {
                context.insert(child)
            }
            if childBacking.context != nil, parentBacking.context != nil {
                childBacking.pendingRelated.removeAll { $0 === parent }
                parentBacking.unattachedChildren[relationName]?.removeAll { $0 === child }
            }
            if let context = childBacking.context, parentBacking.context === context {
                context.bindParent(child, to: parent, relation: relationName)
            }
            parentBacking.registrar.withMutation(of: parent, keyPath: inverse) {}
        }
        if let old, old !== parent {
            old.persistentBackingData.registrar.withMutation(of: old, keyPath: inverse) {}
        }
    }

    /// The children whose reference means `parent` now.
    static func children<P: PersistentModel, C: PersistentModel>(
        of parent: P, as type: C.Type, column: String, reference: KeyPath<C, UUID?>, relationName: String
    ) -> [C] {
        let backing = parent.persistentBackingData
        let unattached = (backing.unattachedChildren[relationName] ?? []).compactMap { $0 as? C }
            .filter { $0[keyPath: reference] == parent.id }
        guard let context = backing.context, !parent.isDeleted else { return unattached }
        var result: [C]
        do {
            result = try context.children(
                C.self, column: column, parent: parent, parentEntity: P.entityName, reference: reference,
                relation: relationName)
        } catch {
            // Last-known value; the context refuses saves until rolled back.
            context.noteReadFailure(error)
            result = context.lastKnownChildren(C.self, relation: relationName, of: parent) ?? []
        }
        for child in unattached where !result.contains(where: { $0 === child }) { result.append(child) }
        return result
    }

    /// Replaces a parent's children: unlinks the ones not in `newChildren`,
    /// links the rest.
    static func setChildren<P: PersistentModel, C: PersistentModel>(
        of parent: P, to newChildren: [C], current: [C], reference: KeyPath<C, UUID?>, link: (C, P?) -> Void
    ) {
        let keep = Set(newChildren.map { ObjectIdentifier($0) })
        let linked = Set(current.map { ObjectIdentifier($0) })
        for child in current where !keep.contains(ObjectIdentifier(child)) && child[keyPath: reference] == parent.id {
            link(child, nil)
        }
        for child in newChildren where !linked.contains(ObjectIdentifier(child)) || child[keyPath: reference] != parent.id {
            link(child, parent)
        }
    }
}

/// Deterministic ids for rows with a natural key (one HexVisit per H3 cell,
/// one YearWrapped per year): every device mints the same UUID, so sync
/// and restore converge instead of duplicating. UUIDv5 (SHA-1) of
/// "<Entity>/<key>" in TravelLog's namespace.
nonisolated enum NaturalKey {
    static let namespace = UUID(uuidString: "5B0E5C2A-3D4F-4E61-9A7B-1C2D3E4F5A6B")!

    static func id(entity: String, key: String) -> UUID {
        var data = withUnsafeBytes(of: namespace.uuid) { Data($0) }
        data.append(contentsOf: Array("\(entity)/\(key)".utf8))
        var bytes = Array(Insecure.SHA1.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
