//
//  FetchDescriptor.swift
//  TravelLog
//
//  FetchDescriptor plus the translation of Foundation `#Predicate`s and
//  `SortDescriptor`s into SQL. A predicate translates by walking its
//  expression tree; whatever doesn't translate is evaluated in memory over
//  the rows the translatable part selected, so a fetch is always exact.
//

import Foundation

nonisolated struct FetchDescriptor<T: PersistentModel>: @unchecked Sendable {
    var predicate: Predicate<T>?
    var sortBy: [SortDescriptor<T>]
    var fetchLimit: Int?
    var fetchOffset: Int?
    var includePendingChanges = true
    /// Accepted for source compatibility; every column is always loaded.
    var propertiesToFetch: [PartialKeyPath<T>] = []
    /// Accepted for source compatibility; relationships load on access.
    var relationshipKeyPathsForPrefetching: [PartialKeyPath<T>] = []

    init(predicate: Predicate<T>? = nil, sortBy: [SortDescriptor<T>] = []) {
        self.predicate = predicate
        self.sortBy = sortBy
    }
}

// MARK: - Sort

nonisolated struct SortPlan {
    /// The ORDER BY list, nil without sort descriptors.
    let orderSQL: String?
    /// False when some descriptor can't be ordered by SQLite the way Swift
    /// orders it (strings sort with localized comparison; unknown key paths).
    let isInSQL: Bool
    /// The columns the order reads (see `PredicatePlan.columnMask`).
    private(set) var columnMask: UInt64 = 0

    init<T: PersistentModel>(_ descriptors: [SortDescriptor<T>], table: ModelTable<T>) {
        guard !descriptors.isEmpty else {
            orderSQL = nil
            isInSQL = true
            return
        }
        var parts: [String] = []
        var inSQL = true
        for descriptor in descriptors {
            columnMask |= descriptor.keyPath.map { table.columnBit(for: $0) } ?? .max
            guard let keyPath = descriptor.keyPath, let name = table.sqlName(for: keyPath),
                  !(table.column(for: keyPath).map { table.columns[$0].isString } ?? false) else {
                inSQL = false
                break
            }
            parts.append("\"\(name)\" \(descriptor.order == .forward ? "ASC" : "DESC")")
        }
        orderSQL = inSQL ? parts.joined(separator: ", ") : nil
        isInSQL = inSQL
    }
}

// MARK: - Predicate
//
// Translation rules (the SQL must select exactly the rows Swift would, or a
// superset that the in-memory pass then filters):
// - every boolean SQL expression is two-valued (never NULL) where its value
//   is read: equality uses IS / IS NOT, comparisons and membership are
//   wrapped in COALESCE(_, 0);
// - except in filter position (the WHERE root and the operands of AND and
//   OR below it), where a NULL rejects a row exactly as 0 does. There
//   comparisons and membership stay bare so SQLite can search an index with
//   them (COALESCE hides the column from the planner). Everywhere else (NOT,
//   ==, !=, ??, operands of a comparison) a NULL would change the answer;
// - an untranslatable operand fails its whole subtree, and the subtree's
//   bindings are discarded with it;
// - only conjuncts of the top-level AND may be dropped (the result is then a
//   superset); under NOT, OR, == or any other operator a failure fails all;
// - TEXT compares with the SWIFT collation (Swift String semantics).

nonisolated struct PredicatePlan {
    /// The WHERE condition; nil means every row.
    var whereSQL: String?
    var binds: [SQLValue] = []
    /// False when part of the predicate didn't translate and must be
    /// evaluated in memory.
    var isExact = true
    /// The SQL tests a relationship (whether the parent row exists).
    var readsRelationship = false
    /// The columns the predicate reads, one bit per column index; all bits
    /// when it isn't translated.
    var columnMask: UInt64 = 0

    init<T: PersistentModel>(_ predicate: Predicate<T>?, table: ModelTable<T>) {
        guard let predicate else { return }
        var mask: UInt64 = 0
        var translation = SQLTranslation(entityName: table.entityName, column: { keyPath in
            mask |= table.columnBit(for: keyPath)
            return table.sqlExpression(for: keyPath)
        })
        translation.allowsPartial = true
        if let sql = translation.translate(predicate.expression, inFilterPosition: true) {
            whereSQL = sql
            binds = translation.binds
            isExact = !translation.isPartial
            readsRelationship = translation.readsRelationship
            columnMask = mask
        } else {
            isExact = false
            columnMask = .max
            #if DEBUG
            print("[Store] predicate on \(table.entityName) evaluated in memory: \(type(of: predicate.expression))")
            #endif
        }
    }
}

