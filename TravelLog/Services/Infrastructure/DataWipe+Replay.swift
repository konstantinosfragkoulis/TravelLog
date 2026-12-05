//
//  DataWipe+Replay.swift
//  TravelLog
//
//  What a launch finishes for a committed Delete All Data the app ended in
//  the middle of. The store's wipe receipt (`store_meta.wipe_receipt`) is
//  the authority: each part records the receipt id it finished for, so a
//  replay runs only for a committed wipe whose part never ran through, once
//  per receipt, and only at the first launch after the commit (a later one
//  could erase what the user built since).
//

import Foundation
import os.log

extension DataWipe {
    /// The receipt id whose post-commit cleanup (`finishCommittedWipe`) ran
    /// through: in `store_meta` (durable with the receipt) and, should that
    /// write fail, in the wipe's defaults.
    nonisolated static let cleanupFinishedKey = "wipeCleanupFinished_v1"
    nonisolated static let cleanupFinishedMetaKey = "wipe_cleanup_finished"
    /// How many launches activated without being able to read the receipt
    /// (never reset). A wipe records the count it committed under; one
    /// launched past it ran unchecked after the commit, so that wipe is not
    /// replayed. In the wipe's defaults and, when the store takes the write,
    /// in `store_meta`; the higher counts. A count, not a time, so a clock
    /// set back can't reorder it.
    nonisolated static let uncheckedLaunchesKey = "wipeCleanupUncheckedLaunches_v1"
    nonisolated static let uncheckedLaunchesMetaKey = "wipe_cleanup_unchecked_launches"
    /// The receipt id whose persistent cache clearing (`clearPersistentCaches`)
    /// finished, in the wipe's defaults.
    nonisolated static let cachesClearedKey = "wipeCachesCleared_v1"

    private static let replayLogger = Logger(subsystem: "com.travellog.app", category: "DataWipe")

    enum CleanupReplay: Equatable {
        /// No committed wipe, or its cleanup ran through.
        case notOwed
        /// The receipt could not be read; recorded, so a wipe committed
        /// before this launch is never replayed later.
        case unreadable
        /// Replayed for the receipt; `succeeded` as `execute` reports it.
        case replayed(UUID, succeeded: Bool)
        /// Owed, but a launch already ran after the commit without the
        /// check: replaying now could erase what the user built since.
        case abandoned(UUID)
    }

    /// Durable in `store_meta` (a FULL-synchronous commit of its own), so it
    /// holds with the receipt; the defaults copy covers a failed write, and
    /// the next launch writes the durable one it finds missing.
    @MainActor
    @discardableResult
    static func recordCleanupFinished(_ receipt: WipeReceipt, container: ModelContainer, defaults: UserDefaults) -> Bool {
        let id = receipt.id.uuidString
        defaults.set(id, forKey: cleanupFinishedKey)
        do {
            try writeMeta(cleanupFinishedMetaKey, .text(id), in: container)
            return true
        } catch {
            replayLogger.error("The wipe cleanup's record could not be written to the store: \((error as NSError).code, privacy: .public)")
            return false
        }
    }

    /// Writes (or, for nil, removes) each key in one transaction.
    private static func writeMeta(_ writes: [(String, SQLValue?)], in container: ModelContainer) throws {
        try container.database.write { db in
            try db.transaction {
                for (key, value) in writes {
                    if let value {
                        _ = try db.run(
                            """
                            INSERT INTO "store_meta" ("key", "value") VALUES (?, ?)
                            ON CONFLICT ("key") DO UPDATE SET "value" = excluded."value"
                            """, [.text(key), value])
                    } else {
                        _ = try db.run("DELETE FROM \"store_meta\" WHERE \"key\" = ?", [.text(key)])
                    }
                }
            }
        }
    }

    private static func writeMeta(_ key: String, _ value: SQLValue?, in container: ModelContainer) throws {
        try writeMeta([(key, value)], in: container)
    }

    /// The unchecked-launch count, the higher of both records. Throws when
    /// the store's copy can't be read: a lower count is never taken for the
    /// real one. The defaults copy is raised to it, so it stays at least the
    /// store's for a launch that can't read the store.
    static func uncheckedLaunches(container: ModelContainer, defaults: UserDefaults) throws -> Int {
        uncheckedLaunches(in: try container.database.read { try StoreMetaSnapshot(reading: $0) }, defaults: defaults)
    }

    static func uncheckedLaunches(in meta: StoreMetaSnapshot, defaults: UserDefaults) -> Int {
        var count = defaults.integer(forKey: uncheckedLaunchesKey)
        if case .integer(let stored) = meta.values[uncheckedLaunchesMetaKey] {
            count = max(count, Int(stored))
        }
        if count > defaults.integer(forKey: uncheckedLaunchesKey) {
            defaults.set(count, forKey: uncheckedLaunchesKey)
        }
        return count
    }

    #if DEBUG
    static func countUncheckedLaunchForTesting(container: ModelContainer, defaults: UserDefaults) {
        countUncheckedLaunch(container: container, defaults: defaults)
    }
    #endif

