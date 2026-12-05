//
//  ModelContainer.swift
//  TravelLog
//
//  The store's container: opens (and migrates) the SQLite database, hands out
//  connections, and tells every live context what other contexts saved.
//

import Foundation
import Observation
import os
import Synchronization
import SQLite3

// MARK: - Configuration

/// Where and how a container stores its data (SwiftData-shaped).
nonisolated struct ModelConfiguration: Sendable {
    /// Accepted for source compatibility; the store itself never talks to
    /// CloudKit (sync is a separate engine).
    enum CloudKitDatabase: Sendable, Equatable {
        case automatic
        case none
        case `private`(String)
    }

    enum GroupContainer: Sendable, Equatable {
        case automatic
        case none
        case identifier(String)
    }

    var name: String
    /// The database file (SwiftData-style: always set; `/dev/null` in memory).
    var url: URL
    var isStoredInMemoryOnly: Bool
    var allowsSave: Bool
    var groupContainer: GroupContainer
    var cloudKitDatabase: CloudKitDatabase

    init(
        _ name: String? = nil,
        schema: Schema? = nil,
        isStoredInMemoryOnly: Bool = false,
        allowsSave: Bool = true,
        groupContainer: GroupContainer = .none,
        cloudKitDatabase: CloudKitDatabase = .none
    ) {
        let name = name ?? "default"
        self.name = name
        self.url = isStoredInMemoryOnly
            ? URL(filePath: "/dev/null") : Self.defaultURL(name: name, groupContainer: groupContainer)
        self.isStoredInMemoryOnly = isStoredInMemoryOnly
        self.allowsSave = allowsSave
        self.groupContainer = groupContainer
        self.cloudKitDatabase = cloudKitDatabase
    }

    init(
        _ name: String? = nil,
        schema: Schema? = nil,
        url: URL,
        allowsSave: Bool = true,
        cloudKitDatabase: CloudKitDatabase = .none
    ) {
        self.name = name ?? url.deletingPathExtension().lastPathComponent
        self.url = url
        self.isStoredInMemoryOnly = false
        self.allowsSave = allowsSave
        self.groupContainer = .none
        self.cloudKitDatabase = cloudKitDatabase
    }

    /// The CloudKit container named by `.private(_:)`, else nil.
    var cloudKitContainerIdentifier: String? {
        if case .private(let identifier) = cloudKitDatabase { return identifier }
        return nil
    }

    /// `<name>.sqlite` in the App Group's or the app's Application Support folder.
    private static func defaultURL(name: String, groupContainer: GroupContainer) -> URL {
        let base: URL
        if case .identifier(let group) = groupContainer,
           let shared = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            base = shared.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        } else {
            base = URL.applicationSupportDirectory
        }
        return base.appending(path: "\(name).sqlite", directoryHint: .notDirectory)
    }
}

// MARK: - Change broadcast

nonisolated enum StoreChangeOp: Int, Sendable {
    case insert = 1
    case update = 2
    case delete = 3
}

/// What one save changed: entity name -> row (pk) -> operation.
nonisolated struct StoreChangeSet: Sendable {
    var rows: [String: [Int64: StoreChangeOp]] = [:]

    var isEmpty: Bool { rows.isEmpty }
    var entities: Set<String> { Set(rows.keys) }

    mutating func record(_ entity: String, _ pk: Int64, _ op: StoreChangeOp) {
        let previous = rows[entity]?[pk]
        // insert then update stays an insert; anything then delete is a delete.
        if previous == .insert && op == .update { return }
        rows[entity, default: [:]][pk] = op
    }

    mutating func merge(_ other: StoreChangeSet) {
        for (entity, ops) in other.rows {
            for (pk, op) in ops { record(entity, pk, op) }
        }
    }
}

