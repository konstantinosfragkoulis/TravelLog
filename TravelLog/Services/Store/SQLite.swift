//
//  SQLite.swift
//  TravelLog
//
//  The thin sqlite3 wrapper under the store: one connection, cached prepared
//  statements, typed values. Callers serialize access (StoreDatabase's locks);
//  a connection is never used from two threads at once.
//

import Foundation
import SQLite3
import Synchronization

/// One SQLite value as stored. Dates are REAL seconds since the reference
/// date, UUIDs 16-byte BLOBs, Bools INTEGER 0/1.
nonisolated enum SQLValue: Sendable, Equatable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

nonisolated struct SQLiteError: Error, CustomStringConvertible, Sendable {
    let code: Int32
    let message: String
    let sql: String?

    var description: String {
        "SQLite error \(code): \(message)" + (sql.map { " [\($0.prefix(200))]" } ?? "")
    }

    /// A UNIQUE or PRIMARY KEY violation.
    var isConstraint: Bool { code & 0xFF == SQLITE_CONSTRAINT }

    /// A failure that can pass (locked files before first unlock, a busy
    /// writer, an interrupted write, I/O): retry later, never treat the
    /// store as empty or corrupt.
    var isRetryable: Bool {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_IOERR, SQLITE_CANTOPEN, SQLITE_PERM, SQLITE_AUTH, SQLITE_INTERRUPT,
             SQLITE_FULL, SQLITE_READONLY:
            return true
        default:
            return false
        }
    }
}

/// The `SWIFT` collation: orders and equates TEXT exactly as Swift's
/// `String` `<` and `==` do (canonical equivalence), so SQL and in-memory
/// predicate evaluation agree.
private nonisolated func swiftCollation(
    _ context: UnsafeMutableRawPointer?, _ lhsCount: Int32, _ lhs: UnsafeRawPointer?, _ rhsCount: Int32,
    _ rhs: UnsafeRawPointer?
) -> Int32 {
    let a = decodeUTF8(lhs, Int(lhsCount))
    let b = decodeUTF8(rhs, Int(rhsCount))
    return a == b ? 0 : (a < b ? -1 : 1)
}

nonisolated func decodeUTF8(_ pointer: UnsafeRawPointer?, _ count: Int) -> String {
    guard let pointer, count > 0 else { return "" }
    return String(decoding: UnsafeRawBufferPointer(start: pointer, count: count), as: UTF8.self)
}

