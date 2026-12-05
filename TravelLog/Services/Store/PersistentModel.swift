//
//  PersistentModel.swift
//  TravelLog
//
//  What a stored model is: a final class whose persisted properties are
//  `@Field`s, listed once in its `ModelTable`. Fields report reads to
//  Observation (SwiftUI updates like it did with SwiftData) and report
//  writes to the owning context, which is the whole of dirty tracking.
//

import Foundation
import Observation

// MARK: - Values

/// A Swift value a column can hold.
nonisolated protocol SQLValueConvertible {
    var sqlValue: SQLValue { get }
    init?(sqlValue: SQLValue)
}

nonisolated extension Int: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .integer(Int64(self)) }
    nonisolated init?(sqlValue: SQLValue) {
        switch sqlValue {
        case .integer(let v): self = Int(v)
        case .real(let v): self = Int(v)
        default: return nil
        }
    }
}

nonisolated extension Double: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .real(self) }
    nonisolated init?(sqlValue: SQLValue) {
        switch sqlValue {
        case .real(let v): self = v
        case .integer(let v): self = Double(v)
        default: return nil
        }
    }
}

nonisolated extension Bool: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .integer(self ? 1 : 0) }
    nonisolated init?(sqlValue: SQLValue) {
        guard case .integer(let v) = sqlValue else { return nil }
        self = v != 0
    }
}

nonisolated extension String: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .text(self) }
    nonisolated init?(sqlValue: SQLValue) {
        guard case .text(let v) = sqlValue else { return nil }
        self = v
    }
}

nonisolated extension Date: SQLValueConvertible {
    /// Bit-exact: the stored REAL is `timeIntervalSinceReferenceDate`.
    nonisolated var sqlValue: SQLValue { .real(timeIntervalSinceReferenceDate) }
    nonisolated init?(sqlValue: SQLValue) {
        switch sqlValue {
        case .real(let v): self = Date(timeIntervalSinceReferenceDate: v)
        case .integer(let v): self = Date(timeIntervalSinceReferenceDate: Double(v))
        default: return nil
        }
    }
}

nonisolated extension UUID: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue {
        withUnsafeBytes(of: uuid) { .blob(Data($0)) }
    }
    nonisolated init?(sqlValue: SQLValue) {
        guard case .blob(let data) = sqlValue, data.count == 16 else { return nil }
        self = UUID(uuid: data.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
    }
}

nonisolated extension Data: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .blob(self) }
    nonisolated init?(sqlValue: SQLValue) {
        guard case .blob(let v) = sqlValue else { return nil }
        self = v
    }
}

nonisolated extension Optional: SQLValueConvertible where Wrapped: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { self?.sqlValue ?? .null }
    nonisolated init?(sqlValue: SQLValue) {
        if case .null = sqlValue { self = .none; return }
        guard let wrapped = Wrapped(sqlValue: sqlValue) else { return nil }
        self = .some(wrapped)
    }
}

// MARK: - Identity

/// A row's identity: its entity and its immutable row number (`pk`, never
/// reused). The model's `id` UUID is a separate, changeable column, so a row
/// deleted and replaced by one with the same UUID has a new identifier, as
/// with SwiftData. Objects not yet inserted carry a temporary (negative) row
/// number until `insert`.
nonisolated struct PersistentIdentifier: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    let entityName: String
    let rowID: Int64

    init(entityName: String, rowID: Int64) {
        self.entityName = entityName
        self.rowID = rowID
    }

    /// True for an object that hasn't been inserted into a context yet.
    var isTemporary: Bool { rowID < 0 }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.entityName != rhs.entityName ? lhs.entityName < rhs.entityName : lhs.rowID < rhs.rowID
    }

    var description: String { "\(entityName)/\(rowID)" }
}

nonisolated extension PersistentIdentifier: SQLValueConvertible {
    nonisolated var sqlValue: SQLValue { .integer(rowID) }
    nonisolated init?(sqlValue: SQLValue) { nil }
}

