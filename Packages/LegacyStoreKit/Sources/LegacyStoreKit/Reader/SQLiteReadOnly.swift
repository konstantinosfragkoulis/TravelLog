//
//  SQLiteReadOnly.swift
//  LegacyStoreKit
//
//  A read-only SQLite connection for raw counts and the CloudKit metadata
//  tables, which Core Data's model does not describe. Never writes: opened
//  with SQLITE_OPEN_READONLY, so it neither checkpoints nor truncates the WAL.
//

import Foundation
import SQLite3

final class SQLiteReadOnly {
    private var db: OpaquePointer?

    init(url: URL) throws(LegacyStoreError) {
        guard FileManager.default.fileExists(atPath: url.path) else { throw .storeMissing }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let code = handle.map { sqlite3_extended_errcode($0) } ?? rc
            sqlite3_close_v2(handle)
            throw .sqlite(code: code, operation: "open")
        }
        db = handle
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close_v2(db) }

    /// Runs `sql`, calling `row` with a reader for each result row.
    func query(_ sql: String, operation: String, _ row: (Row) throws(LegacyStoreError) -> Void) throws(LegacyStoreError) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw .sqlite(code: sqlite3_extended_errcode(db), operation: operation)
        }
        defer { sqlite3_finalize(statement) }
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { return }
            guard rc == SQLITE_ROW else { throw .sqlite(code: sqlite3_extended_errcode(db), operation: operation) }
            try row(Row(statement: statement))
        }
    }

    func scalarInt(_ sql: String, operation: String) throws(LegacyStoreError) -> Int64 {
        var value: Int64 = 0
        try query(sql, operation: operation) { row throws(LegacyStoreError) in value = row.int(0) ?? 0 }
        return value
    }

    func tableNames() throws(LegacyStoreError) -> Set<String> {
        var names = Set<String>()
        try query("SELECT name FROM sqlite_master WHERE type = 'table'", operation: "listTables") { row throws(LegacyStoreError) in
            if let name = row.text(0) { names.insert(name) }
        }
        return names
    }

    func columnNames(of table: String) throws(LegacyStoreError) -> Set<String> {
        var names = Set<String>()
        try query("PRAGMA table_info(\(Self.quoted(table)))", operation: "tableInfo") { row throws(LegacyStoreError) in
            if let name = row.text(1) { names.insert(name) }
        }
        return names
    }

    func count(table: String) throws(LegacyStoreError) -> Int {
        Int(try scalarInt("SELECT COUNT(*) FROM \(Self.quoted(table))", operation: "count"))
    }

    static func quoted(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    struct Row {
        let statement: OpaquePointer

        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }

        func int(_ column: Int32) -> Int64? {
            isNull(column) ? nil : sqlite3_column_int64(statement, column)
        }

        func text(_ column: Int32) -> String? {
            guard !isNull(column), let pointer = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: pointer)
        }

        func blob(_ column: Int32) -> Data? {
            guard !isNull(column) else { return nil }
            let length = Int(sqlite3_column_bytes(statement, column))
            guard length > 0, let pointer = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: pointer, count: length)
        }
    }
}