/// A context's mailbox for other contexts' saves. Thread-safe; the context
/// drains it on its own isolation.
nonisolated final class ContextInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = StoreChangeSet()
    /// Read on every field access, so lock-free.
    private let hasPending = Atomic<Bool>(false)
    /// Called (outside the lock) after a post; the main context uses it to
    /// hop to the MainActor.
    var onPost: (@Sendable () -> Void)?

    func post(_ changes: StoreChangeSet) {
        lock.lock()
        pending.merge(changes)
        hasPending.store(true, ordering: .releasing)
        let callback = onPost
        lock.unlock()
        callback?()
    }

    /// Cheap check without taking the changes.
    var isEmpty: Bool { !hasPending.load(ordering: .acquiring) }

    func drain() -> StoreChangeSet {
        lock.lock(); defer { lock.unlock() }
        let changes = pending
        pending = StoreChangeSet()
        hasPending.store(false, ordering: .releasing)
        return changes
    }

    /// Puts back changes a context couldn't apply (a failed read): they stay
    /// owed and are retried on the next access.
    func requeue(_ changes: StoreChangeSet) {
        guard !changes.isEmpty else { return }
        lock.lock()
        var merged = changes
        merged.merge(pending)
        pending = merged
        hasPending.store(true, ordering: .releasing)
        lock.unlock()
    }
}

/// Per-entity change counters the main context bumps; `@Query` reads them so
/// views refetch when their entity changes. One observed object per entity,
/// so a save of one entity never invalidates views that read only others.
@MainActor
final class StoreGenerations {
    @MainActor @Observable
    final class Counter {
        var value = 0
    }

    /// Not observed: only each counter's value is.
    private var counters: [String: Counter] = [:]

    private func counter(for entity: String) -> Counter {
        if let counter = counters[entity] { return counter }
        let counter = Counter()
        counters[entity] = counter
        return counter
    }

    func value(for entity: String) -> Int { counter(for: entity).value }

    func bump(_ entities: Set<String>) {
        for entity in entities { counter(for: entity).value += 1 }
    }
}

// MARK: - Database

/// Hands out row numbers (`pk`) at insert time, so an object's
/// PersistentIdentifier is final before its first save. One allocator per
/// database file per process; numbers start past both the table's highest
/// row and its AUTOINCREMENT high-water mark, so none is ever reused. A
/// number given out and never saved is simply skipped.
nonisolated final class RowIDAllocator: @unchecked Sendable {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var shared: [String: RowIDAllocator] = [:]

    private let lock = NSLock()
    private var next: [String: Int64] = [:]

    /// Numbers handed out by a detached database start here, past any row a
    /// store will hold, so they never name a stored row.
    static let detachedBase: Int64 = 1 << 62
    /// The allocator of every detached database (see `StoreDatabase.rowIDs`).
    static let detached: RowIDAllocator = {
        let allocator = RowIDAllocator()
        allocator.floor = detachedBase
        return allocator
    }()

    /// Where numbers start for a table this allocator hasn't seen.
    private var floor: Int64 = 1

    static func forFile(_ path: String) -> RowIDAllocator {
        registryLock.lock(); defer { registryLock.unlock() }
        if let existing = shared[path] { return existing }
        let allocator = RowIDAllocator()
        shared[path] = allocator
        return allocator
    }

    /// Raises each table's next number to the database's high-water mark.
    func prime(tables: [String], from db: SQLiteConnection) throws {
        for table in tables {
            let high = try db.scalarInt("""
                SELECT MAX(COALESCE((SELECT "seq" FROM "sqlite_sequence" WHERE "name" = ?), 0),
                           COALESCE((SELECT MAX("pk") FROM "\(table)"), 0))
                """, [.text(table)])
            lock.lock()
            next[table] = max(next[table] ?? floor, Int64(high) + 1)
            lock.unlock()
        }
    }

    func allocate(_ table: String) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let value = next[table] ?? floor
        next[table] = value + 1
        return value
    }
}