/// Translation state while walking a predicate.
nonisolated struct SQLTranslation {
    /// The fetched entity: an identifier of another entity never matches a
    /// row, so it is left to Swift.
    let entityName: String
    /// The SQL expression a key path reads.
    let column: (AnyKeyPath) -> String?
    var binds: [SQLValue] = []
    /// A top-level conjunct was dropped: the SQL selects a superset.
    var isPartial = false
    /// A relationship property was translated.
    var readsRelationship = false
    /// True only along the chain of top-level ANDs.
    var allowsPartial = false
    /// Whether the node being translated is in filter position: the WHERE
    /// root or an operand of AND/OR in filter position. Only there may a
    /// comparison or membership be NULL instead of 0 (WHERE keeps only true,
    /// and AND/OR never turn an unknown operand into true where false would
    /// not be). Set by `translate` for the duration of each node.
    private(set) var inFilterPosition = false

    init(entityName: String, column: @escaping (AnyKeyPath) -> String?) {
        self.entityName = entityName
        self.column = column
    }

    /// Translates a subtree. On failure its bindings are dropped. Only a
    /// conjunction keeps the permission to drop conjuncts. Only AND and OR
    /// pass on filter position (see `inFilterPosition`); every other operand
    /// is translated as a value.
    mutating func translate(_ expression: Any, inFilterPosition position: Bool = false) -> String? {
        guard let node = expression as? any SQLExpressible else { return nil }
        let mark = binds.count
        let saved = allowsPartial
        let savedPosition = inFilterPosition
        if !(node is any SQLConjunctionNode) { allowsPartial = false }
        inFilterPosition = position
        defer {
            allowsPartial = saved
            inFilterPosition = savedPosition
        }
        guard let sql = node.sql(&self) else {
            binds.removeSubrange(mark...)
            return nil
        }
        return sql
    }

    mutating func bind(_ value: Any) -> String? {
        guard let sqlValue = self.value(of: value) else { return nil }
        if case .null = sqlValue { return "NULL" }
        binds.append(sqlValue)
        return "?"
    }

    /// A captured value as SQL; nil when SQL can't compare it the way Swift
    /// does (an identifier of another entity compares by row number only).
    func value(of value: Any) -> SQLValue? {
        var unwrapped = value
        while let optional = unwrapped as? any OptionalValue, let wrapped = optional.wrappedAny { unwrapped = wrapped }
        if let identifier = unwrapped as? PersistentIdentifier, identifier.entityName != entityName { return nil }
        return Self.sqlValue(of: value)
    }

    static func sqlValue(of value: Any) -> SQLValue? {
        if let optional = value as? any OptionalValue {
            guard let wrapped = optional.wrappedAny else { return .null }
            return sqlValue(of: wrapped)
        }
        if let convertible = value as? any SQLValueConvertible { return convertible.sqlValue }
        if let model = value as? any PersistentModel { return model.id.sqlValue }
        if let raw = value as? any RawRepresentable { return sqlValue(of: raw.rawValue) }
        return nil
    }

    /// " COLLATE SWIFT" when the compared values are text.
    static func collation(for type: Any.Type) -> String {
        type == String.self || type == String?.self || type == Substring.self ? " COLLATE SWIFT" : ""
    }
}

nonisolated protocol OptionalValue {
    var wrappedAny: Any? { get }
}

nonisolated extension Optional: OptionalValue {
    nonisolated var wrappedAny: Any? {
        switch self {
        case .some(let wrapped): return wrapped
        case .none: return nil
        }
    }
}

/// A predicate expression that can be written as SQL.
nonisolated protocol SQLExpressible {
    func sql(_ translation: inout SQLTranslation) -> String?
}

/// Marks AND, the one node that may drop an untranslatable side.
nonisolated protocol SQLConjunctionNode {}

/// Marks the predicate's input variable.
nonisolated protocol SQLRowVariable {}

nonisolated extension PredicateExpressions.Variable: SQLRowVariable {}

nonisolated extension PredicateExpressions.Variable: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? { nil }
}

nonisolated extension PredicateExpressions.KeyPath: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        guard root is any SQLRowVariable, let sql = translation.column(keyPath as AnyKeyPath) else { return nil }
        if sql.hasPrefix(ModelTableSQL.relationshipPrefix) { translation.readsRelationship = true }
        return sql
    }
}

nonisolated extension PredicateExpressions.Value: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        translation.bind(value)
    }
}

nonisolated extension PredicateExpressions.NilLiteral: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? { "NULL" }
}

nonisolated extension PredicateExpressions.Equal: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        guard let l = translation.translate(lhs), let r = translation.translate(rhs) else { return nil }
        return "(\(l) IS \(r)\(SQLTranslation.collation(for: LHS.Output.self)))"
    }
}