// MARK: - The model protocol

/// A stored model. Conformance is declared on the class itself (`final class
/// Stay: PersistentModel`); because the protocol refines `SendableMetatype`,
/// the class and its extensions are nonisolated, as `@Model` classes were.
/// Equality and hashing are object identity (one object per row per context).
nonisolated protocol PersistentModel: AnyObject, Hashable, Identifiable, Observable, SendableMetatype {
    var id: UUID { get }
    static var table: ModelTable<Self> { get }
    var persistentBackingData: ModelBacking { get }
    init(backing: ModelBacking)
}

nonisolated extension PersistentModel {
    static var entityName: String { table.entityName }

    var persistentModelID: PersistentIdentifier {
        PersistentIdentifier(entityName: Self.table.entityName, rowID: persistentBackingData.rowID)
    }

    /// The context this object is registered in; nil once deleted and saved,
    /// or before insertion.
    var modelContext: ModelContext? { persistentBackingData.context }

    /// True once the object was deleted in its context (before or after save)
    /// or seen deleted by a refresh.
    var isDeleted: Bool { persistentBackingData.isDeleted }

    /// True when the object has unsaved changes in its context.
    var hasChanges: Bool { persistentBackingData.context?.hasChanges(self) ?? false }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

// MARK: - Backing data

/// Per-object bookkeeping. Not observed.
nonisolated final class ModelBacking {
    private static let temporaryLock = NSLock()
    nonisolated(unsafe) private static var lastTemporary: Int64 = 0

    /// Strong, as in SwiftData: a model keeps its context alive. The context
    /// holds clean models weakly, so there is no cycle once nothing outside
    /// holds them.
    var context: ModelContext?
    /// The row number; negative (temporary) until inserted.
    var rowID: Int64
    var isDeleted = false
    /// True while the store writes loaded values into the object: fields then
    /// notify observers but don't mark the object dirty.
    var isLoading = false
    /// Column index -> value before the first unsaved change, for rollback
    /// and for telling a change back to the original apart from a change.
    var originals: [Int: SQLValue] = [:]
    /// Unsaved changed columns.
    var dirtyMask: UInt64 = 0
    /// Related objects linked while either side had no context (graph insert).
    var pendingRelated: [AnyObject] = []
    /// Children linked before either side had a context, keyed by relation name.
    var unattachedChildren: [String: [AnyObject]] = [:]
    /// Loaded to-many lists by relation name (see `ChildList`).
    var childLists: [String: ChildList] = [:]
    let registrar = ObservationRegistrar()

    init() {
        Self.temporaryLock.lock()
        Self.lastTemporary -= 1
        rowID = Self.lastTemporary
        Self.temporaryLock.unlock()
    }
}

// MARK: - Fields

/// A persisted property. Reads register with Observation and pick up other
/// contexts' saves; writes notify observers and mark the column dirty in the
/// owning context.
@propertyWrapper
nonisolated struct Field<Value: SQLValueConvertible & Equatable> {
    var stored: Value

    init(wrappedValue: Value) { stored = wrappedValue }

    @available(*, unavailable, message: "Field is only for PersistentModel classes")
    var wrappedValue: Value {
        get { fatalError() }
        set { fatalError() }
    }

    static subscript<M: PersistentModel>(
        _enclosingInstance instance: M,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<M, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<M, Field<Value>>
    ) -> Value {
        get {
            let backing = instance.persistentBackingData
            if !backing.isLoading, let context = backing.context { context.refreshIfOwed() }
            backing.registrar.access(instance, keyPath: wrappedKeyPath)
            return instance[keyPath: storageKeyPath].stored
        }
        set {
            let backing = instance.persistentBackingData
            // Compare against the current row, not a value another context replaced.
            if !backing.isLoading, let context = backing.context { context.refreshIfOwed() }
            let old = instance[keyPath: storageKeyPath].stored
            guard old != newValue else { return }
            backing.registrar.withMutation(of: instance, keyPath: wrappedKeyPath) {
                instance[keyPath: storageKeyPath].stored = newValue
            }
            if !backing.isLoading, let context = backing.context {
                context.noteFieldChange(instance, keyPath: wrappedKeyPath, old: old.sqlValue, new: newValue.sqlValue)
            }
        }
    }
}

// MARK: - Tables

/// One persisted column of a model.
nonisolated struct ModelColumn<M: PersistentModel>: @unchecked Sendable {
    let name: String
    /// The stored property (dirty tracking, rollback).
    let keyPath: PartialKeyPath<M>
    /// Other key paths that read this column (a relationship property), for
    /// predicates and sorts.
    let aliases: [AnyKeyPath]
    let isString: Bool
    /// The entity a reference column points at (by its UUID).
    let referencedEntity: String?
    let encode: (M) -> SQLValue
    /// Loads a value into a registered object: written to the storage (never
    /// dirty), observers told only when it differs.
    let decode: (M, SQLValue) -> Void
    /// Loads a value into an object nobody can observe yet (just created).
    let decodeFresh: (M, SQLValue) -> Void

    /// A field column: the property, and closures reading and writing its
    /// `Field` storage directly (no key-path projection on the load path):
    /// `.field("start_time", \.startTime, get: { $0._startTime.stored }, set: { $0._startTime.stored = $1 })`.
    static func field<V: SQLValueConvertible & Equatable>(
        _ name: String, _ keyPath: ReferenceWritableKeyPath<M, V>,
        get: @escaping (M) -> V, set: @escaping (M, V) -> Void
    ) -> Self {
        ModelColumn(
            name: name, keyPath: keyPath, aliases: [],
            isString: V.self == String.self || V.self == String?.self, referencedEntity: nil,
            encode: { get($0).sqlValue },
            decode: { model, value in
                guard let v = V(sqlValue: value), get(model) != v else { return }
                model.persistentBackingData.registrar.withMutation(of: model, keyPath: keyPath) { set(model, v) }
            },
            decodeFresh: { model, value in
                if let v = V(sqlValue: value) { set(model, v) }
            })
    }

    /// A to-one relationship column holding the target's UUID: `storage` is
    /// the hidden UUID field (tracked like any field, read and written by
    /// `get`/`set`), `keyPath` the relationship property (so `$0.trip == nil`
    /// translates).
    static func toOne<T: PersistentModel>(
        _ name: String, _ keyPath: KeyPath<M, T?>, storage: ReferenceWritableKeyPath<M, UUID?>,
        get: @escaping (M) -> UUID?, set: @escaping (M, UUID?) -> Void
    ) -> Self {
        ModelColumn(
            name: name, keyPath: storage, aliases: [keyPath], isString: false, referencedEntity: T.entityName,
            encode: { get($0).sqlValue },
            decode: { model, value in
                let v = UUID?(sqlValue: value) ?? nil
                guard get(model) != v else { return }
                model.persistentBackingData.registrar.withMutation(of: model, keyPath: storage) { set(model, v) }
            },
            decodeFresh: { model, value in set(model, UUID?(sqlValue: value) ?? nil) })
    }
}

nonisolated enum ModelTableSQL {
    /// How a relationship property's SQL starts (see `sqlExpression`).
    static let relationshipPrefix = "(CASE WHEN "
}

/// A model's table: entity name, SQL table name and its columns. Column 0 is
/// always `id`. Rows read from it are `[pk, column 0, column 1, ...]`.
nonisolated final class ModelTable<M: PersistentModel>: @unchecked Sendable {
    let entityName: String
    let tableName: String
    let columns: [ModelColumn<M>]
    /// The columns' loaders in order, for the row loops.
    private let decoders: [(M, SQLValue) -> Void]
    private let freshDecoders: [(M, SQLValue) -> Void]
    /// Key path -> column index, aliases included.
    let columnIndex: [AnyKeyPath: Int]
    /// "pk" then the columns.
    let selectList: String
    let insertSQL: String

    init(entity: String, table: String, columns: [ModelColumn<M>]) {
        precondition(columns.first?.name == "id", "column 0 must be id")
        precondition(columns.count <= 64, "dirty mask holds 64 columns")
        entityName = entity
        tableName = table
        self.columns = columns
        decoders = columns.map(\.decode)
        freshDecoders = columns.map(\.decodeFresh)
        var index: [AnyKeyPath: Int] = [:]
        for (i, column) in columns.enumerated() {
            index[column.keyPath] = i
            for alias in column.aliases { index[alias] = i }
        }
        columnIndex = index
        let names = columns.map { "\"\($0.name)\"" }
        selectList = (["\"pk\""] + names).joined(separator: ", ")
        insertSQL = "INSERT INTO \"\(table)\" (\(selectList)) VALUES (\((0...columns.count).map { _ in "?" }.joined(separator: ", ")))"
    }

    func column(for keyPath: AnyKeyPath) -> Int? { columnIndex[keyPath] }

    /// A key path's bit in a column mask: none for `persistentModelID` (the
    /// row number never changes), all bits for one that isn't a column.
    func columnBit(for keyPath: AnyKeyPath) -> UInt64 {
        if keyPath == \M.persistentModelID { return 0 }
        guard let index = column(for: keyPath), index < 64 else { return .max }
        return 1 << UInt64(index)
    }

    /// The SQL column a key path reads: "pk" for `persistentModelID`.
    func sqlName(for keyPath: AnyKeyPath) -> String? {
        if keyPath == \M.persistentModelID { return "pk" }
        return column(for: keyPath).map { columns[$0].name }
    }

    /// The SQL a predicate reads for a key path. A relationship property
    /// reads its reference only when the parent row exists, so a dangling
    /// reference is nil there as it is in Swift.
    func sqlExpression(for keyPath: AnyKeyPath) -> String? {
        guard let name = sqlName(for: keyPath) else { return nil }
        guard let index = column(for: keyPath), keyPath != columns[index].keyPath,
              let entity = columns[index].referencedEntity else { return "\"\(name)\"" }
        guard let parentTable = StoreModelTypes.type(named: entity)?.tableName else { return nil }
        return ModelTableSQL.relationshipPrefix + """
            EXISTS (SELECT 1 FROM "\(parentTable)" WHERE "\(parentTable)"."id" = "\(tableName)"."\(name)") \
            THEN "\(tableName)"."\(name)" END)
            """
    }

    /// `[pk, columns...]` for an INSERT.
    func encodeRow(_ model: M) -> [SQLValue] {
        [.integer(model.persistentBackingData.rowID)] + columns.map { $0.encode(model) }
    }

    /// Writes a loaded row (`[pk, columns...]`) into `model` without marking
    /// it dirty.
    func apply(_ row: [SQLValue], to model: M) {
        let backing = model.persistentBackingData
        let wasLoading = backing.isLoading
        backing.isLoading = true
        defer { backing.isLoading = wasLoading }
        decoders.withUnsafeBufferPointer { decoders in
            row.withUnsafeBufferPointer { values in
                for i in 0..<decoders.count { decoders[i](model, values[i + 1]) }
            }
        }
    }

    /// `apply` for an object just created for the row: nobody can observe
    /// it yet, so values go straight into storage.
    func applyFresh(_ row: [SQLValue], to model: M) {
        freshDecoders.withUnsafeBufferPointer { decoders in
            row.withUnsafeBufferPointer { values in
                for i in 0..<decoders.count { decoders[i](model, values[i + 1]) }
            }
        }
    }
}

// MARK: - Schema and configuration

/// The model types a container stores (SwiftData-shaped).
nonisolated struct Schema: Sendable {
    let types: [any PersistentModel.Type]

    init(_ types: [any PersistentModel.Type]) { self.types = types }
    init(_ types: any PersistentModel.Type...) { self.types = types }

    static func entityName(for type: any PersistentModel.Type) -> String { type.entityName }
}
