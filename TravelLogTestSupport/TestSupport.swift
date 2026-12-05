//
//  TestSupport.swift
//  TravelLogTests
//
//  Shared helpers for tests that need store model objects. The store's
//  actors (TripClassifier, YearWrappedGenerator) take a `ModelContainer`; a
//  throwaway in-memory database lets us instantiate them without iCloud. The
//  pure `nonisolated` methods under test don't use the actor's context, but
//  the actor still needs a container to exist.
//

import Foundation
@testable import TravelLog

enum TestSupport {
    /// A fresh, isolated container: its own `:memory:` SQLite database with
    /// every table at the current schema. Nothing touches the disk and
    /// nothing outlives the container. A second container never sees this
    /// one's rows; to reopen the same data, a test needs an on-disk store
    /// (`temporaryStoreURL`).
    static func makeInMemoryContainer() throws -> ModelContainer {
        TripTitleStore.invalidateHomePlaceIndex()
        return try ModelContainer(
            for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    /// Seeded property and fuzz tests run their full counts only with
    /// `TEST_RUNNER_TRAVELLOG_SOAK=1`; the default run keeps every case kind
    /// at a smaller count, a prefix of the soak run where the seed allows.
    static let soak = ProcessInfo.processInfo.environment["TRAVELLOG_SOAK"] == "1"

    /// Every model type. The store always creates every table; the list is
    /// kept for call sites that pass a schema.
    static let schema = Schema(StoreModelTypes.all)

    /// A unique on-disk database URL, for tests that close and reopen a store
    /// (`ModelConfiguration(url:)`). The directory is recreated when the test
    /// host starts, so stores never accumulate across runs.
    static func temporaryStoreURL() -> URL {
        storeDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
    }

    /// Copies the main store and existing WAL/SHM sidecars, restoring write
    /// permission only on the destination; the source fixture stays untouched.
    static func copyStoreFamily(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try? fm.createDirectory(at: destination.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        removeStoreFamily(at: destination)
        try fm.copyItem(at: source, to: destination)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: source.path + suffix)
            guard fm.fileExists(atPath: sidecar.path) else { continue }
            try fm.copyItem(at: sidecar,
                            to: URL(fileURLWithPath: destination.path + suffix))
        }
        // The pristine fixture is stored read-only so it cannot be mutated by
        // accident, and `copyItem` preserves that. The store must be able to
        // write; restore permission on the COPY only.
        for suffix in ["", "-wal", "-shm"] {
            let path = destination.path + suffix
            guard fm.fileExists(atPath: path) else { continue }
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        }
    }

    static func removeStoreFamily(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// One directory per test bundle (this file compiles into each), so one
    /// bundle's host start never deletes another's stores.
    private static let storeDirectory: URL = {
        let bundle = String(reflecting: TestSupport.self).prefix { $0 != "." }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(bundle)-stores", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()
}

extension TripClassifier {
    /// Runs `body` on this actor. A test that builds models, hands them to
    /// the classifier and reads them back does all of it inside `body`, so
    /// no model or context crosses an actor boundary.
    func runIsolated<T: Sendable>(
        _ body: @Sendable (isolated TripClassifier) throws -> T
    ) rethrows -> T {
        try body(self)
    }
}

/// One-shot, multi-waiter latch: release resumes current and future waiters.
actor TestLatch {
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() {
        released = true
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }
}
