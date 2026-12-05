//
//  HydrationProbe.swift
//  TravelLog
//
//  Whether a fresh install (no local legacy store) must fill itself from the
//  old app's CloudKit zone before it activates its store. It must when the
//  signed-in account's old zone holds records and no migrated device has
//  written a handoff yet (so the old zone may hold the only copy). Metadata
//  only; it outlives the legacy reader as the removal release's guard.
//

import CloudKit
import Foundation

nonisolated enum HydrationProbe {

    /// Best effort: a Delete All Data on another device of this account
    /// retired the old zone's contents.
    static let retiredKVSKey = "legacyMigration.oldZoneRetired_v1"

    enum OldZoneContents: Sendable, Equatable {
        /// No zone, or a zone without records.
        case empty
        /// At least one record (of any type: one this build cannot read
        /// fails the hydration closed rather than activating an empty store).
        case hasRecords
        case unknown(code: Int)
    }

    enum Ineligible: Sendable, Equatable {
        case noAccount
        case oldZoneEmpty
        case handoffExists
        case oldZoneRetired
    }

    enum Eligibility: Sendable, Equatable {
        case eligible(account: String)
        /// Activate an empty store.
        case ineligible(Ineligible)
        /// Could not tell (offline, iCloud busy): probe again with backoff.
        case undetermined(code: Int)
    }

    /// The rule. Absence of a handoff must be proven; an empty old zone
    /// needs no handoff check.
    static func eligibility(
        account: String?, retired: Bool, oldZone: OldZoneContents, handoff: MigrationHandoff.Presence
    ) -> Eligibility {
        guard let account else { return .ineligible(.noAccount) }
        if retired { return .ineligible(.oldZoneRetired) }
        if handoff == .present { return .ineligible(.handoffExists) }
        switch oldZone {
        case .empty: return .ineligible(.oldZoneEmpty)
        case .unknown(let code): return .undetermined(code: code)
        case .hasRecords: break
        }
        switch handoff {
        case .absent: return .eligible(account: account)
        case .unknown(let code): return .undetermined(code: code)
        case .present: return .ineligible(.handoffExists)
        }
    }

    static func probe(
        accounts: some CloudAccountReading, oldZone: some OldZoneChangeSource,
        handoffs: some MigrationHandoffStore, retired: @Sendable () -> Bool = HydrationProbe.retiredInKVS
    ) async -> Eligibility {
        let account: String?
        do {
            account = try await accounts.currentUserRecordName()
        } catch {
            return .undetermined(code: (error as? CKError)?.code.rawValue ?? -1)
        }
        guard account != nil, !retired() else {
            return eligibility(account: account, retired: retired(), oldZone: .empty, handoff: .absent)
        }
        let contents = await contents(of: oldZone)
        let presence: MigrationHandoff.Presence = contents == .empty ? .absent : await handoffs.markerPresence()
        return eligibility(account: account, retired: false, oldZone: contents, handoff: presence)
    }

    /// Pages from the start until a record shows up or the zone ends.
    static func contents(of source: some OldZoneChangeSource, maxPages: Int = 50) async -> OldZoneContents {
        var token: Data?
        for _ in 0..<maxPages {
            do {
                let page = try await source.changes(since: token)
                if !page.modifications.isEmpty { return .hasRecords }
                guard page.moreComing else { return .empty }
                token = page.token
            } catch .zoneMissing {
                return .empty
            } catch .transient(let code) {
                return .unknown(code: code)
            } catch {
                return .unknown(code: -1)
            }
        }
        return .unknown(code: -1)
    }

    static func retiredInKVS() -> Bool {
        NSUbiquitousKeyValueStore.default.bool(forKey: retiredKVSKey)
    }

    enum Recheck: Sendable, Equatable {
        /// Still the hydrated account and still no handoff: activate.
        case proceed
        /// Discard the hydration and probe again.
        case discard(DiscardReason)
        /// Could not tell: do not activate yet, try again.
        case retry(code: Int)
    }

    enum DiscardReason: Sendable, Equatable {
        case accountChanged
        case handoffAppeared
    }

    static func recheck(hydratedAccount: String, current: String?, handoff: MigrationHandoff.Presence) -> Recheck {
        guard current == hydratedAccount else { return .discard(.accountChanged) }
        switch handoff {
        case .absent: return .proceed
        case .present: return .discard(.handoffAppeared)
        case .unknown(let code): return .retry(code: code)
        }
    }

    /// Right before a hydrated store is activated (plan 1.10).
    static func recheckBeforeActivation(
        hydratedAccount: String, accounts: some CloudAccountReading, handoffs: some MigrationHandoffStore
    ) async -> Recheck {
        let current: String?
        do {
            current = try await accounts.currentUserRecordName()
        } catch {
            return .retry(code: (error as? CKError)?.code.rawValue ?? -1)
        }
        guard current == hydratedAccount else { return .discard(.accountChanged) }
        return recheck(hydratedAccount: hydratedAccount, current: current, handoff: await handoffs.markerPresence())
    }

    /// Wait before probe `attempt` (1-based) while undetermined: 5 s doubling
    /// to 5 minutes.
    static func backoff(attempt: Int) -> Duration {
        let seconds = 5 * (1 << min(max(attempt - 1, 0), 6))
        return .seconds(min(seconds, 300))
    }
}
