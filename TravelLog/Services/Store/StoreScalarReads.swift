//
//  StoreScalarReads.swift
//  TravelLog
//
//  Read-only scalar reads for aggregate passes that only need a few columns
//  of many rows (the widget snapshot's stats): committed rows only, no model
//  objects, no registration in any context. Pages follow a keyset (each page
//  starts after the previous page's last row) instead of an OFFSET, so a page
//  costs its own rows, not every row before it.
//

import Foundation

nonisolated extension ModelContainer {

    /// Calls `body` with the committed rows matching `predicate`, `pageSize`
    /// at a time, in `order` (ascending) then row order. Each row holds the
    /// values of `columns` in that order. Nothing unsaved in any context is
    /// seen (as with a fresh context's fetch). Every page reads after the
    /// previous page's last key, so a row inserted or deleted between pages
    /// never makes another row appear twice or not at all. An empty match
    /// calls `body` once with no rows. A failed page throws; callers must
    /// discard what they built from earlier pages. `beforePage` runs before
    /// each page (a test checkpoint).
    ///
    /// `predicate` must translate to SQL in full, and `order` must name
    /// columns that are never NULL (a NULL key would stop the keyset).
    func forEachScalarPage<T: PersistentModel>(
        _ type: T.Type,
        columns: [PartialKeyPath<T>],
        matching predicate: Predicate<T>? = nil,
        orderedBy order: [PartialKeyPath<T>],
        pageSize: Int = 2_000,
        beforePage: () throws -> Void = {},
        _ body: ([[SQLValue]]) throws -> Void
    ) throws {
        let table = T.table
        let plan = PredicatePlan(predicate, table: table)
        guard plan.isExact else {
            throw StoreError(message: "\(table.entityName) scalar read: the predicate does not translate to SQL")
        }
        guard let selected = Self.columnNames(columns, in: table),
              let keys = Self.columnNames(order, in: table).map({ $0 + ["\"pk\""] }) else {
            throw StoreError(message: "\(table.entityName) scalar read: a key path is not a column")
        }
        let pageSize = max(pageSize, 1)
        let select = "SELECT \((selected + keys).joined(separator: ", ")) FROM \"\(table.tableName)\""
        let orderBy = " ORDER BY \(keys.joined(separator: ", ")) LIMIT \(pageSize)"
        let keyTuple = "(\(keys.joined(separator: ", ")))"
        let keyPlaceholders = "(\(keys.map { _ in "?" }.joined(separator: ", ")))"
        var lastKey: [SQLValue]?
        repeat {
            try beforePage()
            var conditions: [String] = []
            var binds: [SQLValue] = []
            if let condition = plan.whereSQL {
                conditions.append("(\(condition))")
                binds += plan.binds
            }
            if let lastKey {
                conditions.append("\(keyTuple) > \(keyPlaceholders)")
                binds += lastKey
            }
            let sql = select + (conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")) + orderBy
            let rows = try database.read { try $0.query(sql, binds) }
            try body(rows.map { Array($0.prefix(selected.count)) })
            guard rows.count == pageSize, let last = rows.last else { return }
            lastKey = Array(last.suffix(keys.count))
        } while true
    }

    private static func columnNames<T>(_ keyPaths: [PartialKeyPath<T>], in table: ModelTable<T>) -> [String]? {
        var names: [String] = []
        for keyPath in keyPaths {
            guard let name = table.sqlName(for: keyPath) else { return nil }
            names.append("\"\(name)\"")
        }
        return names
    }
}