    /// One more unchecked launch: each copy advances from its own value (the
    /// store's in one statement), so neither can fall below what it held.
    private static func countUncheckedLaunch(container: ModelContainer, defaults: UserDefaults) {
        defaults.set(defaults.integer(forKey: uncheckedLaunchesKey) + 1, forKey: uncheckedLaunchesKey)
        // Best effort: the store may still take a write it can't be read for.
        try? container.database.write { db in
            _ = try db.run(
                """
                INSERT INTO "store_meta" ("key", "value") VALUES (?, 1)
                ON CONFLICT ("key") DO UPDATE SET "value" = "value" + 1
                """, [.text(uncheckedLaunchesMetaKey)])
        }
    }

    /// Launch, synchronously at activation, before any activation handler:
    /// the app ended after a wipe's commit and before its post-commit
    /// cleanup ran through, so it runs now (without the retirement, which the
    /// launch finishes on its own). Nothing can have used the app in between:
    /// the cleanup runs on the main actor right after the commit, and this
    /// runs before anything else touches the store.
    @MainActor
    @discardableResult
    static func finishInterruptedCleanup(
        container: ModelContainer,
        defaults: UserDefaults = .standard,
        sideEffects: SideEffects? = nil
    ) -> CleanupReplay {
        let receipt: WipeReceipt?
        let durablyFinished: Bool
        let unchecked: Int
        do {
            // One read of store_meta for all three, falling back to the one
            // taken at attach: after a successful attach this can't fail.
            // Activation only (it runs before anything writes the store).
            let meta = try container.activationStoreMeta()
            receipt = WipeReceipt.committed(in: meta)
            if case .text(let id) = meta.values[cleanupFinishedMetaKey] {
                durablyFinished = id == receipt?.id.uuidString
            } else {
                durablyFinished = false
            }
            unchecked = uncheckedLaunches(in: meta, defaults: defaults)
        } catch {
            replayLogger.error("The wipe receipt could not be read for the cleanup replay: \((error as NSError).code, privacy: .public)")
            // This launch activates unchecked: count it, so a wipe committed
            // before now is never replayed over what the user builds next.
            countUncheckedLaunch(container: container, defaults: defaults)
            return .unreadable
        }
        guard let receipt, !durablyFinished else { return .notOwed }
        if defaults.string(forKey: cleanupFinishedKey) == receipt.id.uuidString {
            // It ran through, but its durable record failed: write it now.
            recordCleanupFinished(receipt, container: container, defaults: defaults)
            return .notOwed
        }
        if unchecked > receipt.uncheckedLaunches ?? 0 {
            // Zero data loss first: what remains of the cleanup is logged.
            replayLogger.fault("A committed Delete All Data's cleanup was interrupted and a later launch could not check for it; it is not replayed.")
            recordCleanupFinished(receipt, container: container, defaults: defaults)
            return .abandoned(receipt.id)
        }
        let effects = sideEffects ?? .resolved(for: container)
        let succeeded = finishCommittedWipe(
            receipt, container: container, defaults: defaults, effects: effects, replaying: true)
        if succeeded {
            replayLogger.notice("Finished the cleanup of a committed Delete All Data the app ended in.")
        } else {
            replayLogger.error("Replayed the cleanup of a committed Delete All Data; some of it failed again.")
        }
        return .replayed(receipt.id, succeeded: succeeded)
    }

    /// The geocoder and Calendar judgment caches: derived from the erased
    /// history and kept on this device. Settings clears them after the
    /// wipe's gate unit; a launch clears them for a committed receipt whose
    /// clearing never finished. Clearing them again only costs lookups.
    @MainActor
    static func clearPersistentCaches(
        container: ModelContainer,
        defaults: UserDefaults = .standard,
        clear: @MainActor () async -> Void = clearApplicationCaches
    ) async {
        // Read first: the clearing covers the wipe committed by now.
        let receipt = try? WipeReceipt.committed(in: container)
        await clear()
        if let receipt {
            defaults.set(receipt.id.uuidString, forKey: cachesClearedKey)
        }
    }

    /// Launch: the clearing a committed wipe still owes, if any.
    @MainActor
    @discardableResult
    static func finishInterruptedCacheClearing(
        container: ModelContainer,
        defaults: UserDefaults = .standard,
        clear: @MainActor () async -> Void = clearApplicationCaches
    ) async -> Bool {
        guard let receipt = try? WipeReceipt.committed(in: container),
              defaults.string(forKey: cachesClearedKey) != receipt.id.uuidString else { return false }
        await clearPersistentCaches(container: container, defaults: defaults, clear: clear)
        replayLogger.notice("Cleared the caches a committed Delete All Data still owed.")
        return true
    }

    /// Through their actors, so an in-memory copy can't write them back.
    @MainActor
    static func clearApplicationCaches() async {
        await MapKitLocalityCache.shared.clearCache()
        await ForwardGeocoder.shared.clearCache()
        await AppDelegate.calendarEnricher.clearFMJudgmentCache()
    }
}

/// The coordinator's hook for `DataWipe`'s launch replays.
struct WipeReplay {
    /// Synchronous, before any activation handler.
    var finishCleanup: @MainActor (ModelContainer) -> Void
    /// After activation, off the launch path.
    var finishCacheClearing: @MainActor (ModelContainer) async -> Void

    /// This device's defaults, files and caches.
    static var application: WipeReplay {
        WipeReplay(
            finishCleanup: { DataWipe.finishInterruptedCleanup(container: $0) },
            finishCacheClearing: { await DataWipe.finishInterruptedCacheClearing(container: $0) })
    }

    static var none: WipeReplay {
        WipeReplay(finishCleanup: { _ in }, finishCacheClearing: { _ in })
    }
}
