//
//  ModelContext.swift
//  TravelLog
//
//  A unit of work over the store, shaped like SwiftData's ModelContext.
//
//  Identity: one object per row (`pk`) per context. Objects get their row
//  number at insert, so a PersistentIdentifier never changes after insert.
//  The model's `id` UUID is an ordinary (unique) column and may change.
//
//  Unsaved work: inserts, field changes (relationships included) and deletes
//  are visible to this context's fetches and to no other context until
//  `save()`, which writes them, the delete rules' effects and their
//  change_log rows in one transaction. `rollback()` restores loaded values.
//
//  Freshness contract:
//  - another context's save reaches this context's inbox; any access path
//    (a field read, a fetch, a lookup, a save) applies it first;
//  - a clean registered object is reloaded whole; an object with unsaved
//    changes is never partially refreshed: it keeps its state and is
//    reloaded after this context saves or rolls back;
//  - a row another context deleted marks a clean object deleted; a dirty
//    one finds its row gone at save and is marked deleted then;
//  - a refresh whose read fails stays owed and is retried on the next access;
//  - in the main context every change (insert, delete, field change,
//    refresh) advances the entity's query generation, so `@Query` re-runs;
//  - autosave (main context) saves soon after a change; a failed autosave
//    is logged, kept in `lastAutosaveError`, and retried with backoff while
//    changes remain.
//
//  Relationships are UUID columns on the child (Stay.trip, title variants).
//  The context applies delete rules at save (cascade, nullify) and logs them;
//  a reference to a trip that doesn't exist reads as no trip. When a saved
//  trip's UUID changes, its children follow: registered ones at once, stored
//  ones as they load, and in the database at save.
//
//  A failed read never becomes a saved graph: fetch and save throw; a
//  relationship getter (which can't throw) returns the last-known value
//  (empty if never loaded) and poisons the context: every later save throws
//  `StoreReadFailure` and autosave skips, until `rollback()`. Code that
//  writes elsewhere what it read (backup export) checks `readFailure` first.
//  A context and its objects stay on one isolation, as with SwiftData.
//

import Foundation
import os

nonisolated struct StoreError: Error, CustomStringConvertible, Sendable, Equatable {
    let message: String
    /// The operation can succeed later (retry it); never a reason to treat
    /// the store as empty or corrupt.
    var isRetryable = false
    var description: String { message }

    /// The container's database is detached (a migration hasn't activated
    /// the store yet): retry once it is attached.
    static let notActive = StoreError(message: "the store is not active yet", isRetryable: true)
    /// A must-exist open found no file; nothing was created.
    static let storeMissing = StoreError(message: "the store file does not exist")
}

/// A save refused because a relationship read in this context failed
/// earlier: what the context holds may be built from a partial graph.
nonisolated struct StoreReadFailure: Error, CustomStringConvertible, @unchecked Sendable {
    let underlying: Error
    var description: String { "an earlier store read failed (\(underlying)); roll back and retry" }
}

private nonisolated let storeLogger = Logger(subsystem: "TravelLog", category: "Store")

