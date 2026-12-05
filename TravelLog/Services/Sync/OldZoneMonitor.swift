//
//  OldZoneMonitor.swift
//  TravelLog
//
//  Watches the old app's CloudKit zone after this device updated, so the
//  user learns when a device still on the old app keeps changing trips
//  (those changes no longer reach this device). A metadata-only change
//  token is taken once sync runs for an account; afterwards a check on
//  foreground (at most every 6 hours) and on the old subscription's pushes
//  fetches what changed since it. Any change raises the old-app banner.
//  Read only: the monitor never writes or deletes the zone or its
//  subscription.
//

import Foundation
import os

@MainActor
final class OldZoneMonitor {

    /// The token a check reads from, bound to the account it was taken in.
    struct Baseline: Codable, Sendable, Equatable {
        var accountRecordName: String
        var token: Data?
        var zoneExists: Bool
        var lastCheckAt: Date
        var lastChangeAt: Date?
    }

    enum Trigger: Sendable, Equatable {
        /// The app came to the foreground.
        case foreground
        /// A push from the old app's subscription.
        case oldSubscriptionPush
        /// Sync started (takes the baseline when there is none).
        case syncStarted
    }

    enum Outcome: Sendable, Equatable {
        case baselined
        case quiet
        /// Changes since the token; `occurrence` names them for the banner.
        case changed(occurrence: String)
        /// The token expired: a new baseline, no banner (nothing is known).
        case rebaselined
        case unavailable
        /// Not due, or another check is running.
        case skipped
    }

    nonisolated static let foregroundInterval: TimeInterval = 6 * 60 * 60
    nonisolated static let pushInterval: TimeInterval = 60
    nonisolated static let baselineKey = "oldZoneMonitor.baseline_v1"

    /// Whether a check of `trigger` is due after the last one.
    nonisolated static func isDue(_ trigger: Trigger, lastCheckAt: Date?, now: Date) -> Bool {
        guard let lastCheckAt, now >= lastCheckAt else { return true }
        switch trigger {
        case .syncStarted: return false
        case .foreground: return now.timeIntervalSince(lastCheckAt) >= foregroundInterval
        case .oldSubscriptionPush: return now.timeIntervalSince(lastCheckAt) >= pushInterval
        }
    }

    /// What a delta means for the banner: nil when nothing changed.
    nonisolated static func occurrence(of delta: OldZoneDelta, checkedAt now: Date) -> String? {
        guard !delta.isEmpty else { return nil }
        return (delta.newestModification ?? now).formatted(.iso8601)
    }

    private let defaults: UserDefaults
    private let source: any OldZoneChangeSource
    private let raise: @MainActor (String) -> Void
    private let withdraw: @MainActor () -> Void
    private let recordStatus: @MainActor (MigrationReceipt.SyncSummary.Monitor) -> Void
    private let now: @Sendable () -> Date
    private var checking = false
    /// Advanced by every account change: a check that awaited across one
    /// stores and reports nothing.
    private var generation = 0
    private let logger = Logger(subsystem: "com.travellog.app", category: "OldZoneMonitor")

    init(
        defaults: UserDefaults = .standard,
        source: any OldZoneChangeSource = CloudKitOldZoneSource(),
        raise: @escaping @MainActor (String) -> Void = { LegacyNoticeCenter.shared.raise(.oldAppActivity, occurrence: $0) },
        withdraw: @escaping @MainActor () -> Void = { LegacyNoticeCenter.shared.withdraw(.oldAppActivity) },
        recordStatus: @escaping @MainActor (MigrationReceipt.SyncSummary.Monitor) -> Void = OldZoneMonitor.recordInReceipt,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.defaults = defaults
        self.source = source
        self.raise = raise
        self.withdraw = withdraw
        self.recordStatus = recordStatus
        self.now = now
    }

    var baseline: Baseline? {
        defaults.data(forKey: Self.baselineKey).flatMap { try? JSONDecoder().decode(Baseline.self, from: $0) }
    }

    private func store(_ baseline: Baseline?) {
        if let baseline, let data = try? JSONEncoder().encode(baseline) {
            defaults.set(data, forKey: Self.baselineKey)
        } else {
            defaults.removeObject(forKey: Self.baselineKey)
        }
    }

    /// Checks the old zone of `account` (the account sync runs for) when due.
    /// A baseline of another account is dropped first.
    @discardableResult
    func check(account: String, trigger: Trigger) async -> Outcome {
        guard !checking else { return .skipped }
        if let stored = baseline, stored.accountRecordName != account { accountChanged() }
        let current = baseline
        guard current == nil || Self.isDue(trigger, lastCheckAt: current?.lastCheckAt, now: now()) else {
            return .skipped
        }
        checking = true
        defer { checking = false }
        let started = generation
        let outcome = await run(account: account, baseline: current, generation: started)
        guard generation == started else { return .skipped }
        switch outcome {
        case .baselined, .rebaselined: recordStatus(.baselined)
        case .quiet: recordStatus(.quiet)
        case .changed(let occurrence):
            recordStatus(.changesSeen)
            raise(occurrence)
        case .unavailable: recordStatus(.unavailable)
        case .skipped: break
        }
        return outcome
    }

    private func run(account: String, baseline current: Baseline?, generation started: Int) async -> Outcome {
        let checkedAt = now()
        guard let current else {
            do {
                let snapshot = try await OldZoneCapture.fullPass(account: account, source: source, now: now)
                guard generation == started else { return .skipped }
                store(Baseline(
                    accountRecordName: account, token: snapshot.token, zoneExists: snapshot.zoneExists,
                    lastCheckAt: checkedAt))
                return .baselined
            } catch {
                logger.info("Old-zone baseline unavailable: \(String(describing: error), privacy: .public)")
                return .unavailable
            }
        }
        var snapshot = OldZoneSnapshot(
            accountRecordName: account, zoneExists: current.zoneExists, records: [:], token: current.token,
            capturedAt: current.lastCheckAt)
        do {
            let delta = try await OldZoneCapture.fold(into: &snapshot, source: source)
            // A baseline the user switched away from meanwhile is not this one.
            guard generation == started, baseline?.accountRecordName == account else { return .skipped }
            var next = current
            next.token = snapshot.token
            next.zoneExists = snapshot.zoneExists
            next.lastCheckAt = checkedAt
            guard let occurrence = Self.occurrence(of: delta, checkedAt: checkedAt) else {
                store(next)
                return .quiet
            }
            next.lastChangeAt = checkedAt
            store(next)
            logger.info("Old zone changed: \(delta.modified, privacy: .public) modified, \(delta.deleted, privacy: .public) deleted.")
            return .changed(occurrence: occurrence)
        } catch .tokenExpired {
            guard generation == started else { return .skipped }
            store(nil)
            switch await run(account: account, baseline: nil, generation: started) {
            case .baselined: return .rebaselined
            case .skipped: return .skipped
            default: return .unavailable
            }
        } catch {
            logger.info("Old-zone check unavailable: \(String(describing: error), privacy: .public)")
            return .unavailable
        }
    }

    /// The account changed: the baseline (and the banner it raised) belong to
    /// the previous one.
    func accountChanged() {
        generation += 1
        guard baseline != nil else { return }
        store(nil)
        withdraw()
    }

    static func recordInReceipt(_ status: MigrationReceipt.SyncSummary.Monitor) {
        Task.detached(priority: .utility) {
            _ = try? MigrationReceiptStore.shared.update { $0.sync.monitor = status }
        }
    }
}