nonisolated extension PredicateExpressions.NotEqual: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        guard let l = translation.translate(lhs), let r = translation.translate(rhs) else { return nil }
        return "(\(l) IS NOT \(r)\(SQLTranslation.collation(for: LHS.Output.self)))"
    }
}

nonisolated extension PredicateExpressions.Comparison: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        guard let l = translation.translate(lhs), let r = translation.translate(rhs) else { return nil }
        let symbol: String
        switch op {
        case .lessThan: symbol = "<"
        case .lessThanOrEqual: symbol = "<="
        case .greaterThan: symbol = ">"
        case .greaterThanOrEqual: symbol = ">="
        @unknown default: return nil
        }
        let comparison = "(\(l) \(symbol) \(r)\(SQLTranslation.collation(for: LHS.Output.self)))"
        return translation.inFilterPosition ? comparison : "COALESCE(\(comparison), 0)"
    }
}

nonisolated extension PredicateExpressions.Conjunction: SQLExpressible, SQLConjunctionNode {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        let position = translation.inFilterPosition
        let l = translation.translate(lhs, inFilterPosition: position)
        let r = translation.translate(rhs, inFilterPosition: position)
        switch (l, r) {
        case let (l?, r?): return "(\(l) AND \(r))"
        case let (l?, nil) where translation.allowsPartial:
            translation.isPartial = true
            return l
        case let (nil, r?) where translation.allowsPartial:
            translation.isPartial = true
            return r
        default: return nil
        }
    }
}

nonisolated extension PredicateExpressions.Disjunction: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        let position = translation.inFilterPosition
        guard let l = translation.translate(lhs, inFilterPosition: position),
              let r = translation.translate(rhs, inFilterPosition: position) else { return nil }
        return "(\(l) OR \(r))"
    }
}

nonisolated extension PredicateExpressions.Negation: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        translation.translate(wrapped).map { "(NOT \($0))" }
    }
}

nonisolated extension PredicateExpressions.NilCoalesce: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        guard let l = translation.translate(lhs), let r = translation.translate(rhs) else { return nil }
        return "COALESCE(\(l), \(r))"
    }
}

nonisolated extension PredicateExpressions.ForcedUnwrap: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        translation.translate(inner)
    }
}

nonisolated extension PredicateExpressions.SequenceContains: SQLExpressible {
    nonisolated func sql(_ translation: inout SQLTranslation) -> String? {
        // `values.contains($0.column)`: the sequence is a captured value.
        guard let sequence = (self.sequence as? any SQLCapturedValue)?.capturedValue,
              let elements = Self.elements(of: sequence) else { return nil }
        var hasNull = false
        var values: [SQLValue] = []
        for item in elements {
            guard let value = translation.value(of: item) else { return nil }
            if case .null = value { hasNull = true; continue }
            values.append(value)
        }
        // The element's own bindings, re-added once per place it appears.
        let mark = translation.binds.count
        guard let element = translation.translate(self.element) else { return nil }
        let elementBinds = Array(translation.binds[mark...])
        translation.binds.removeSubrange(mark...)
        let collation = SQLTranslation.collation(for: RHS.Output.self)
        // Two-valued like Swift: a NULL element is in the list only when the
        // list holds nil.
        var parts: [String] = []
        if hasNull {
            parts.append("(\(element) IS NULL)")
            translation.binds.append(contentsOf: elementBinds)
        }
        if !values.isEmpty {
            let placeholders = values.map { _ in "?" }.joined(separator: ", ")
            let membership = "(\(element)\(collation) IN (\(placeholders)))"
            // In filter position a NULL element rejects the row either way,
            // and the OR with `IS NULL` above stays in filter position too.
            parts.append(translation.inFilterPosition ? membership : "COALESCE(\(membership), 0)")
            translation.binds.append(contentsOf: elementBinds)
            translation.binds.append(contentsOf: values)
        }
        return parts.isEmpty ? "(0)" : "(\(parts.joined(separator: " OR ")))"
    }

    private static func elements(of value: Any) -> [Any]? {
        guard let sequence = value as? any Sequence else { return nil }
        return array(sequence)
    }

    private static func array<S: Sequence>(_ sequence: S) -> [Any] { sequence.map { $0 as Any } }
}

/// A captured value (a `PredicateExpressions.Value`).
nonisolated protocol SQLCapturedValue {
    var capturedValue: Any { get }
}

nonisolated extension PredicateExpressions.Value: SQLCapturedValue {
    nonisolated var capturedValue: Any { value }
}