nonisolated final class ModelContext {
    let container: ModelContainer
    let isMainContext: Bool
    let inbox = ContextInbox()
    /// Main context: save pending changes shortly after they're made.
    var autosaveEnabled: Bool
    /// Origin stamped on change_log rows (`StoreChangeRecord.local`,
    /// `.remote` or `.migrated`); starts as the container's
    /// `defaultChangeOrigin`.
    var changeOrigin: Int
    /// The last autosave failure; nil once a save succeeds.
    private(set) var lastAutosaveError: Error?
    /// Set when a relationship getter's read failed; saves throw until
    /// `rollback()`.
    private(set) var readFailure: Error?

    /// Row -> object, held weakly: objects hold their context, so a clean
    /// object lives as long as something outside holds it (or its parent's
    /// child list). Objects with unsaved changes are also held by the
    /// pending sets until save or rollback.
    private var registry: [PersistentIdentifier: WeakModel] = [:]
    /// (entity, UUID) -> the object last seen holding that UUID. A hint:
    /// readers check the object's current id.
    private var byUUID: [UUIDKey: WeakModel] = [:]
    private var insertedOrder: [ObjectIdentifier] = []
    private var inserted = PendingDict<any PersistentModel>()
    private var updated = PendingDict<any PersistentModel>()
    private var deleted = PendingDict<any PersistentModel>()
    /// Inserted objects deleted before any save: their children still get
    /// the delete rules at the next save.
    private var unsavedDeletedParents: [any PersistentModel] = []
    /// Rows whose objects skipped a refresh because they had unsaved changes.
    private var owedRefresh: [String: Set<Int64>] = [:] { didSet { owedVersion &+= 1 } }
    private var owedVersion = 0
    /// `affectingCount`'s update count by entity, for the state it was counted in.
    private var affectingUpdates: [String: (version: PendingVersion, mask: UInt64, count: Int)] = [:]
    /// Counts dirty objects found with a changed stored row by `materialize`.
    private var owedDiscoveries = 0

    /// Saved parents whose UUID changed, by entity: stored UUID -> current.
    private var parentRekeys: [String: [UUID: UUID]] = [:]
    /// Children whose reference was rewritten (without being dirtied) to
    /// follow a parent's new UUID: the reference as stored, and the parent.
    private var followedRefs = PendingDict<FollowedRef>()
    /// Children linked through the relationship to a parent object (not by
    /// UUID value): they follow that object through UUID changes.
    /// Values are the parent's row (stable while the parent object may be let
    /// go and loaded again).
    private var boundParents: [ObjectIdentifier: PersistentIdentifier] = [:]
    /// Children a delete rule cascaded or nullified, with the reference it
    /// read: the save applies the rule only if the row still holds it.
    private var ruleEffects: [ObjectIdentifier: (columnIndex: Int, reference: SQLValue)] = [:]
    /// Relationship reads that failed (a fetch that saw one can't be trusted).
    private var readFailureEvents = 0

    /// Advances whenever cached child lists (on the parents) may be stale.
    private var relationGeneration = 0
    private var sweepThreshold = 4_096
    private var autosaveScheduled = false
    private var autosaveDelay: Duration = .zero
    private var isApplyingRemote = false
    /// `store_meta` writes for the next save: key -> value (`.null` removes).
    private var stagedMeta: [String: SQLValue] = [:]

    struct UUIDKey: Hashable {
        let entity: String
        let id: UUID
    }

    struct FollowedRef {
        let child: any PersistentModel
        let stored: SQLValue
        /// The row of the parent whose re-key it follows, when known.
        let parent: PersistentIdentifier?

        init(child: any PersistentModel, stored: SQLValue, parent: (any PersistentModel)?) {
            self.child = child
            self.stored = stored
            self.parent = parent?.persistentModelID
        }
    }

    init(_ container: ModelContainer) {
        self.container = container
        self.isMainContext = false
        self.autosaveEnabled = false
        self.changeOrigin = container.defaultChangeOrigin
        container.register(inbox)
    }

    init(_ container: ModelContainer, isMainContext: Bool) {
        self.container = container
        self.isMainContext = isMainContext
        self.autosaveEnabled = isMainContext
        self.changeOrigin = container.defaultChangeOrigin
        container.register(inbox)
    }

    // MARK: - State

    var hasChanges: Bool {
        !inserted.isEmpty || !updated.isEmpty || !deleted.isEmpty || !unsavedDeletedParents.isEmpty || !stagedMeta.isEmpty
    }

    func hasChanges(_ model: some PersistentModel) -> Bool {
        let key = ObjectIdentifier(model)
        return inserted[key] != nil || updated[key] != nil || deleted[key] != nil
    }

    var insertedModelsArray: [any PersistentModel] { insertedOrder.compactMap { inserted[$0] } }
    var changedModelsArray: [any PersistentModel] { Array(updated.values) }
    var deletedModelsArray: [any PersistentModel] { Array(deleted.values) }

    /// Registered (loaded or inserted) objects. Diagnostics and tests.
    var registeredModelCount: Int { registry.values.reduce(0) { $0 + ($1.object == nil ? 0 : 1) } }
    /// Some object with unsaved changes skipped a refresh (tests).
    var owesRefreshes: Bool { !owedRefresh.isEmpty }

    /// Objects of `entity` whose stored row (if any) doesn't show their
    /// current values: unsaved inserts and changes, and children following
    /// a re-keyed parent.
    private func pendingObjects(of entity: String) -> [any PersistentModel] {
        let fromUpdates = updated.values(of: entity)
        let fromFollowed = followedRefs.values(of: entity)
        var result = Array(inserted.values(of: entity))
        guard !fromUpdates.isEmpty || !fromFollowed.isEmpty else { return result }
        var seen = Set(result.map { ObjectIdentifier($0) })
        for object in fromUpdates where seen.insert(ObjectIdentifier(object)).inserted { result.append(object) }
        for entry in fromFollowed where seen.insert(ObjectIdentifier(entry.child)).inserted { result.append(entry.child) }
        return result
    }

    private func pendingCount(of entity: String) -> Int {
        let simple = inserted.count(of: entity) + deleted.count(of: entity)
        guard updated.count(of: entity) > 0 || followedRefs.count(of: entity) > 0 else { return simple }
        return pendingObjects(of: entity).count + deleted.count(of: entity)
    }

    /// True when `object`'s stored row may not show its current values.
    /// The unsaved objects of `entity` that can change which rows a query
    /// reading the columns in `mask` returns, or their order: inserts,
    /// deletes, re-keyed references, and updates to a column in `mask` (or of
    /// an object whose clean columns may be stale). The stored rows of all
    /// other objects already answer the query as their current values would.
    private func affectingCount(of entity: String, mask: UInt64) -> Int {
        let count = inserted.count(of: entity) + deleted.count(of: entity) + followedRefs.count(of: entity)
        guard updated.count(of: entity) > 0 else { return count }
        // Repeated queries between changes (a lookup loop) count once.
        let version = PendingVersion(updated: updated.version, owed: owedVersion)
        if let cached = affectingUpdates[entity], cached.version == version, cached.mask == mask { return count + cached.count }
        var updates = 0
        for object in updated.values(of: entity) where updateAffects(object, entity: entity, mask: mask) { updates += 1 }
        affectingUpdates[entity] = (version, mask, updates)
        return count + updates
    }

    private func affects(_ object: any PersistentModel, mask: UInt64) -> Bool {
        let key = ObjectIdentifier(object)
        if inserted[key] != nil || deleted[key] != nil || followedRefs[key] != nil { return true }
        guard updated[key] != nil else { return false }
        return updateAffects(object, entity: Swift.type(of: object).entityName, mask: mask)
    }

    private func updateAffects(_ object: any PersistentModel, entity: String, mask: UInt64) -> Bool {
        let backing = object.persistentBackingData
        return backing.dirtyMask & mask != 0 || owedRefresh[entity]?.contains(backing.rowID) == true
    }

    /// True when `row` is the row `object` was loaded from: its unsaved
    /// columns' originals and its other columns' values. Otherwise it changed
    /// underneath, and the object is owed a refresh.
    private func isLoadedRow<T: PersistentModel>(_ row: [SQLValue], of object: T) -> Bool {
        let originals = object.persistentBackingData.originals
        for (index, column) in T.table.columns.enumerated() where row[index + 1] != (originals[index] ?? column.encode(object)) {
            return false
        }
        return true
    }

    private func isPending(_ object: any PersistentModel) -> Bool {
        let key = ObjectIdentifier(object)
        return inserted[key] != nil || updated[key] != nil || deleted[key] != nil || followedRefs[key] != nil
    }

    // MARK: - store_meta

    /// Keys the store maintains itself; `stageMetaWrite` can't change them.
    static let reservedMetaKeys: Set<String> = ["store_id", "pruned_through"]

    /// Writes `value` to `store_meta[key]` inside the next save's
    /// transaction (`.null` removes the key), so it commits or rolls back
    /// together with the row changes; a later write to the same key wins.
    /// It never schedules an autosave by itself (it rides with the caller's
    /// save). `rollback()` discards it. A save throws for a reserved key.
    func stageMetaWrite(key: String, value: SQLValue) {
        stagedMeta[key] = value
    }

    // MARK: - Insert and delete

    func insert<M: PersistentModel>(_ model: M) {
        let backing = model.persistentBackingData
        if backing.context === self {
            if backing.isDeleted, deleted[ObjectIdentifier(model)] != nil {
                // Re-inserting a deleted object undoes the delete.
                deleted.removeValue(forKey: ObjectIdentifier(model))
                backing.isDeleted = false
                index(model)
                relationGeneration &+= 1
                noteLocalChange(M.entityName)
            }
            return
        }
        if let other = backing.context {
            // A model lives in one context. A saved one with no unsaved
            // changes there (or one only inserted there) moves: the other
            // context lets go of it and this one inserts it as a new row (in
            // the same store its UUID is then taken, and the save throws).
            // One with unsaved changes stays where it is: moving it would
            // leave those half applied.
            guard other.release(model) else {
                storeLogger.error("insert ignored: \(M.entityName, privacy: .public) has unsaved changes in another context")
                return
            }
            backing.rowID = container.database.rowIDs.allocate(M.table.tableName)
        }
        backing.childLists = [:]
        backing.context = self
        backing.isDeleted = false
        backing.originals = [:]
        backing.dirtyMask = 0
        if backing.rowID < 0 { backing.rowID = container.database.rowIDs.allocate(M.table.tableName) }
        registry[model.persistentModelID] = WeakModel(model)
        inserted.set(ObjectIdentifier(model), model, entity: M.entityName)
        insertedOrder.append(ObjectIdentifier(model))
        index(model)
        relationGeneration &+= 1

        let related = backing.pendingRelated
        backing.pendingRelated = []
        for object in related { insertAny(object) }
        let children = backing.unattachedChildren.values.flatMap { $0 }
        backing.unattachedChildren = [:]
        for object in children { insertAny(object) }

        noteLocalChange(M.entityName)
        noteParentPresenceChange(M.entityName)
    }

    func insertAny(_ object: AnyObject) {
        guard let model = object as? any PersistentModel else { return }
        insertOpened(model)
    }

    private func insertOpened<M: PersistentModel>(_ model: M) {
        if model.persistentBackingData.context == nil { insert(model) }
    }

    /// Marks `model` deleted. Delete rules (cascade, nullify) run at save.
    func delete<M: PersistentModel>(_ model: M) {
        let backing = model.persistentBackingData
        guard backing.context === self, !backing.isDeleted else { return }
        let key = ObjectIdentifier(model)
        if inserted.removeValue(forKey: key) != nil {
            insertedOrder.removeAll { $0 == key }
            registry.removeValue(forKey: model.persistentModelID)
            backing.context = nil
            if StoreModelTypes.relations.contains(where: { $0.parentEntity == M.entityName }) {
                unsavedDeletedParents.append(model)
            }
        } else {
            deleted.set(key, model, entity: M.entityName)
        }
        backing.isDeleted = true
        followedRefs.removeValue(forKey: key)
        boundParents.removeValue(forKey: key)
        relationGeneration &+= 1
        noteLocalChange(M.entityName)
        noteParentPresenceChange(M.entityName)
    }

    private func deleteAny(_ object: any PersistentModel) { deleteOpened(object) }
    private func deleteOpened<M: PersistentModel>(_ model: M) { delete(model) }

    // MARK: - Field changes (called by @Field)

    func noteFieldChange<M: PersistentModel>(_ model: M, keyPath: AnyKeyPath, old: SQLValue, new: SQLValue) {
        let table = M.table
        guard let index = table.column(for: keyPath) else { return }
        let backing = model.persistentBackingData
        let key = ObjectIdentifier(model)
        let referencedEntity = table.columns[index].referencedEntity
        let isReference = referencedEntity != nil
        // The parent identity as stored, read before dirty tracking can drop it.
        let storedID = index == 0 && inserted[key] == nil ? UUID(sqlValue: backing.originals[0] ?? old) : nil
        // Cached children depend only on references and parent UUIDs.
        if isReference || index == 0 { relationGeneration &+= 1 }
        if inserted[key] == nil {
            if backing.originals[index] == nil {
                // A followed reference's original is its stored value.
                backing.originals[index] = (isReference ? followedRefs[key]?.stored : nil) ?? old
            }
            let bit = UInt64(1) << UInt64(index)
            // A reference set back to a stored value that a parent re-key
            // will rewrite stays an explicit write.
            let rewritten = referencedEntity.map { entity in
                backing.originals[index].flatMap { UUID(sqlValue: $0) }.map { parentRekeys[entity]?[$0] != nil } ?? false
            } ?? false
            if backing.originals[index] == new && !rewritten {
                backing.originals.removeValue(forKey: index)
                backing.dirtyMask &= ~bit
            } else {
                backing.dirtyMask |= bit
            }
            if backing.dirtyMask == 0 { updated.removeValue(forKey: key) } else { updated.set(key, model, entity: M.entityName) }
        }
        // An explicit relationship change: the child no longer follows a re-key.
        if isReference {
            followedRefs.removeValue(forKey: key)
            boundParents.removeValue(forKey: key)
        }
        if index == 0, let oldID = UUID(sqlValue: old), let newID = UUID(sqlValue: new) {
            self.index(model)
            parentIDChanged(model, stored: storedID, from: oldID, to: newID)
        }
        noteLocalChange(M.entityName)
    }

    /// A parent's UUID changed: children that reference it follow. `stored`
    /// is the parent's UUID in the store (nil for an unsaved parent).
    private func parentIDChanged<M: PersistentModel>(_ parent: M, stored: UUID?, from oldID: UUID, to newID: UUID) {
        let relations = StoreModelTypes.relations.filter { $0.parentEntity == M.entityName }
        guard !relations.isEmpty else { return }
        if let stored {
            var map = parentRekeys[M.entityName] ?? [:]
            map[stored] = stored == newID ? nil : newID
            parentRekeys[M.entityName] = map
        }
        // Another live object holding the old UUID now: a value reference to
        // it means that object.
        let otherHolder = byUUID[UUIDKey(entity: M.entityName, id: oldID)]?.object.map {
            $0 !== parent && !$0.isDeleted && $0.id == oldID
        } ?? false
        for relation in relations {
            for object in registry.values.compactMap(\.object) where relation.isChild(object) && !object.isDeleted {
                guard relation.reference(object) == oldID else { continue }
                let childKey = ObjectIdentifier(object)
                let isExplicit = inserted[childKey] != nil
                    || object.persistentBackingData.originals[relation.columnIndex] != nil
                let binding = boundParents[childKey]
                if let bound = binding {
                    // Linked to a parent object: follows that object only.
                    guard bound == parent.persistentModelID else { continue }
                } else if let followed = followedRefs[childKey], let other = followed.parent {
                    // A child following another parent's re-key isn't this parent's.
                    guard other == parent.persistentModelID else { continue }
                } else if isExplicit {
                    // An unsaved value means whoever holds the UUID now.
                    guard !otherHolder else { continue }
                } else {
                    // A stored value means the parent stored with that UUID.
                    guard stored == oldID else { continue }
                }
                if inserted[childKey] != nil {
                    relation.setReference(object, newID, true)
                } else if object.persistentBackingData.originals[relation.columnIndex] != nil {
                    // Its reference is already an unsaved change: change it again.
                    relation.setReference(object, newID, false)
                } else {
                    let storedRef = followedRefs[childKey]?.stored ?? relation.storedReference(object)
                    relation.setReference(object, newID, true)
                    followedRefs.set(
                        childKey, FollowedRef(child: object, stored: storedRef, parent: parent),
                        entity: relation.childEntity)
                }
                // An explicit child moved with this parent is bound to it
                // (setReference(_, _, false) dropped any earlier binding).
                if isExplicit { boundParents[childKey] = binding ?? parent.persistentModelID }
            }
            let unattached = (parent.persistentBackingData.unattachedChildren[relation.name] ?? [])
                .compactMap { $0 as? any PersistentModel }
            for object in unattached where relation.reference(object) == oldID {
                relation.setReference(object, newID, true)
            }
        }
    }

    /// The child was linked to `parent` through the relationship (an unsaved
    /// change): it follows that object through UUID changes.
    func bindParent(_ child: any PersistentModel, to parent: (any PersistentModel)?, relation relationName: String) {
        let key = ObjectIdentifier(child)
        guard let parent else {
            boundParents.removeValue(forKey: key)
            return
        }
        // Linking a child that only follows a re-key to the parent holding
        // that UUID now is still a choice of parent: make it an explicit write.
        if let followed = followedRefs[key], followed.parent != parent.persistentModelID,
           let relation = StoreModelTypes.relations.first(where: { $0.name == relationName }) {
            let backing = child.persistentBackingData
            backing.originals[relation.columnIndex] = followed.stored
            backing.dirtyMask |= UInt64(1) << UInt64(relation.columnIndex)
            updated.set(key, child, entity: Swift.type(of: child).entityName)
            followedRefs.removeValue(forKey: key)
        }
        guard inserted[key] != nil || updated[key] != nil else {
            boundParents.removeValue(forKey: key)
            return
        }
        boundParents[key] = parent.persistentModelID
    }

    /// Stored reference values that mean parent UUID `id` now.
    private func storedReferences(to id: UUID, entity: String) -> [UUID] {
        guard let map = parentRekeys[entity], !map.isEmpty else { return [id] }
        var result = map.filter { $0.value == id }.map(\.key)
        if map[id] == nil { result.append(id) }
        return result
    }

    // MARK: - Fetch

    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        try applyRemoteChanges()
        let table = T.table
        let plan = predicatePlan(descriptor)
        let sort = SortPlan(descriptor.sortBy, table: table)
        let mask = plan.columnMask | sort.columnMask
        let pending = descriptor.includePendingChanges ? affectingCount(of: table.entityName, mask: mask) : 0
        let memoryFilter = !plan.isExact
        let pagingInSQL = !memoryFilter && sort.isInSQL
        var sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\""
        if let condition = plan.whereSQL { sql += " WHERE \(condition)" }
        sql += " ORDER BY " + (sort.orderSQL.map { "\($0), \"pk\"" } ?? "\"pk\"")
        if pagingInSQL, let limit = descriptor.fetchLimit {
            if pending == 0 {
                sql += " LIMIT \(max(limit, 0)) OFFSET \(max(descriptor.fetchOffset ?? 0, 0))"
            } else {
                // Unsaved changes can drop at most `pending` rows from the
                // stored top, so that many extra rows keep the result exact.
                sql += " LIMIT \(max(limit, 0) + max(descriptor.fetchOffset ?? 0, 0) + pending)"
            }
        } else if pagingInSQL, pending == 0, let offset = descriptor.fetchOffset, offset > 0 {
            sql += " LIMIT -1 OFFSET \(offset)"
        }
        let rows = try container.database.read { try $0.query(sql, plan.binds) }

        var results: [T] = []
        results.reserveCapacity(rows.count)
        var seen = Set<ObjectIdentifier>()
        let discoveriesBefore = owedDiscoveries
        for row in rows {
            let object = materialize(row, as: T.self)
            if object.isDeleted { continue }
            if seen.insert(ObjectIdentifier(object)).inserted { results.append(object) }
        }
        // A row changed under an unsaved object since `pending` was counted:
        // that object now answers from memory, so plan again (each object is
        // discovered once).
        if owedDiscoveries != discoveriesBefore { return try fetch(descriptor) }
        let failuresBefore = readFailureEvents
        if pending > 0 || memoryFilter {
            if let predicate = descriptor.predicate {
                results = try results.filter { object in
                    if !memoryFilter && !affects(object, mask: mask) { return true }
                    return try predicate.evaluate(object)
                }
            }
            if pending > 0 {
                // An unaffected object the SQL didn't return doesn't match
                // (or ranks past the window): its stored row says so.
                for case let object as T in pendingObjects(of: table.entityName)
                where !object.isDeleted && !seen.contains(ObjectIdentifier(object)) && affects(object, mask: mask) {
                    if try descriptor.predicate?.evaluate(object) ?? true {
                        results.append(object)
                        seen.insert(ObjectIdentifier(object))
                    }
                }
            }
        }
        // A relationship read inside the predicate failed: the result can't be trusted.
        if readFailureEvents != failuresBefore, let readFailure { throw StoreReadFailure(underlying: readFailure) }
        if !(pagingInSQL && pending == 0) {
            if pending > 0 || !sort.isInSQL {
                results = stableSorted(results, by: descriptor.sortBy)
            }
            let offset = max(descriptor.fetchOffset ?? 0, 0)
            if offset > 0 { results = Array(results.dropFirst(offset)) }
            if let limit = descriptor.fetchLimit, results.count > limit { results = Array(results.prefix(max(limit, 0))) }
        }
        sweepIfNeeded()
        if !descriptor.relationshipKeyPathsForPrefetching.isEmpty, !results.isEmpty {
            try prefetch(descriptor.relationshipKeyPathsForPrefetching.map { $0 as AnyKeyPath }, of: results)
        }
        return results
    }

    /// `relationshipKeyPathsForPrefetching`: the children of every fetched
    /// parent in one query per relationship instead of one per parent. (A
    /// to-one key path is ignored: nothing would keep the loaded parents
    /// alive, since the registry holds clean objects weakly.)
    private func prefetch<T: PersistentModel>(_ keyPaths: [AnyKeyPath], of objects: [T]) throws {
        for keyPath in keyPaths {
            guard let relation = StoreModelTypes.relations.first(where: { $0.childrenKeyPath == keyPath }),
                  relation.parentEntity == T.entityName else { continue }
            // While a parent's UUID change is unsaved, children load lazily.
            guard parentRekeys[relation.parentEntity]?.isEmpty ?? true else { continue }
            try relation.prefetchChildren(self, objects)
        }
    }

    /// `children(...)` for many parents at once: the same lists, cached.
    func prefetchChildren<C: PersistentModel>(
        _ type: C.Type, column: String, parents: [any PersistentModel], parentEntity: String,
        reference: KeyPath<C, UUID?>, relation: String
    ) throws {
        var parentsByID: [UUID: [any PersistentModel]] = [:]
        for parent in parents where cachedChildren(of: parent, relation: relation) == nil {
            parentsByID[parent.id, default: []].append(parent)
        }
        let wanted = Set(parentsByID.keys)
        guard !wanted.isEmpty else { return }
        let table = C.table
        guard let referenceIndex = table.column(for: reference) else { return }
        var groups: [UUID: [C]] = [:]
        var excluded: [UUID: [C]] = [:]
        var seen = Set<ObjectIdentifier>()
        let list = Array(wanted)
        for start in stride(from: 0, to: list.count, by: 50) {
            let chunk = list[start..<min(start + 50, list.count)]
            let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"\(column)\" IN (\(chunk.map { _ in "?" }.joined(separator: ", ")))"
            for row in try container.database.read({ try $0.query(sql, chunk.map(\.sqlValue)) }) {
                let child = materialize(row, as: C.self)
                guard !child.isDeleted else { continue }
                let parent = child[keyPath: reference]
                if let stored = UUID(sqlValue: row[referenceIndex + 1]), stored != parent {
                    excluded[stored, default: []].append(child)
                }
                guard let parent, wanted.contains(parent), seen.insert(ObjectIdentifier(child)).inserted else { continue }
                groups[parent, default: []].append(child)
            }
        }
        for case let child as C in pendingObjects(of: C.entityName) where !child.isDeleted {
            guard let parent = child[keyPath: reference], wanted.contains(parent),
                  seen.insert(ObjectIdentifier(child)).inserted else { continue }
            groups[parent, default: []].append(child)
        }
        for (id, holders) in parentsByID {
            let children = (groups[id] ?? []).sorted { $0.persistentBackingData.rowID < $1.persistentBackingData.rowID }
            let list = ChildList(generation: relationGeneration, parentID: id, children: children, excluded: excluded[id] ?? [])
            for parent in holders { parent.persistentBackingData.childLists[relation] = list }
        }
    }

    /// The SQL side of a fetch. While a parent's UUID change is unsaved,
    /// stored references don't yet say what they will: such a fetch
    /// filters in memory, over objects that already follow the parent.
    private func predicatePlan<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) -> PredicatePlan {
        var plan = PredicatePlan(descriptor.predicate, table: T.table)
        guard plan.whereSQL != nil else { return plan }
        let parents = Set(StoreModelTypes.relations.filter { $0.childEntity == T.entityName }.map(\.parentEntity))
        guard !parents.isEmpty else { return plan }
        var inMemory = parents.contains { !(parentRekeys[$0]?.isEmpty ?? true) }
        // Whether a parent exists is in SQL; unsaved parents and deletes aren't.
        if !inMemory, plan.readsRelationship {
            inMemory = parents.contains { inserted.count(of: $0) > 0 || deleted.count(of: $0) > 0 }
                || unsavedDeletedParents.contains { parents.contains(Swift.type(of: $0).entityName) }
        }
        if inMemory {
            plan.whereSQL = nil
            plan.binds = []
            plan.isExact = false
            plan.columnMask = .max
        }
        return plan
    }

    /// Sorts by the descriptors, then by row (insertion) order.
    private func stableSorted<T: PersistentModel>(_ items: [T], by sort: [SortDescriptor<T>]) -> [T] {
        items.sorted { a, b in
            for descriptor in sort {
                switch descriptor.compare(a, b) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return a.persistentBackingData.rowID < b.persistentBackingData.rowID
        }
    }

    func fetchCount<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> Int {
        try applyRemoteChanges()
        let table = T.table
        let plan = predicatePlan(descriptor)
        if plan.isExact
            && (!descriptor.includePendingChanges || affectingCount(of: table.entityName, mask: plan.columnMask) == 0) {
            var sql = "SELECT COUNT(*) FROM \"\(table.tableName)\""
            if let condition = plan.whereSQL { sql += " WHERE \(condition)" }
            var total = try container.database.read { try $0.scalarInt(sql, plan.binds) }
            total = max(0, total - max(descriptor.fetchOffset ?? 0, 0))
            if let limit = descriptor.fetchLimit { total = min(total, max(limit, 0)) }
            return total
        }
        return try fetch(descriptor).count
    }

    func fetchIdentifiers<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [PersistentIdentifier] {
        try applyRemoteChanges()
        let table = T.table
        let plan = predicatePlan(descriptor)
        let sort = SortPlan(descriptor.sortBy, table: table)
        if plan.isExact && sort.isInSQL
            && affectingCount(of: table.entityName, mask: plan.columnMask | sort.columnMask) == 0 {
            var sql = "SELECT \"pk\" FROM \"\(table.tableName)\""
            if let condition = plan.whereSQL { sql += " WHERE \(condition)" }
            sql += " ORDER BY " + (sort.orderSQL.map { "\($0), \"pk\"" } ?? "\"pk\"")
            if let limit = descriptor.fetchLimit {
                sql += " LIMIT \(max(limit, 0)) OFFSET \(max(descriptor.fetchOffset ?? 0, 0))"
            } else if let offset = descriptor.fetchOffset, offset > 0 {
                sql += " LIMIT -1 OFFSET \(offset)"
            }
            let rows = try container.database.read { try $0.query(sql, plan.binds) }
            return rows.compactMap { row in
                guard case .integer(let pk) = row[0] else { return nil }
                return PersistentIdentifier(entityName: table.entityName, rowID: pk)
            }
        }
        return try fetch(descriptor).map(\.persistentModelID)
    }

    /// Calls `block` for every match, loading `batchSize` rows at a time and
    /// letting go of untouched objects between batches.
    func enumerate<T: PersistentModel>(
        _ descriptor: FetchDescriptor<T>, batchSize: Int = 5_000, allowEscapingMutations: Bool = false,
        block: (T) throws -> Void
    ) throws {
        try applyRemoteChanges()
        let table = T.table
        let plan = predicatePlan(descriptor)
        let sort = SortPlan(descriptor.sortBy, table: table)
        // Any unsaved change takes the eager path, as `block` may change
        // what later batches would load.
        guard plan.isExact, sort.isInSQL, pendingCount(of: T.entityName) == 0 else {
            for object in try fetch(descriptor) { try block(object) }
            return
        }
        // The matches as of the start (row numbers only), so deletes and
        // inserts made by `block` never shift what is visited.
        let rowIDs = try fetchIdentifiers(descriptor).map(\.rowID)
        let size = max(batchSize, 1)
        for start in stride(from: 0, to: rowIDs.count, by: size) {
            let chunk = Array(rowIDs[start..<min(start + size, rowIDs.count)])
            var objects: [Int64: T] = [:]
            for part in stride(from: 0, to: chunk.count, by: 500) {
                let pks = chunk[part..<min(part + 500, chunk.count)]
                let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"pk\" IN (\(pks.map { _ in "?" }.joined(separator: ", ")))"
                for row in try container.database.read({ try $0.query(sql, pks.map { .integer($0) }) }) {
                    let object = materialize(row, as: T.self)
                    objects[object.persistentBackingData.rowID] = object
                }
            }
            for pk in chunk {
                guard let object = objects[pk], !object.isDeleted else { continue }
                try block(object)
            }
            sweep()
        }
    }

    // MARK: - Identity

    func registeredModel<T: PersistentModel>(for identifier: PersistentIdentifier) -> T? {
        refreshIfOwed()
        guard let object = registry[identifier]?.object as? T, !object.isDeleted else { return nil }
        return object
    }

    /// The object for `identifier`, from the registry or the store; nil when
    /// the row doesn't exist (or can't be read, which is logged).
    func model(for identifier: PersistentIdentifier) -> (any PersistentModel)? {
        refreshIfOwed()
        if let object = registry[identifier]?.object { return object.isDeleted ? nil : object }
        guard !identifier.isTemporary, let type = StoreModelTypes.type(named: identifier.entityName) else { return nil }
        do {
            return try load(type, rowID: identifier.rowID)
        } catch {
            storeLogger.error("model(for:) read failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func load<T: PersistentModel>(_ type: T.Type, rowID: Int64) throws -> (any PersistentModel)? {
        let table = T.table
        let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"pk\" = ?"
        guard let row = try container.database.read({ try $0.query(sql, [.integer(rowID)]) }).first else { return nil }
        let object = materialize(row, as: T.self)
        return object.isDeleted ? nil : object
    }

    /// The live object of `type` whose UUID is `id` now, if any. Throws when
    /// the store can't be read.
    func object<T: PersistentModel>(_ type: T.Type, withID id: UUID) throws -> T? {
        try applyRemoteChanges()
        let key = UUIDKey(entity: T.entityName, id: id)
        if let hinted = byUUID[key]?.object as? T, !hinted.isDeleted, hinted.id == id,
           hinted.persistentBackingData.context === self { return hinted }
        for case let object as T in pendingObjects(of: T.entityName) where !object.isDeleted && object.id == id {
            byUUID[key] = WeakModel(object)
            return object
        }
        let table = T.table
        let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"id\" = ?"
        guard let row = try container.database.read({ try $0.query(sql, [id.sqlValue]) }).first else { return nil }
        let object = materialize(row, as: T.self)
        // The row's object may have taken another UUID since it was loaded.
        guard !object.isDeleted, object.id == id else { return nil }
        return object
    }

    /// Children of `C` whose reference means parent UUID `parentID` now,
    /// unsaved links and unlinks included.
    func children<C: PersistentModel>(
        _ type: C.Type, column: String, parent: any PersistentModel, parentEntity: String,
        reference: KeyPath<C, UUID?>, relation: String
    ) throws -> [C] {
        try applyRemoteChanges()
        let parentID = parent.id
        if let cached = cachedChildren(of: parent, relation: relation), let children = cached.children as? [C] {
            // Observers depend on the references a load reads.
            for child in children { child.persistentBackingData.registrar.access(child, keyPath: reference) }
            for child in cached.excluded as? [C] ?? [] { child.persistentBackingData.registrar.access(child, keyPath: reference) }
            return children
        }
        let table = C.table
        let stored = storedReferences(to: parentID, entity: parentEntity)
        let placeholders = stored.map { _ in "?" }.joined(separator: ", ")
        let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"\(column)\" IN (\(placeholders)) ORDER BY \"pk\""
        let rows = try container.database.read { try $0.query(sql, stored.map(\.sqlValue)) }
        var result: [C] = []
        var excluded: [C] = []
        var seen = Set<ObjectIdentifier>()
        for row in rows {
            let child = materialize(row, as: C.self)
            guard !child.isDeleted else { continue }
            guard child[keyPath: reference] == parentID else { excluded.append(child); continue }
            if seen.insert(ObjectIdentifier(child)).inserted { result.append(child) }
        }
        for case let child as C in pendingObjects(of: C.entityName)
        where !child.isDeleted && child[keyPath: reference] == parentID && !seen.contains(ObjectIdentifier(child)) {
            seen.insert(ObjectIdentifier(child))
            result.append(child)
        }
        result.sort { $0.persistentBackingData.rowID < $1.persistentBackingData.rowID }
        parent.persistentBackingData.childLists[relation] = ChildList(
            generation: relationGeneration, parentID: parentID, children: result, excluded: excluded)
        return result
    }

    /// A relationship getter couldn't read the store.
    func noteReadFailure(_ error: Error) {
        if readFailure == nil { readFailure = error }
        readFailureEvents &+= 1
        storeLogger.error("relationship read failed; saves refused until rollback: \(String(describing: error), privacy: .public)")
    }

    /// The registered object last seen holding `id` (no store read).
    func lastKnownObject<T: PersistentModel>(_ type: T.Type, withID id: UUID) -> T? {
        guard let object = byUUID[UUIDKey(entity: T.entityName, id: id)]?.object as? T, !object.isDeleted,
              object.persistentBackingData.context === self else { return nil }
        return object
    }

    /// The children last loaded for a parent (no store read), if any.
    func lastKnownChildren<C: PersistentModel>(_ type: C.Type, relation: String, of parent: any PersistentModel) -> [C]? {
        guard let list = parent.persistentBackingData.childLists[relation], list.parentID == parent.id else { return nil }
        return list.children as? [C]
    }

    /// The parent's cached list for `relation` if it is current. The list
    /// lives on the parent (it keeps the children alive for as long as the
    /// parent lives, without the context holding either).
    private func cachedChildren(of parent: any PersistentModel, relation: String) -> ChildList? {
        guard let list = parent.persistentBackingData.childLists[relation], list.generation == relationGeneration,
              list.parentID == parent.id else { return nil }
        return list
    }

    /// The object a stored row belongs to. A clean one is refreshed with the
    /// row; one with unsaved changes keeps its state.
    private func materialize<T: PersistentModel>(_ row: [SQLValue], as type: T.Type) -> T {
        let table = T.table
        guard case .integer(let pk) = row[0] else { preconditionFailure("\(table.tableName) row without pk") }
        let pid = PersistentIdentifier(entityName: table.entityName, rowID: pk)
        if let existing = registry[pid]?.object as? T {
            if isPending(existing) {
                if updated[ObjectIdentifier(existing)] != nil, !isLoadedRow(row, of: existing),
                   owedRefresh[table.entityName, default: []].insert(pk).inserted {
                    owedDiscoveries += 1
                }
                return existing
            }
            apply(row, to: existing)
            return existing
        }
        let backing = ModelBacking()
        backing.rowID = pk
        let object = T(backing: backing)
        backing.context = self
        apply(row, to: object, fresh: true)
        registry[pid] = WeakModel(object)
        return object
    }

    /// Loads a row into a clean object, reading references through re-keyed
    /// parents, and indexes its UUID.
    private func apply<T: PersistentModel>(_ row: [SQLValue], to object: T, fresh: Bool = false) {
        var values = row
        var followed: FollowedRef?
        if !parentRekeys.isEmpty {
            for (i, column) in T.table.columns.enumerated() {
                guard let entity = column.referencedEntity, let stored = UUID(sqlValue: row[i + 1]),
                      let current = parentRekeys[entity]?[stored] else { continue }
                values[i + 1] = current.sqlValue
                let parent = byUUID[UUIDKey(entity: entity, id: current)]?.object
                followed = FollowedRef(child: object, stored: row[i + 1], parent: parent)
            }
        }
        if fresh { T.table.applyFresh(values, to: object) } else { T.table.apply(values, to: object) }
        if let followed { followedRefs.set(ObjectIdentifier(object), followed, entity: T.entityName) }
        index(object)
    }

    private func index(_ object: some PersistentModel) {
        byUUID[UUIDKey(entity: Swift.type(of: object).entityName, id: object.id)] = WeakModel(object)
    }

    // MARK: - Save

    func save() throws {
        if let readFailure { throw StoreReadFailure(underlying: readFailure) }
        try applyRemoteChanges()
        try applyDeleteRules()
        guard hasChanges || !parentRekeys.isEmpty else { return }
        if let reserved = stagedMeta.keys.first(where: { Self.reservedMetaKeys.contains($0) }) {
            throw StoreError(message: "store_meta key \(reserved) is maintained by the store")
        }
        let metaWrites = stagedMeta.sorted { $0.key < $1.key }
        var changes = StoreChangeSet()
        let now = Date().timeIntervalSinceReferenceDate
        let origin = Int64(changeOrigin)
        let deletions = Array(deleted.values)
        let insertions = insertedOrder.compactMap { inserted[$0] }
        let updates = updated.values.filter { !$0.isDeleted }
        var vanished: [any PersistentModel] = []
        let rekeys = parentRekeys
        // Objects inserted while the store was detached carry row numbers no
        // stored row may take.
        if insertions.contains(where: { $0.persistentBackingData.rowID >= RowIDAllocator.detachedBase }) {
            guard container.database.isAttached else { throw StoreError.notActive }
            throw StoreError(message: "objects inserted before the store was attached can't be saved; roll back")
        }

        var newestLocalSeq: Int64?
        var keptAlive: [any PersistentModel] = []
        var refreshHere = StoreChangeSet()
        try container.database.write { db in
            try db.transaction {
                func insertLog(_ entity: String, _ pk: Int64, _ id: UUID, _ previous: UUID?, _ op: Int64, _ mask: UInt64) throws {
                    _ = try db.run(
                        """
                        INSERT INTO "change_log" ("entity", "pk", "id", "previous_id", "op", "columns", "origin", "at")
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        [.text(entity), .integer(pk), id.sqlValue, previous?.sqlValue ?? .null,
                         .integer(op), .integer(Int64(bitPattern: mask)), .integer(origin), .real(now)])
                }
                func log(_ entity: String, _ pk: Int64, _ id: UUID, _ previous: UUID?, _ op: StoreChangeOp, _ mask: UInt64) throws {
                    try insertLog(entity, pk, id, previous, Int64(op.rawValue), mask)
                    changes.record(entity, pk, op)
                }
                // Rows that take a UUID: their generation follows its tombstone.
                var claims: [(table: String, id: UUID, pk: Int64, isNewIdentity: Bool)] = []
                var deletedParents: [String: [UUID]] = [:]
                // Deletes, then children of re-keyed parents, then updates
                // (UUID changes parked first), then inserts: a row that gives
                // up its UUID frees it for a row that takes it.
                for object in deletions {
                    let row = try Self.deleteRow(object, db, unlessMovedFrom: ruleEffects[ObjectIdentifier(object)])
                    guard !row.kept else {
                        // Another context moved it off the deleted parent: it stays.
                        keptAlive.append(object)
                        continue
                    }
                    if let generation = row.generation {
                        try StoreSyncSQL.writeTombstone(table: row.table, id: row.id, generation: generation, at: now, db)
                    }
                    try log(row.entity, row.pk, row.id, nil, .delete, 0)
                    deletedParents[row.entity, default: []].append(row.id)
                }
                for relation in StoreModelTypes.relations {
                    guard let map = rekeys[relation.parentEntity], !map.isEmpty else { continue }
                    // Read every moving row first: a swap must not move a row twice.
                    var moves: [(pk: Int64, id: UUID, to: UUID)] = []
                    for (stored, current) in map {
                        let rows = try db.query(
                            "SELECT \"pk\", \"id\" FROM \"\(relation.childTable)\" WHERE \"\(relation.column)\" = ?",
                            [stored.sqlValue])
                        for row in rows {
                            guard case .integer(let pk) = row[0], let id = UUID(sqlValue: row[1]) else { continue }
                            moves.append((pk, id, current))
                        }
                    }
                    for move in moves {
                        _ = try db.run(
                            "UPDATE \"\(relation.childTable)\" SET \"\(relation.column)\" = ? WHERE \"pk\" = ?",
                            [move.to.sqlValue, .integer(move.pk)])
                        try log(relation.childEntity, move.pk, move.id, nil, .update, UInt64(1) << UInt64(relation.columnIndex))
                    }
                }
                // Every UUID given up is logged (and tombstoned) before any is
                // taken, so a swap reads as two deletes, then two upserts.
                var retiredIDs: [Int64: UUID] = [:]
                for object in updates {
                    guard let retired = try Self.park(object, db) else { continue }
                    retiredIDs[retired.pk] = retired.id
                    try StoreSyncSQL.writeTombstone(
                        table: retired.table, id: retired.id, generation: retired.generation, at: now, db)
                    try insertLog(retired.entity, retired.pk, retired.id, nil, StoreSyncSQL.retiredOp, 0)
                }
                for object in updates {
                    let pk = object.persistentBackingData.rowID
                    guard let update = try Self.updateRow(
                        object, db, previousID: retiredIDs[pk], nullifyIfStill: ruleEffects[ObjectIdentifier(object)])
                    else { continue }
                    guard update.changed else { vanished.append(object); continue }
                    // A nullify another context's move overrode: reload the row.
                    if update.needsRefresh { refreshHere.record(update.entity, update.pk, .update) }
                    try log(update.entity, update.pk, update.id, update.previousID, .update, update.mask)
                    if update.previousID != nil {
                        claims.append((Swift.type(of: object).tableName, update.id, update.pk, true))
                    }
                }
                for object in insertions {
                    let row = try Self.insertRow(object, db)
                    try log(row.entity, row.pk, row.id, nil, .insert, UInt64.max)
                    claims.append((row.table, row.id, row.pk, false))
                }
                for claim in claims {
                    try StoreSyncSQL.claim(
                        table: claim.table, id: claim.id, pk: claim.pk, isNewIdentity: claim.isNewIdentity, db)
                }
                // Children another context linked to a parent deleted here
                // after this context read them: the delete rules reach them too.
                for relation in StoreModelTypes.relations {
                    guard let parentIDs = deletedParents[relation.parentEntity],
                          let parentTable = StoreModelTypes.type(named: relation.parentEntity)?.tableName else { continue }
                    for parentID in parentIDs {
                        // A row holding the UUID now (a replacement) owns them.
                        let held = try db.scalarInt(
                            "SELECT EXISTS (SELECT 1 FROM \"\(parentTable)\" WHERE \"id\" = ?)", [parentID.sqlValue])
                        guard held == 0 else { continue }
                        switch relation.deleteRule {
                        case .cascade:
                            let rows = try db.query(
                                """
                                DELETE FROM "\(relation.childTable)" WHERE "\(relation.column)" = ?
                                RETURNING "pk", "id", "sync_generation"
                                """, [parentID.sqlValue])
                            for row in rows {
                                guard case .integer(let pk) = row[0], let id = UUID(sqlValue: row[1]),
                                      case .integer(let generation) = row[2] else { continue }
                                try StoreSyncSQL.writeTombstone(
                                    table: relation.childTable, id: id, generation: generation, at: now, db)
                                try log(relation.childEntity, pk, id, nil, .delete, 0)
                                refreshHere.record(relation.childEntity, pk, .delete)
                            }
                        case .nullify:
                            let rows = try db.query(
                                """
                                UPDATE "\(relation.childTable)" SET "\(relation.column)" = NULL WHERE "\(relation.column)" = ?
                                RETURNING "pk", "id"
                                """, [parentID.sqlValue])
                            for row in rows {
                                guard case .integer(let pk) = row[0], let id = UUID(sqlValue: row[1]) else { continue }
                                try log(relation.childEntity, pk, id, nil, .update, UInt64(1) << UInt64(relation.columnIndex))
                                refreshHere.record(relation.childEntity, pk, .update)
                            }
                        }
                    }
                }
                for (key, value) in metaWrites {
                    if value == .null {
                        _ = try db.run("DELETE FROM \"store_meta\" WHERE \"key\" = ?", [.text(key)])
                    } else {
                        _ = try db.run(
                            """
                            INSERT INTO "store_meta" ("key", "value") VALUES (?, ?)
                            ON CONFLICT ("key") DO UPDATE SET "value" = excluded."value"
                            """, [.text(key), value])
                    }
                }
                if origin == Int64(StoreChangeRecord.local), !changes.isEmpty {
                    newestLocalSeq = try container.database.newestSeq(db)
                }
            }
        }

        let keptKeys = Set(keptAlive.map { ObjectIdentifier($0) })
        for object in deletions where !keptKeys.contains(ObjectIdentifier(object)) { finishDelete(object) }
        for object in keptAlive {
            restoreOriginals(object)
            object.persistentBackingData.isDeleted = false
            refreshHere.record(Swift.type(of: object).entityName, object.persistentBackingData.rowID, .update)
        }
        for object in insertions { clearChanges(object) }
        for object in updates { clearChanges(object) }
        // An update whose row another context deleted meanwhile: gone here too.
        for object in vanished { finishDelete(object) }
        inserted.removeAll()
        insertedOrder = []
        updated.removeAll()
        deleted.removeAll()
        unsavedDeletedParents = []
        parentRekeys = [:]
        followedRefs.removeAll()
        boundParents = [:]
        ruleEffects = [:]
        stagedMeta = [:]
        relationGeneration &+= 1
        lastAutosaveError = nil
        autosaveDelay = .zero
        container.broadcast(changes, from: inbox)
        if isMainContext { bumpGenerations(Self.queryEntities(changes)) }
        if let newestLocalSeq { container.syncHooks.localCommit(newestLocalSeq) }
        // Rows the save changed behind this context's objects: reload them.
        inbox.requeue(refreshHere)
        requeueOwedRefreshes()
        sweepIfNeeded()
    }

    /// Cascade and nullify for every deleted parent, until nothing new is
    /// deleted. A failed read of the children fails the save.
    private func applyDeleteRules() throws {
        var handled = Set<ObjectIdentifier>()
        while true {
            let parents = (Array(deleted.values) + unsavedDeletedParents).filter { !handled.contains(ObjectIdentifier($0)) }
            guard !parents.isEmpty else { return }
            for parent in parents {
                handled.insert(ObjectIdentifier(parent))
                // Another live object took this parent's UUID (a rebuilt trip
                // keeping its identity): the children now mean that one.
                if try liveHolder(of: parent) != nil { continue }
                for relation in StoreModelTypes.relations where relation.parentEntity == Swift.type(of: parent).entityName {
                    for child in try relation.loadChildren(self, parent) where !child.isDeleted {
                        ruleEffects[ObjectIdentifier(child)] = (relation.columnIndex, relation.storedReference(child))
                        switch relation.deleteRule {
                        case .cascade: deleteAny(child)
                        case .nullify: relation.setReference(child, nil, false)
                        }
                    }
                }
            }
        }
    }

    /// The live object other than `model` whose UUID is `model.id` now.
    private func liveHolder(of model: any PersistentModel) throws -> (any PersistentModel)? {
        try liveHolderOpened(model)
    }

    private func liveHolderOpened<M: PersistentModel>(_ model: M) throws -> M? {
        guard let holder = try object(M.self, withID: model.id), holder !== model else { return nil }
        return holder
    }

    private struct RowWrite {
        let entity: String
        let table: String
        let pk: Int64
        let id: UUID
        /// A deleted row's sync generation (nil when the row was already gone).
        var generation: Int64? = nil
        /// A cascade skipped: the row no longer references the deleted parent.
        var kept = false
    }

    private static func deleteRow(
        _ object: any PersistentModel, _ db: SQLiteConnection, unlessMovedFrom rule: (columnIndex: Int, reference: SQLValue)?
    ) throws -> RowWrite {
        try deleteOpened(object, db, unlessMovedFrom: rule)
    }

    /// Deletes the row (only while it still references the deleted parent,
    /// for a cascade). Logs the UUID the row holds, which another context
    /// may have changed.
    private static func deleteOpened<M: PersistentModel>(
        _ model: M, _ db: SQLiteConnection, unlessMovedFrom rule: (columnIndex: Int, reference: SQLValue)?
    ) throws -> RowWrite {
        let table = M.table
        let pk = model.persistentBackingData.rowID
        let storedID = model.persistentBackingData.originals[0].flatMap { UUID(sqlValue: $0) } ?? model.id
        var sql = "DELETE FROM \"\(table.tableName)\" WHERE \"pk\" = ?"
        var binds: [SQLValue] = [.integer(pk)]
        if let rule {
            sql += " AND \"\(table.columns[rule.columnIndex].name)\" IS ?"
            binds.append(rule.reference)
        }
        let rows = try db.query(sql + " RETURNING \"id\", \"sync_generation\"", binds)
        guard let row = rows.first else {
            return RowWrite(entity: table.entityName, table: table.tableName, pk: pk, id: storedID, kept: rule != nil)
        }
        var generation: Int64?
        if case .integer(let value) = row[1] { generation = value }
        return RowWrite(entity: table.entityName, table: table.tableName, pk: pk,
                        id: UUID(sqlValue: row[0]) ?? storedID, generation: generation)
    }

    private static func insertRow(_ object: any PersistentModel, _ db: SQLiteConnection) throws -> RowWrite {
        try insertOpened(object, db)
    }

    private static func insertOpened<M: PersistentModel>(_ model: M, _ db: SQLiteConnection) throws -> RowWrite {
        let table = M.table
        do {
            _ = try db.run(table.insertSQL, table.encodeRow(model))
        } catch let error as SQLiteError where error.isConstraint {
            throw StoreError(message: "can't insert \(table.entityName) \(model.id): \(error.message)")
        }
        return RowWrite(entity: table.entityName, table: table.tableName, pk: model.persistentBackingData.rowID, id: model.id)
    }

    private struct RetiredID {
        let entity: String
        let table: String
        let pk: Int64
        /// The UUID the row gave up.
        let id: UUID
        let generation: Int64
    }

    /// Moves a row whose UUID is changing to a fresh temporary UUID; returns
    /// the UUID it gave up (nil when the UUID isn't changing or the row is gone).
    private static func park(_ object: any PersistentModel, _ db: SQLiteConnection) throws -> RetiredID? {
        try parkOpened(object, db)
    }

    private static func parkOpened<M: PersistentModel>(_ model: M, _ db: SQLiteConnection) throws -> RetiredID? {
        let backing = model.persistentBackingData
        guard backing.originals[0] != nil else { return nil }
        // The UUID the row holds now (another context may have changed it).
        let rows = try db.query(
            "SELECT \"id\", \"sync_generation\" FROM \"\(M.table.tableName)\" WHERE \"pk\" = ?", [.integer(backing.rowID)])
        guard let row = rows.first, let stored = UUID(sqlValue: row[0]), case .integer(let generation) = row[1],
              stored != model.id else { return nil }
        _ = try db.run(
            "UPDATE \"\(M.table.tableName)\" SET \"id\" = ? WHERE \"pk\" = ?", [UUID().sqlValue, .integer(backing.rowID)])
        return RetiredID(entity: M.entityName, table: M.table.tableName, pk: backing.rowID, id: stored, generation: generation)
    }

    private struct RowUpdate {
        let entity: String
        let pk: Int64
        /// The row's UUID after the update.
        let id: UUID
        /// Set when the update changed the UUID: the one the row gave up.
        let previousID: UUID?
        let mask: UInt64
        /// False when the row was gone (another context deleted it).
        let changed: Bool
        /// The row doesn't hold what the object does (a skipped nullify).
        var needsRefresh = false
    }

    private static func updateRow(
        _ object: any PersistentModel, _ db: SQLiteConnection, previousID: UUID?,
        nullifyIfStill rule: (columnIndex: Int, reference: SQLValue)?
    ) throws -> RowUpdate? {
        try updateOpened(object, db, previousID: previousID, nullifyIfStill: rule)
    }

    /// Writes the dirty columns by row number. A delete rule's nullify only
    /// clears a reference that still names the deleted parent.
    private static func updateOpened<M: PersistentModel>(
        _ model: M, _ db: SQLiteConnection, previousID: UUID?, nullifyIfStill rule: (columnIndex: Int, reference: SQLValue)?
    ) throws -> RowUpdate? {
        let table = M.table
        let backing = model.persistentBackingData
        let mask = backing.dirtyMask
        guard mask != 0 else { return nil }
        var assignments: [String] = []
        var values: [SQLValue] = []
        var guarded: String?
        for (index, column) in table.columns.enumerated() where mask & (UInt64(1) << UInt64(index)) != 0 {
            let value = column.encode(model)
            if let rule, rule.columnIndex == index, value == .null {
                assignments.append("\"\(column.name)\" = CASE WHEN \"\(column.name)\" IS ? THEN NULL ELSE \"\(column.name)\" END")
                values.append(rule.reference)
                guarded = column.name
            } else {
                assignments.append("\"\(column.name)\" = ?")
                values.append(value)
            }
        }
        values.append(.integer(backing.rowID))
        let returning = "\"id\"" + (guarded.map { ", \"\($0)\"" } ?? "")
        let rows: [[SQLValue]]
        do {
            rows = try db.query(
                "UPDATE \"\(table.tableName)\" SET \(assignments.joined(separator: ", ")) WHERE \"pk\" = ? RETURNING \(returning)",
                values)
        } catch let error as SQLiteError where error.isConstraint {
            throw StoreError(message: "can't update \(table.entityName) \(previousID ?? model.id) -> \(model.id): \(error.message)")
        }
        guard let row = rows.first else {
            return RowUpdate(entity: table.entityName, pk: backing.rowID, id: model.id, previousID: nil, mask: mask, changed: false)
        }
        var update = RowUpdate(entity: table.entityName, pk: backing.rowID, id: UUID(sqlValue: row[0]) ?? model.id,
                               previousID: previousID, mask: mask, changed: true)
        if guarded != nil, row[1] != .null { update.needsRefresh = true }
        return update
    }

    private func clearChanges(_ model: any PersistentModel) {
        model.persistentBackingData.originals = [:]
        model.persistentBackingData.dirtyMask = 0
    }

    private func finishDelete(_ model: any PersistentModel) {
        let backing = model.persistentBackingData
        if registry[model.persistentModelID]?.object === model { registry.removeValue(forKey: model.persistentModelID) }
        backing.context = nil
        backing.isDeleted = true
        backing.originals = [:]
        backing.dirtyMask = 0
    }

    // MARK: - Rollback

    /// Discards every unsaved insert, change and delete, and clears a read
    /// failure.
    func rollback() {
        readFailure = nil
        for key in insertedOrder {
            guard let object = inserted[key] else { continue }
            registry.removeValue(forKey: object.persistentModelID)
            detach(object)
        }
        for entry in followedRefs.values { restoreFollowed(entry) }
        for object in updated.values { restoreOriginals(object) }
        for object in deleted.values {
            restoreOriginals(object)
            object.persistentBackingData.isDeleted = false
        }
        for object in Array(updated.values) + Array(deleted.values) { index(object) }
        inserted.removeAll()
        insertedOrder = []
        updated.removeAll()
        deleted.removeAll()
        unsavedDeletedParents = []
        parentRekeys = [:]
        followedRefs.removeAll()
        boundParents = [:]
        ruleEffects = [:]
        stagedMeta = [:]
        relationGeneration &+= 1
        if isMainContext { bumpGenerations(Set(StoreModelTypes.all.map { $0.entityName })) }
        requeueOwedRefreshes()
    }

    /// Forgets `model` (it moves to another context): false, and nothing
    /// changes, when it has unsaved changes here other than its insert.
    fileprivate func release(_ model: any PersistentModel) -> Bool {
        let key = ObjectIdentifier(model)
        guard updated[key] == nil, deleted[key] == nil, followedRefs[key] == nil, !model.isDeleted,
              !unsavedDeletedParents.contains(where: { $0 === model }) else { return false }
        let entity = Swift.type(of: model).entityName
        if registry[model.persistentModelID]?.object === model { registry.removeValue(forKey: model.persistentModelID) }
        byUUID = byUUID.filter { $0.value.object !== model }
        let wasInserted = inserted.removeValue(forKey: key) != nil
        if wasInserted { insertedOrder.removeAll { $0 == key } }
        boundParents.removeValue(forKey: key)
        ruleEffects.removeValue(forKey: key)
        relationGeneration &+= 1
        detach(model)
        noteLocalChange(entity)
        if wasInserted { noteParentPresenceChange(entity) }
        return true
    }

    private func detach(_ model: any PersistentModel) {
        model.persistentBackingData.context = nil
        model.persistentBackingData.originals = [:]
        model.persistentBackingData.dirtyMask = 0
    }

    private func restoreFollowed(_ entry: FollowedRef) {
        for relation in StoreModelTypes.relations where relation.isChild(entry.child) {
            if entry.child.persistentBackingData.originals[relation.columnIndex] == nil {
                relation.setReference(entry.child, UUID(sqlValue: entry.stored), true)
            }
        }
    }

    private func restoreOriginals(_ object: any PersistentModel) { restoreOpened(object) }

    private func restoreOpened<M: PersistentModel>(_ model: M) {
        let backing = model.persistentBackingData
        let originals = backing.originals
        backing.isLoading = true
        for (index, value) in originals { M.table.columns[index].decode(model, value) }
        backing.isLoading = false
        backing.originals = [:]
        backing.dirtyMask = 0
    }

    // MARK: - Other contexts' saves

    /// Applies other contexts' saves now; a failed read stays owed (logged).
    func processPendingRemoteChanges() {
        do {
            try applyRemoteChanges()
        } catch {
            storeLogger.error("refresh failed, retrying later: \(String(describing: error), privacy: .public)")
        }
    }

    /// Called on every field read: one atomic load unless another context saved.
    func refreshIfOwed() {
        guard !inbox.isEmpty, !isApplyingRemote else { return }
        processPendingRemoteChanges()
    }

    private func applyRemoteChanges() throws {
        guard !inbox.isEmpty, !isApplyingRemote else { return }
        isApplyingRemote = true
        defer { isApplyingRemote = false }
        let changes = inbox.drain()
        guard !changes.isEmpty else { return }
        var remaining = changes
        do {
            for (entity, ops) in changes.rows {
                if let type = StoreModelTypes.type(named: entity) { try refresh(type, ops: ops) }
                remaining.rows.removeValue(forKey: entity)
            }
        } catch {
            inbox.requeue(remaining)
            throw error
        }
        relationGeneration &+= 1
        notifyChildrenOfUnloadedParents(changes)
        if isMainContext { bumpGenerations(Self.queryEntities(changes)) }
    }

    /// An observer of `stay.trip` may have read a parent object that is gone
    /// now (clean objects nobody holds are let go, and the row may since
    /// have been loaded into a new object), so a change to the parent's row
    /// may not reach it through the parent: tell it through the child's
    /// to-one property. Children of changed loaded parents, and children
    /// whose parent isn't loaded (its row may be among the changed), hear it.
    private func notifyChildrenOfUnloadedParents(_ changes: StoreChangeSet) {
        for relation in StoreModelTypes.relations {
            guard let ops = changes.rows[relation.parentEntity] else { continue }
            var changedIDs = Set<UUID>()
            var someUnloaded = false
            for pk in ops.keys {
                if let parent = registry[PersistentIdentifier(entityName: relation.parentEntity, rowID: pk)]?.object {
                    changedIDs.insert(parent.id)
                } else {
                    someUnloaded = true
                }
            }
            for case let child? in registry.values.map(\.object) where relation.isChild(child) && !child.isDeleted {
                guard let ref = relation.reference(child) else { continue }
                if changedIDs.contains(ref) {
                    relation.notifyParentChanged(child)
                } else if someUnloaded {
                    let loaded = byUUID[UUIDKey(entity: relation.parentEntity, id: ref)]?.object
                    if loaded == nil || loaded?.id != ref || loaded?.isDeleted == true { relation.notifyParentChanged(child) }
                }
            }
        }
    }

    private func refresh(_ type: any PersistentModel.Type, ops: [Int64: StoreChangeOp]) throws {
        try refreshOpened(type, ops: ops)
    }

    private func refreshOpened<T: PersistentModel>(_ type: T.Type, ops: [Int64: StoreChangeOp]) throws {
        let table = T.table
        var reload: [Int64] = []
        for (pk, op) in ops {
            let pid = PersistentIdentifier(entityName: table.entityName, rowID: pk)
            guard let object = registry[pid]?.object as? T else { continue }
            if isPending(object) {
                // Never partially refreshed; reloaded after save or rollback
                // (a deleted row is then found missing and let go).
                owedRefresh[table.entityName, default: []].insert(pk)
                continue
            }
            if op == .delete { finishDelete(object) } else { reload.append(pk) }
        }
        guard !reload.isEmpty else { return }
        for start in stride(from: 0, to: reload.count, by: 500) {
            let chunk = Array(reload[start..<min(start + 500, reload.count)])
            let sql = "SELECT \(table.selectList) FROM \"\(table.tableName)\" WHERE \"pk\" IN (\(chunk.map { _ in "?" }.joined(separator: ", ")))"
            let rows = try container.database.read { try $0.query(sql, chunk.map { .integer($0) }) }
            var found = Set<Int64>()
            for row in rows {
                if case .integer(let pk) = row[0] { found.insert(pk) }
                _ = materialize(row, as: T.self)
            }
            // Changed and then deleted before this refresh: gone.
            for pk in chunk where !found.contains(pk) {
                if let object = registry[PersistentIdentifier(entityName: table.entityName, rowID: pk)]?.object,
                   !isPending(object) {
                    finishDelete(object)
                }
            }
        }
    }

    /// Objects that skipped refreshes while dirty get them now.
    private func requeueOwedRefreshes() {
        guard !owedRefresh.isEmpty else { return }
        var owed = StoreChangeSet()
        for (entity, pks) in owedRefresh { for pk in pks { owed.record(entity, pk, .update) } }
        owedRefresh = [:]
        inbox.requeue(owed)
    }

    // MARK: - Housekeeping

    private func noteLocalChange(_ entity: String) {
        if isMainContext { bumpGenerations([entity]) }
        scheduleAutosave()
    }

    /// An unsaved parent insert or delete changes which children match
    /// relationship predicates.
    private func noteParentPresenceChange(_ entity: String) {
        guard isMainContext else { return }
        let children = Set(StoreModelTypes.relations.filter { $0.parentEntity == entity }.map(\.childEntity))
        if !children.isEmpty { bumpGenerations(children) }
    }

    /// The entities whose queries a change set can affect: a parent row
    /// appearing or going changes which children `trip == nil` matches.
    private static func queryEntities(_ changes: StoreChangeSet) -> Set<String> {
        var entities = changes.entities
        for relation in StoreModelTypes.relations where !entities.contains(relation.childEntity) {
            if changes.rows[relation.parentEntity]?.values.contains(where: { $0 != .update }) == true {
                entities.insert(relation.childEntity)
            }
        }
        return entities
    }

    private func bumpGenerations(_ entities: Set<String>) {
        guard !entities.isEmpty else { return }
        let container = container
        if Thread.isMainThread {
            MainActor.assumeIsolated { container.generations.bump(entities) }
        } else {
            Task { @MainActor in container.generations.bump(entities) }
        }
    }

    private func scheduleAutosave() {
        guard autosaveEnabled, isMainContext, !autosaveScheduled else { return }
        autosaveScheduled = true
        let container = container
        let delay = autosaveDelay
        Task { @MainActor in
            if delay > .zero { try? await Task.sleep(for: delay) }
            let context = container.mainContext
            context.autosaveScheduled = false
            guard context.autosaveEnabled && context.hasChanges, context.readFailure == nil else { return }
            do {
                try context.save()
            } catch {
                context.lastAutosaveError = error
                context.autosaveDelay = min(max(context.autosaveDelay * 2, .seconds(1)), .seconds(60))
                storeLogger.error("autosave failed, retrying: \(String(describing: error), privacy: .public)")
                context.scheduleAutosave()
            }
        }
    }

    private func sweepIfNeeded() {
        guard registry.count > sweepThreshold else { return }
        sweep()
        sweepThreshold = max(4_096, registry.count * 2)
    }

    /// Drops the entries of objects that are gone.
    func sweep() {
        registry = registry.filter { $0.value.object != nil }
        byUUID = byUUID.filter { $0.value.object != nil }
    }
}

/// A context's unsaved objects of one kind, also indexed by entity so a
/// fetch looks only at its own entity's.
nonisolated struct PendingDict<Value> {
    /// Advances on every change (an updated object's dirty columns change
    /// only together with a `set` or a removal).
    private(set) var version = 0
    private var storage: [ObjectIdentifier: Value] = [:]
    private var entityOf: [ObjectIdentifier: String] = [:]
    private var byEntity: [String: [ObjectIdentifier: Value]] = [:]

    subscript(key: ObjectIdentifier) -> Value? { storage[key] }

    var isEmpty: Bool { storage.isEmpty }
    var values: Dictionary<ObjectIdentifier, Value>.Values { storage.values }

    func values(of entity: String) -> Dictionary<ObjectIdentifier, Value>.Values {
        (byEntity[entity] ?? [:]).values
    }

    func count(of entity: String) -> Int { byEntity[entity]?.count ?? 0 }

    mutating func set(_ key: ObjectIdentifier, _ value: Value, entity: String) {
        version &+= 1
        storage[key] = value
        entityOf[key] = entity
        byEntity[entity, default: [:]][key] = value
    }

    @discardableResult
    mutating func removeValue(forKey key: ObjectIdentifier) -> Value? {
        guard let value = storage.removeValue(forKey: key) else { return nil }
        version &+= 1
        if let entity = entityOf.removeValue(forKey: key) {
            byEntity[entity]?.removeValue(forKey: key)
            if byEntity[entity]?.isEmpty == true { byEntity.removeValue(forKey: entity) }
        }
        return value
    }

    mutating func removeAll() {
        version &+= 1
        storage = [:]
        entityOf = [:]
        byEntity = [:]
    }
}

/// A weak reference to a registered object.
nonisolated struct WeakModel {
    weak var object: (any PersistentModel)?
    init(_ object: any PersistentModel) { self.object = object }
}

/// A parent's loaded to-many list, valid while `generation` is its context's
/// and the parent still has `parentID`. `excluded` holds the stored children
/// whose reference now points elsewhere: a load reads their references too,
/// so a cache hit registers the same observation dependencies.
nonisolated struct ChildList {
    let generation: Int
    let parentID: UUID
    /// `[C]` for the relationship's child type (cast back without copying).
    let children: Any
    let excluded: Any
}

nonisolated struct PendingVersion: Equatable {
    let updated: Int
    let owed: Int
}
