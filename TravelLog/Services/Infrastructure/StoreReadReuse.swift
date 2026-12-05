//
//  StoreReadReuse.swift
//  TravelLog
//
//  Background passes that read the same rows again and again answer some of
//  those reads from what they already hold, when the store's change log
//  shows that nothing they read has changed since (or which rows did). Each
//  reuse is one `Read`; the tests run each one the old way too and compare.
//

import Foundation

nonisolated enum StoreReadReuse {
    /// A store read answered from what a pass already holds.
    enum Read: Sendable, Hashable {
        /// `TripClassifier.primeHomeOrbits` skipping an unchanged evidence read.
        case orbitEvidence
        /// `TripClassifier.journeyWalk` taking its window rows as every copy of their stays.
        case journeyCopies
        /// `TripClassifier.healUserEditedOpenTripSummaries` finding its trips
        /// from the changed stays instead of every edited trip's members.
        case healScan
        /// `TripClassifier.settleStage2Batch` keeping the timeline across a pass's units.
        case timeline
        /// `PhotoImportPingDeduplicator`'s orphan sweep keeping every stay's
        /// member pings between sweeps.
        case pingMemberships
    }

    /// False when a test asked for `read` the old way; always true in Release.
    static func reuses(_ read: Read) -> Bool {
        #if DEBUG
        !TestHook.legacy.contains(read)
        #else
        true
        #endif
    }

    /// Counts a read answered from what a pass held (tests only).
    static func noteReused(_ read: Read) {
        #if DEBUG
        TestHook.counter?.add(read)
        #endif
    }

    /// True when a test asked every reuse to read the old way too and
    /// compare (`noteCrossCheck`); always false in Release.
    static var crossChecking: Bool {
        #if DEBUG
        TestHook.crossCheck != nil
        #else
        false
        #endif
    }

    /// Records whether a reused answer matched the old read at the same point (tests only).
    static func noteCrossCheck(_ read: Read, same: Bool) {
        #if DEBUG
        TestHook.crossCheck?.add(read)
        if !same { TestHook.crossCheck?.addMismatch(read) }
        #endif
    }

    /// Every change committed after `token`, or nil when the log cannot
    /// vouch for them all (a token of another store, one pruned past, a
    /// failed read). The log's floor is checked in another statement than
    /// the one that selects the records, so it is checked again after: a
    /// prune in between would otherwise drop records unnoticed.
    static func completeChanges(after token: StoreChangeToken, in context: ModelContext) -> [StoreChangeRecord]? {
        do {
            let records = try context.changes(after: token)
            _ = try context.changes(after: token, limit: 0)
            return records
        } catch {
            return nil
        }
    }

    /// Applies the other contexts' saves `context` has been told of, as a
    /// fetch does first. True when none is left and no object with unsaved
    /// changes owes a refresh: every registered object then shows its row,
    /// apart from its own unsaved changes. False is "unknown": the caller
    /// reads the store.
    static func settled(_ context: ModelContext) -> Bool {
        context.processPendingRemoteChanges()
        return context.inbox.isEmpty && !context.owesRefreshes
    }

    #if DEBUG
    enum TestHook {
        @TaskLocal static var legacy: Set<Read> = []
        @TaskLocal static var counter: Counter?
        /// Set, every reuse also reads the old way and counts here
        /// (`Counter.mismatches` for the answers that differed).
        @TaskLocal static var crossCheck: Counter?
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Read: Int] = [:]
        private var mismatched: [Read: Int] = [:]
        func add(_ read: Read) { lock.lock(); storage[read, default: 0] += 1; lock.unlock() }
        func addMismatch(_ read: Read) { lock.lock(); mismatched[read, default: 0] += 1; lock.unlock() }
        subscript(read: Read) -> Int { lock.lock(); defer { lock.unlock() }; return storage[read] ?? 0 }
        func mismatches(_ read: Read) -> Int { lock.lock(); defer { lock.unlock() }; return mismatched[read] ?? 0 }
    }
    #endif
}