/// Keeps the process alive while a write runs and interrupts the write if
/// the system is about to suspend it (a suspended process holding a WAL
/// write lock would be killed).
///
/// The background time is asked for without waiting. The system's answer
/// can need a free thread of Swift's cooperative pool (seen on iOS 27) or of
/// the global queues before it starts: writers that blocked on the answer
/// from tasks (a few concurrent saves) used up the cooperative pool and the
/// answer never came.
/// The write starts at once; the answer then holds the time until the write
/// ends, or (expired) interrupts it. An answer after the write does nothing.
nonisolated enum StoreWriteActivity {
    /// Off in tests and tools; the app turns it on at launch.
    nonisolated(unsafe) static var isEnabled = false

    /// Asks the system for background time named `reason`: `answer` runs
    /// later on another thread, with `false` once the time is granted (it is
    /// held until `answer` returns) and with `true` when it is refused or
    /// about to run out. Replaceable for checks.
    nonisolated(unsafe) static var requestTime: @Sendable (_ reason: String, _ answer: @escaping @Sendable (Bool) -> Void) -> Void = { reason, answer in
        #if os(iOS)
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason, using: answer)
        #endif
    }

    static func run<T>(_ name: String, interrupt: @escaping @Sendable () -> Void, _ body: () throws -> T) throws -> T {
        guard isEnabled else { return try body() }
        let activity = WriteActivity(interrupt: interrupt)
        requestTime(name) { expired in activity.answer(expired: expired) }
        defer { activity.finish() }
        // Already refused (or run out): don't start the write.
        if activity.isExpired {
            throw SQLiteError(code: SQLITE_INTERRUPT, message: "no background time for a store write", sql: nil)
        }
        return try body()
    }
}