nonisolated(unsafe) private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One sqlite3 connection. Not thread-safe by itself.
nonisolated final class SQLiteConnection {
    let handle: OpaquePointer
    let path: String
    private var statements: [String: OpaquePointer] = [:]
    /// When each cached statement was last handed out (a use counter), so a
    /// full cache evicts its least recently used entry instead of all of them:
    /// a burst of one-off SQL (membership lists of many lengths) no longer
    /// re-prepares every hot statement.
    private var lastUse: [String: UInt64] = [:]
    private var useClock: UInt64 = 0
    private static let statementCacheLimit = 256
    /// A statement binding more values than this is a one-off membership list
    /// (its text changes with the list's length) and can hold over a megabyte
    /// of SQLite memory: it is finalized after use, never cached.
    private static let cachedParameterLimit = 256

    /// Set by a successful `close()`; the handle is gone.
    private(set) var isClosed = false

    /// Opens the database at `path`, creating it unless `readOnly` or
    /// `mustExist` (then a missing file fails and nothing is created);
    /// `":memory:"` gives a private in-memory database. `immutable` (read-only
    /// only) reads the main file as is, with no locks and no `-wal`/`-shm`:
    /// only for a file nothing else has open and whose WAL is checkpointed.
    init(path: String, readOnly: Bool, mustExist: Bool = false, immutable: Bool = false) throws {
        var db: OpaquePointer?
        var flags = (readOnly ? SQLITE_OPEN_READONLY
                     : (mustExist ? SQLITE_OPEN_READWRITE : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)))
            | SQLITE_OPEN_NOMUTEX
        var filename = path
        if immutable && readOnly {
            flags |= SQLITE_OPEN_URI
            filename = "file:" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + "?immutable=1"
        }
        let rc = sqlite3_open_v2(filename, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close_v2(db) }
            throw SQLiteError(code: rc, message: message, sql: nil)
        }
        handle = db
        self.path = path
        sqlite3_extended_result_codes(db, 1)
        let rc2 = sqlite3_create_collation_v2(db, "SWIFT", SQLITE_UTF8, nil, swiftCollation, nil)
        guard rc2 == SQLITE_OK else { throw SQLiteError(code: rc2, message: "collation", sql: nil) }
    }

    /// Set by `interrupt()` until `clearInterrupt()`: every later statement
    /// fails too, so an interrupt that lands between statements still stops
    /// the write (sqlite3_interrupt alone is a no-op on an idle connection).
    private let interruptRequested = Atomic<Bool>(false)

    /// Stops the statement running on this connection and every later one
    /// until `clearInterrupt()` (from any thread); they fail with
    /// SQLITE_INTERRUPT and the transaction rolls back.
    func interrupt() {
        interruptRequested.store(true, ordering: .releasing)
        sqlite3_interrupt(handle)
    }

    func clearInterrupt() { interruptRequested.store(false, ordering: .releasing) }

    private func checkInterrupt(_ sql: String) throws {
        // ROLLBACK always runs: it is how an interrupted transaction ends.
        guard interruptRequested.load(ordering: .acquiring), sql != "ROLLBACK" else { return }
        throw SQLiteError(code: SQLITE_INTERRUPT, message: "interrupted", sql: sql)
    }

    deinit {
        guard !isClosed else { return }
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    /// Finalizes the cached statements and closes the connection, checking
    /// the result (a statement still unfinalized elsewhere makes it fail
    /// with SQLITE_BUSY). On failure the connection stays open and usable.
    func close() throws {
        guard !isClosed else { return }
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        lastUse.removeAll()
        let rc = sqlite3_close(handle)
        guard rc == SQLITE_OK else { throw error(rc, nil) }
        isClosed = true
    }

    var lastErrorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    func error(_ code: Int32, _ sql: String?) -> SQLiteError {
        SQLiteError(code: code, message: lastErrorMessage, sql: sql)
    }

    /// Runs one or more statements without results or bindings.
    func execute(_ sql: String) throws {
        try checkInterrupt(sql)
        var message: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &message)
        if rc != SQLITE_OK {
            let text = message.map { String(cString: $0) } ?? lastErrorMessage
            sqlite3_free(message)
            throw SQLiteError(code: rc, message: text, sql: sql)
        }
    }

    /// A prepared statement for `sql`, and whether the cache owns it (an
    /// uncached one must be finalized by the caller after use).
    private func statement(for sql: String) throws -> (statement: OpaquePointer, cached: Bool) {
        try checkInterrupt(sql)
        useClock &+= 1
        if let cached = statements[sql] {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            lastUse[sql] = useClock
            return (cached, true)
        }
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard rc == SQLITE_OK, let statement else { throw error(rc, sql) }
        if sqlite3_bind_parameter_count(statement) > Int32(Self.cachedParameterLimit) {
            return (statement, false)
        }
        if statements.count >= Self.statementCacheLimit,
           let oldest = lastUse.min(by: { $0.value < $1.value })?.key,
           let evicted = statements.removeValue(forKey: oldest) {
            sqlite3_finalize(evicted)
            lastUse.removeValue(forKey: oldest)
        }
        statements[sql] = statement
        lastUse[sql] = useClock
        return (statement, true)
    }

    private func bind(_ values: [SQLValue], to statement: OpaquePointer, sql: String) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(statement, index)
            case .integer(let v): rc = sqlite3_bind_int64(statement, index, v)
            case .real(let v): rc = sqlite3_bind_double(statement, index, v)
            case .text(let v):
                // Explicit byte length: embedded NULs are kept.
                var text = v
                rc = text.withUTF8 { buffer in
                    sqlite3_bind_text(
                        statement, index,
                        UnsafeRawPointer(buffer.baseAddress ?? UnsafePointer(bitPattern: 1)!)
                            .assumingMemoryBound(to: CChar.self),
                        Int32(buffer.count), sqliteTransient)
                }
            case .blob(let v):
                rc = v.withUnsafeBytes { raw in
                    // A zero-length blob still binds as a blob, not NULL.
                    sqlite3_bind_blob(statement, index, raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1),
                                      Int32(v.count), sqliteTransient)
                }
            }
            guard rc == SQLITE_OK else { throw error(rc, sql) }
        }
    }

    private func column(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            // text before bytes, as SQLite documents.
            let text = sqlite3_column_text(statement, index)
            return .text(decodeUTF8(text.map(UnsafeRawPointer.init), Int(sqlite3_column_bytes(statement, index))))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }

    /// Runs a statement and returns every row.
    func query(_ sql: String, _ values: [SQLValue] = []) throws -> [[SQLValue]] {
        let (statement, cached) = try statement(for: sql)
        defer { if cached { sqlite3_reset(statement) } else { sqlite3_finalize(statement) } }
        try bind(values, to: statement, sql: sql)
        let count = sqlite3_column_count(statement)
        var rows: [[SQLValue]] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc, sql) }
            var row: [SQLValue] = []
            row.reserveCapacity(Int(count))
            for i in 0..<count { row.append(column(statement, i)) }
            rows.append(row)
        }
        return rows
    }

    /// Runs a statement for its effect; returns the number of rows changed.
    @discardableResult
    func run(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        let (statement, cached) = try statement(for: sql)
        defer { if cached { sqlite3_reset(statement) } else { sqlite3_finalize(statement) } }
        try bind(values, to: statement, sql: sql)
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            if rc == SQLITE_ROW { continue }
            throw error(rc, sql)
        }
        return Int(sqlite3_changes(handle))
    }

    func scalarInt(_ sql: String, _ values: [SQLValue] = []) throws -> Int {
        guard case .integer(let v)? = try query(sql, values).first?.first else { return 0 }
        return Int(v)
    }

    var isInTransaction: Bool { sqlite3_get_autocommit(handle) == 0 }

    /// Runs `body` inside BEGIN IMMEDIATE ... COMMIT, rolling back on error.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
