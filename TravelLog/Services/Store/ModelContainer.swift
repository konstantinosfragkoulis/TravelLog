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
            next[table] = max(next[table] ?? 1, Int64(high) + 1)
            lock.unlock()
        }
    }

    func allocate(_ table: String) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let value = next[table] ?? 1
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
nonisolated final class StoreDatabase: @unchecked Sendable {
    let path: String
    let isInMemory: Bool
    let isReadOnly: Bool
    let rowIDs: RowIDAllocator
    private let writer: SQLiteConnection
    private let writeLock = NSRecursiveLock()
    private let readCondition = NSCondition()
    private var idleReaders: [SQLiteConnection] = []
    private var openReaders = 0
    private let maxReaders = 4
    /// Short: a write that can't get the lock soon fails (retryable) rather
    /// than holding the process near suspension.
    private static let busyTimeoutMilliseconds = 2_000

    init(path: String, inMemory: Bool, readOnly: Bool, tables: [String]) throws {
        self.path = path
        self.isInMemory = inMemory
        self.isReadOnly = readOnly
        rowIDs = inMemory ? RowIDAllocator() : RowIDAllocator.forFile(path)
        if !inMemory && !readOnly {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        writer = try SQLiteConnection(path: inMemory ? ":memory:" : path, readOnly: readOnly)
        try writer.execute("PRAGMA busy_timeout = \(Self.busyTimeoutMilliseconds)")
        if readOnly {
            try writer.execute("PRAGMA query_only = 1")
            return
        }
        if !inMemory {
            try writer.execute("PRAGMA journal_mode = WAL")
            Self.protect(path)
        }
        // FULL: a commit is on disk before save returns, so progress
        // recorded elsewhere after a save never runs ahead of the data.
        try writer.execute("PRAGMA synchronous = FULL; PRAGMA temp_store = MEMORY")
        try migrate()
        try rowIDs.prime(tables: tables, from: writer)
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

    private func migrate() throws {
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
    func interruptWrites() { writer.interrupt() }

    /// Runs `body` on the writer connection, serialized with every other
    /// write, under a background-time assertion.
    func write<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        writeLock.lock(); defer { writeLock.unlock() }
        let writer = writer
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
            if let reader = idleReaders.popLast() { return reader }
            if openReaders < maxReaders {
                openReaders += 1
                do {
                    let reader = try SQLiteConnection(path: path, readOnly: false)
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
        readCondition.signal()
        readCondition.unlock()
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

    init(for schema: Schema, configurations: [ModelConfiguration]) throws {
        let configuration = configurations.first ?? ModelConfiguration()
        let tables = StoreModelTypes.all.map { $0.tableName }
        self.schema = schema
        self.configurations = [configuration]
        if configuration.isStoredInMemoryOnly {
            database = try StoreDatabase(path: ":memory:", inMemory: true, readOnly: false, tables: tables)
        } else {
            database = try StoreDatabase(
                path: configuration.url.path(percentEncoded: false),
                inMemory: false, readOnly: !configuration.allowsSave, tables: tables)
        }
    }

    convenience init(for schema: Schema, configurations: ModelConfiguration...) throws {
        try self.init(for: schema, configurations: configurations)
    }

    convenience init(for types: any PersistentModel.Type..., configurations: ModelConfiguration...) throws {
        try self.init(for: Schema(types), configurations: configurations)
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