/// One write's background time. Every change is under `state`, so an
/// interrupt is sent only while the write runs and never reaches the next
/// write on the same connection (which clears interrupts as it starts).
private nonisolated final class WriteActivity: Sendable {
    private struct State: Sendable {
        var finished = false
        var expired = false
        var holding = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ended = DispatchSemaphore(value: 0)
    private let interrupt: @Sendable () -> Void

    init(interrupt: @escaping @Sendable () -> Void) { self.interrupt = interrupt }

    var isExpired: Bool { state.withLock { $0.expired } }

    /// The system's answer, on its own thread, possibly after the write.
    func answer(expired: Bool) {
        let hold = state.withLock { s -> Bool in
            guard !s.finished else { return false }
            if expired {
                s.expired = true
                interrupt()
                return false
            }
            guard !s.holding else { return false }
            s.holding = true
            return true
        }
        // Returning ends the background time: keep it until the write ends.
        if hold { ended.wait() }
    }

    func finish() {
        let held = state.withLock { s -> Bool in
            s.finished = true
            return s.holding
        }
        if held { ended.signal() }
    }
}

/// The connections: one writer behind a lock, a small pool of readers (WAL).
/// An in-memory or read-only database uses its single connection for both.
///
/// A database can start detached (no file opened or created): every read and
/// write then throws the retryable `StoreError.notActive` until `attach`.
/// `closeForActivation` checkpoints and closes it again so the file can be
/// renamed.
nonisolated final class StoreDatabase: @unchecked Sendable {
    let path: String
    let isInMemory: Bool
    let isReadOnly: Bool
    private let tables: [String]
    /// Guards `connection` and `attachedRowIDs` reads from any thread; both
    /// change only with `writeLock` (and the read lock) held as well.
    private let stateLock = NSLock()
    private var connection: SQLiteConnection?
    private var attachedRowIDs: RowIDAllocator?
    /// `store_meta` as the writer read it at attach, after migration.
    private var attachedMetaStorage: StoreMetaSnapshot?
    private let writeLock = NSRecursiveLock()
    private let readCondition = NSCondition()
    private var idleReaders: [SQLiteConnection] = []
    private var openReaders = 0
    /// Set while `closeForActivation` runs: reader checkouts throw `notActive`.
    private var isClosing = false
    private let maxReaders = 4
    /// Short: a write that can't get the lock soon fails (retryable) rather
    /// than holding the process near suspension.
    private static let busyTimeoutMilliseconds = 2_000

    /// Opens (creating if needed) and migrates the database at once.
    convenience init(path: String, inMemory: Bool, readOnly: Bool, tables: [String]) throws {
        self.init(detachedPath: path, inMemory: inMemory, readOnly: readOnly, tables: tables)
        try attach(mustExist: false)
    }

    /// A detached database: nothing is opened or created until `attach`.
    init(detachedPath path: String, inMemory: Bool, readOnly: Bool, tables: [String]) {
        self.path = path
        self.isInMemory = inMemory
        self.isReadOnly = readOnly
        self.tables = tables
    }

    var isAttached: Bool { stateLock.withLock { connection != nil } }

    /// Row numbers for inserts. Before `attach` (nothing should insert then)
    /// they come from a range no stored row uses, and a save of such an
    /// object fails after attach instead of colliding with a stored row.
    var rowIDs: RowIDAllocator { stateLock.withLock { attachedRowIDs } ?? RowIDAllocator.detached }

    /// `store_meta` as it stood when the database was attached (nil while
    /// detached). It never changes after: later writes are not in it.
    var attachedMeta: StoreMetaSnapshot? { stateLock.withLock { attachedMetaStorage } }

    /// Opens the file (or the in-memory database), runs `verify` on its
    /// `store_meta` before anything is written, then migrates it and primes
    /// the row numbers. With `mustExist`, a missing file throws
    /// `StoreError.storeMissing` and nothing is created. `verify` reads an
    /// existing file through a read-only connection, so a refused file keeps
    /// its contents and any WAL frames (SQLite may leave empty `-wal`/`-shm`
    /// sidecars). On any failure the database stays detached and the file as
    /// it was (migrations aside).
    func attach(mustExist: Bool, verify: ((StoreMetaSnapshot) throws -> Void)? = nil) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !isAttached else { throw StoreError(message: "the store is already attached") }
        if !isInMemory {
            if mustExist {
                guard FileManager.default.fileExists(atPath: path) else { throw StoreError.storeMissing }
            } else if !isReadOnly {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            }
        }
        var verified: StoreMetaSnapshot?
        if let verify, !isInMemory, FileManager.default.fileExists(atPath: path) {
            // Closing a read-write connection can checkpoint a hot WAL into
            // the file: check identity read-only first.
            let probe = try Self.openForInspection(path)
            let snapshot: StoreMetaSnapshot
            do {
                snapshot = try StoreMetaSnapshot(reading: probe)
            } catch {
                try? probe.close()
                throw error
            }
            try probe.close()
            try verify(snapshot)
            verified = snapshot
        }
        let writer = try SQLiteConnection(
            path: isInMemory ? ":memory:" : path, readOnly: isReadOnly, mustExist: mustExist && !isInMemory)
        let rowIDs = isInMemory ? RowIDAllocator() : RowIDAllocator.forFile(path)
        do {
            try writer.execute("PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds)")
            if let verified {
                // The file opened must be the one verified (nothing replaced
                // or changed it in between): checked before any write.
                guard try StoreMetaSnapshot(reading: writer).values == verified.values else {
                    throw StoreError(message: "the store changed while it was being attached", isRetryable: true)
                }
            } else if let verify {
                // A file created by this open (or an in-memory one).
                try verify(StoreMetaSnapshot(reading: writer))
            }
            if isReadOnly {
                try writer.execute("PRAGMA query_only = 1")
            } else {
                if !isInMemory {
                    try writer.execute("PRAGMA journal_mode = WAL")
                    Self.protect(path)
                }
                // FULL: a commit is on disk before save returns, so progress
                // recorded elsewhere after a save never runs ahead of the data.
                try writer.execute("PRAGMA synchronous = FULL; PRAGMA temp_store = MEMORY")
                try Self.migrate(writer)
                try rowIDs.prime(tables: tables, from: writer)
            }
        } catch {
            try? writer.close()
            throw error
        }
        // Read before the store goes live: a store that attached always has it.
        let meta: StoreMetaSnapshot
        do {
            meta = try StoreMetaSnapshot(reading: writer)
        } catch {
            try? writer.close()
            throw error
        }
        readCondition.lock()
        stateLock.withLock {
            connection = writer
            attachedRowIDs = rowIDs
            attachedMetaStorage = meta
        }
        readCondition.unlock()
    }

    /// A read-only connection to a file nothing has open that never writes
    /// it or its WAL. Immutable reads assume nothing writes the file while
    /// they run (the caller owns its lifecycle); `attach` re-reads what it
    /// verified through its writer. A checkpointed file (no `-wal`, or an empty one) is
    /// read as immutable, since SQLite can't open a WAL database read-only
    /// without its sidecars; a `-wal` with frames is read through.
    static func openForInspection(_ path: String) throws -> SQLiteConnection {
        guard FileManager.default.fileExists(atPath: path) else { throw StoreError.storeMissing }
        let db = try SQLiteConnection(path: path, readOnly: true, mustExist: true, immutable: try walSize(path) == 0)
        do {
            try db.execute("PRAGMA busy_timeout = \(busyTimeoutMilliseconds)")
        } catch {
            try? db.close()
            throw error
        }
        return db
    }

    /// Readable in the background after the first unlock, on the database
    /// and its WAL sidecars (created by now: WAL mode opened them).
    private static func protect(_ path: String) {
        #if os(iOS)
        for file in [path, path + "-wal", path + "-shm"] where FileManager.default.fileExists(atPath: file) {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file)
        }
        #endif
    }

    private static func migrate(_ writer: SQLiteConnection) throws {
        let version = try writer.scalarInt("PRAGMA user_version")
        let migrations = StoreSchemaSQL.migrations
        guard version <= migrations.count else {
            throw SQLiteError(code: SQLITE_ERROR,
                              message: "store schema \(version) is newer than this build (\(migrations.count))", sql: nil)
        }
        for next in version..<migrations.count {
            try writer.transaction {
                try writer.execute(migrations[next])
                try writer.execute("PRAGMA user_version = \(next + 1)")
            }
        }
    }

    /// Stops the write in progress, if any (from any thread).
    func interruptWrites() { stateLock.withLock { connection?.interrupt() } }

    /// Runs `body` on the writer connection, serialized with every other
    /// write, under a background-time assertion.
    func write<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        writeLock.lock(); defer { writeLock.unlock() }
        guard let writer = connection else { throw StoreError.notActive }
        writer.clearInterrupt()
        return try StoreWriteActivity.run("TravelLog store write", interrupt: { [weak self] in self?.interruptWrites() }) {
            try body(writer)
        }
    }

    /// Runs `body` on a reader connection (the writer for in-memory and
    /// read-only databases).
    func read<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        if isInMemory || isReadOnly {
            writeLock.lock(); defer { writeLock.unlock() }
            guard let writer = connection else { throw StoreError.notActive }
            writer.clearInterrupt()
            return try body(writer)
        }
        let reader = try checkoutReader()
        defer { returnReader(reader) }
        return try body(reader)
    }

    private func checkoutReader() throws -> SQLiteConnection {
        readCondition.lock()
        defer { readCondition.unlock() }
        while true {
            guard !isClosing, isAttached else { throw StoreError.notActive }
            if let reader = idleReaders.popLast() { return reader }
            if openReaders < maxReaders {
                openReaders += 1
                do {
                    let reader = try SQLiteConnection(path: path, readOnly: false, mustExist: true)
                    try reader.execute(
                        "PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds); PRAGMA query_only = 1; PRAGMA temp_store = MEMORY")
                    return reader
                } catch {
                    openReaders -= 1
                    throw error
                }
            }
            readCondition.wait()
        }
    }

    private func returnReader(_ reader: SQLiteConnection) {
        readCondition.lock()
        idleReaders.append(reader)
        readCondition.broadcast()
        readCondition.unlock()
    }

    // MARK: Closing for activation

    /// Makes the file safe to rename and detaches: waits (up to
    /// `readerTimeout`) for readers in use, checkpoints the WAL into the
    /// database (`TRUNCATE`; the result must report no busy reader and every
    /// frame checkpointed), closes every connection with a checked close, and
    /// requires the `-wal` to be gone or empty. Any failure throws a retryable
    /// error and leaves the files as they were and the database attached and
    /// usable (a `-wal` that another connection refilled after the checkpoint
    /// is found after closing: the database then reattaches, or says in the
    /// error that it stayed detached). Calling it on a
    /// detached database only re-checks the `-wal`.
    func closeForActivation(readerTimeout: TimeInterval = 5) throws {
        guard !isInMemory else { throw StoreError(message: "an in-memory store has no file to activate") }
        writeLock.lock(); defer { writeLock.unlock() }
        guard let writer = connection else {
            try Self.checkpointClosedFile(path)
            return
        }
        // An earlier interrupt must not fail this attempt's checkpoint.
        writer.clearInterrupt()
        // Quiesce the readers: no new checkouts, wait for those in use.
        readCondition.lock()
        isClosing = true
        let deadline = Date(timeIntervalSinceNow: readerTimeout)
        while openReaders > idleReaders.count {
            if !readCondition.wait(until: deadline) {
                isClosing = false
                readCondition.unlock()
                throw StoreError(message: "a store reader is still in use", isRetryable: true)
            }
        }
        let readers = idleReaders
        readCondition.unlock()

        var closedReaders = 0
        do {
            try Self.checkpoint(writer)
            for reader in readers {
                try reader.close()
                closedReaders += 1
            }
            try stateLock.withLock {
                try writer.close()
                connection = nil
                attachedRowIDs = nil
                attachedMetaStorage = nil
            }
        } catch {
            // Closed readers leave the pool (it reopens on demand).
            readCondition.lock()
            idleReaders = Array(readers.dropFirst(closedReaders))
            openReaders -= closedReaders
            isClosing = false
            readCondition.unlock()
            throw Self.retryable(error)
        }
        readCondition.lock()
        idleReaders = []
        openReaders = 0
        isClosing = false
        readCondition.unlock()
        do {
            try Self.requireEmptyWAL(path)
        } catch {
            // Someone else wrote after the checkpoint: stay usable. If even
            // that fails, the database stays detached; another
            // closeForActivation (or attach) recovers.
            do {
                try attach(mustExist: true)
            } catch let reattach {
                throw StoreError(
                    message: "\(error); reattaching failed too, the store is detached: \(reattach)", isRetryable: true)
            }
            throw error
        }
    }

    /// `PRAGMA wal_checkpoint(TRUNCATE)`, checked: a busy reader or frames
    /// left behind throw.
    private static func checkpoint(_ db: SQLiteConnection) throws {
        let row = try db.query("PRAGMA wal_checkpoint(TRUNCATE)").first ?? []
        guard row.count == 3, case .integer(let busy) = row[0], case .integer(let log) = row[1],
              case .integer(let checkpointed) = row[2] else {
            throw StoreError(message: "wal_checkpoint returned no result", isRetryable: true)
        }
        guard busy == 0, log == checkpointed else {
            throw StoreError(
                message: "WAL checkpoint incomplete (busy \(busy), \(checkpointed) of \(log) frames)", isRetryable: true)
        }
    }

    /// A detached database's file: if its `-wal` still holds frames, opens
    /// it (never creating it), checkpoints and closes it again.
    private static func checkpointClosedFile(_ path: String) throws {
        guard try walSize(path) > 0 else { return }
        do {
            let db = try SQLiteConnection(path: path, readOnly: false, mustExist: true)
            do {
                try db.execute("PRAGMA busy_timeout = \(busyTimeoutMilliseconds)")
                try checkpoint(db)
            } catch {
                try? db.close()
                throw error
            }
            try db.close()
        } catch {
            throw retryable(error)
        }
        try requireEmptyWAL(path)
    }

    private static func requireEmptyWAL(_ path: String) throws {
        let size = try walSize(path)
        guard size == 0 else {
            throw StoreError(message: "the store's -wal still holds \(size) bytes after closing", isRetryable: true)
        }
    }

    /// The `-wal`'s size, 0 when there is none; any other failure to read
    /// it throws (retryable), never reads as empty.
    static func walSize(_ path: String) throws -> Int {
        var info = stat()
        guard lstat(path + "-wal", &info) == 0 else {
            let code = errno
            if code == ENOENT { return 0 }
            throw StoreError(message: "can't inspect the store's -wal (errno \(code))", isRetryable: true)
        }
        return Int(info.st_size)
    }

    /// Every closeForActivation failure is retryable (a SQLite error keeps
    /// its own code and message).
    private static func retryable(_ error: Error) -> Error {
        if let error = error as? StoreError, !error.isRetryable {
            return StoreError(message: error.message, isRetryable: true)
        }
        if let error = error as? SQLiteError, !error.isRetryable {
            return StoreError(message: error.description, isRetryable: true)
        }
        return error
    }

    // MARK: Contents

    /// True when any entity table holds a row. `store_meta`, `change_log`
    /// and the `sync_*` tables never count; a missing table counts as empty.
    static func hasEntityRows(_ db: SQLiteConnection) throws -> Bool {
        for table in StoreModelTypes.all.map({ $0.tableName }) {
            let exists = try db.scalarInt(
                "SELECT EXISTS (SELECT 1 FROM \"sqlite_master\" WHERE \"type\" = 'table' AND \"name\" = ?)", [.text(table)])
            guard exists == 1 else { continue }
            if try db.scalarInt("SELECT EXISTS (SELECT 1 FROM \"\(table)\")") == 1 { return true }
        }
        return false
    }
}

/// `store_meta` as read when a database is attached, for identity checks
/// (`store_id`, a migration receipt) before anything is written. Empty when
/// the file has no `store_meta` table.
nonisolated struct StoreMetaSnapshot: Sendable {
    let values: [String: SQLValue]

    /// The database's identity (`store_meta.store_id`), if it has one.
    var storeID: UUID? { values["store_id"].flatMap { UUID(sqlValue: $0) } }

    init(values: [String: SQLValue]) { self.values = values }

    init(reading db: SQLiteConnection) throws {
        let hasTable = try db.scalarInt(
            "SELECT EXISTS (SELECT 1 FROM \"sqlite_master\" WHERE \"type\" = 'table' AND \"name\" = 'store_meta')")
        guard hasTable == 1 else {
            values = [:]
            return
        }
        var values: [String: SQLValue] = [:]
        for row in try db.query("SELECT \"key\", \"value\" FROM \"store_meta\"") {
            if case .text(let key) = row[0] { values[key] = row[1] }
        }
        self.values = values
    }
}

// MARK: - Container

nonisolated final class ModelContainer: @unchecked Sendable {
    let schema: Schema
    let configurations: [ModelConfiguration]
    let database: StoreDatabase
    /// The sync layer's local-change callback (`StoreSyncAdapter`).
    let syncHooks = StoreSyncHooks()

    private let inboxLock = NSLock()
    private var inboxes: [WeakInbox] = []

    @MainActor private var mainContextStorage: ModelContext?
    @MainActor private var generationsStorage: StoreGenerations?

    /// The origin new contexts stamp on their change_log rows
    /// (`StoreChangeRecord.local` unless set; a migration staging store sets
    /// `.migrated` before creating any context).
    var defaultChangeOrigin: Int {
        get { defaultOrigin.load(ordering: .acquiring) }
        set { defaultOrigin.store(newValue, ordering: .releasing) }
    }
    private let defaultOrigin = Atomic<Int>(StoreChangeRecord.local)

    init(for schema: Schema, configurations: [ModelConfiguration]) throws {
        let configuration = configurations.first ?? ModelConfiguration()
        self.schema = schema
        self.configurations = [configuration]
        database = Self.database(for: configuration)
        try database.attach(mustExist: false)
    }

    convenience init(for schema: Schema, configurations: ModelConfiguration...) throws {
        try self.init(for: schema, configurations: configurations)
    }

    convenience init(for types: any PersistentModel.Type..., configurations: ModelConfiguration...) throws {
        try self.init(for: Schema(types), configurations: configurations)
    }

    /// A container whose database is detached: no file is opened or
    /// created, and every read and write throws `StoreError.notActive`
    /// until `attach`.
    init(detachedFor schema: Schema, configuration: ModelConfiguration) {
        self.schema = schema
        self.configurations = [configuration]
        database = Self.database(for: configuration)
    }

    private static func database(for configuration: ModelConfiguration) -> StoreDatabase {
        let tables = StoreModelTypes.all.map { $0.tableName }
        if configuration.isStoredInMemoryOnly {
            return StoreDatabase(detachedPath: ":memory:", inMemory: true, readOnly: false, tables: tables)
        }
        return StoreDatabase(
            detachedPath: configuration.url.path(percentEncoded: false),
            inMemory: false, readOnly: !configuration.allowsSave, tables: tables)
    }

    var isAttached: Bool { database.isAttached }

    /// Opens the configured file and makes the store live (see
    /// `StoreDatabase.attach`). `verify` sees `store_meta` before anything
    /// is written; throwing from it leaves the store detached and the file
    /// untouched. Contexts created before attach work from then on.
    func attach(mustExist: Bool, verify: ((StoreMetaSnapshot) throws -> Void)? = nil) throws {
        try database.attach(mustExist: mustExist, verify: verify)
    }

    /// Checkpoints, closes and detaches the database so its file can be
    /// renamed (see `StoreDatabase.closeForActivation`); every failure is
    /// retryable and leaves the files as they were. Contexts must hold no
    /// unsaved changes they need: later saves throw `notActive`.
    func closeForActivation(readerTimeout: TimeInterval = 5) throws {
        try database.closeForActivation(readerTimeout: readerTimeout)
    }

    /// For checks made at activation only, before anything writes
    /// `store_meta`: it now, or, when that can't be read, as it stood at
    /// attach (the same until then). Throws only while detached. Later
    /// readers read it live: after a write the attach copy is stale.
    func activationStoreMeta() throws -> StoreMetaSnapshot {
        do {
            return try database.read { try StoreMetaSnapshot(reading: $0) }
        } catch {
            guard let attached = database.attachedMeta else { throw error }
            return attached
        }
    }

    /// True when any entity table holds a row (never `store_meta`,
    /// `change_log` or `sync_*`).
    func isPopulated() throws -> Bool {
        try database.read { try StoreDatabase.hasEntityRows($0) }
    }

    /// `isPopulated()` for a store file nothing has open: read without
    /// writing it or its WAL (`StoreDatabase.openForInspection`), never
    /// created (a missing file throws `StoreError.storeMissing`).
    static func isPopulated(storeAt url: URL) throws -> Bool {
        let db = try StoreDatabase.openForInspection(url.path(percentEncoded: false))
        let populated: Bool
        do {
            populated = try StoreDatabase.hasEntityRows(db)
        } catch {
            try? db.close()
            throw error
        }
        try db.close()
        return populated
    }

    /// The MainActor context views use.
    @MainActor var mainContext: ModelContext {
        if let context = mainContextStorage { return context }
        let context = ModelContext(self, isMainContext: true)
        mainContextStorage = context
        context.inbox.onPost = { [weak self] in
            Task { @MainActor in self?.mainContextStorage?.processPendingRemoteChanges() }
        }
        return context
    }

    @MainActor var generations: StoreGenerations {
        if let generations = generationsStorage { return generations }
        let generations = StoreGenerations()
        generationsStorage = generations
        return generations
    }

    func register(_ inbox: ContextInbox) {
        inboxLock.lock(); defer { inboxLock.unlock() }
        inboxes.removeAll { $0.inbox == nil }
        inboxes.append(WeakInbox(inbox: inbox))
    }

    /// Tells every other live context what a save changed.
    func broadcast(_ changes: StoreChangeSet, from sender: ContextInbox?) {
        guard !changes.isEmpty else { return }
        inboxLock.lock()
        let targets = inboxes.compactMap(\.inbox).filter { $0 !== sender }
        inboxLock.unlock()
        for inbox in targets { inbox.post(changes) }
    }

    private struct WeakInbox {
        weak var inbox: ContextInbox?
    }
}
