//
//  CloudImportStamps.swift
//  TravelLog
//
//  The device-local "imported before" stamps: the last completed sync fetch
//  and the last silent push. CloudScanGate, BackfillLatchPolicy and the
//  orphan and ghost sweeps read them to tell a caught-up store from one
//  still filling from iCloud.
//

import Foundation

/// Stamps that hold for one sync scope (account + zone), like the engine's
/// own metadata. They are tagged with the scope they were written under and
/// read only while that scope is this store's current one, so another
/// account (adopted in Settings) starts as never imported. They are also
/// dropped (`invalidate`) whenever the scope's zone or account stops being
/// the one they describe: another account signed in, an adoption, a zone
/// reset or purge. The mirroring era's stamps (the `_v1` keys) described
/// another zone and are dropped too.
nonisolated enum CloudImportStamps {

    struct Snapshot: Equatable, Sendable {
        /// End of the last completed fetch (nil = never, in this scope).
        var lastImportAt: Date?
        /// Start of that same fetch.
        var lastImportStartedAt: Date?
        /// Last silent push. One newer than the last import's start marks
        /// another import as pending.
        var lastRemotePushAt: Date?
    }

    static let scopeKey = "cloudSyncImportStampScope_v2"
    static let lastImportAtKey = "cloudSyncLastImportAt_v2"
    static let lastImportStartedAtKey = "cloudSyncLastImportStartedAt_v2"
    static let lastRemotePushAtKey = "cloudSyncLastRemotePushAt_v2"

    /// The mirroring era's unscoped stamps.
    static let legacyKeys = [
        "lastSuccessfulCloudImportAt_v1", "lastSuccessfulCloudImportStartedAt_v1", "lastRemoteImportAt_v1",
    ]

    /// The scope this store syncs in: the account it last synced with, in
    /// the engine's zone. Nil before any engine start.
    static func currentScope(_ defaults: UserDefaults = .standard) -> SyncScope? {
        defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
            .map { SyncScope(userRecordName: $0, zoneName: SyncRecordNaming.zoneName) }
    }

    /// The stamps, empty unless they were written under the current scope.
    static func read(_ defaults: UserDefaults = .standard) -> Snapshot {
        guard let scope = currentScope(defaults),
              defaults.string(forKey: scopeKey) == scope.key else { return Snapshot() }
        return Snapshot(
            lastImportAt: defaults.object(forKey: lastImportAtKey) as? Date,
            lastImportStartedAt: defaults.object(forKey: lastImportStartedAtKey) as? Date,
            lastRemotePushAt: defaults.object(forKey: lastRemotePushAtKey) as? Date)
    }

    /// A completed fetch of `scope`. Ignored when `scope` is no longer the
    /// current one (a stopped engine's late report).
    static func recordImport(
        started: Date, ended: Date, scope: SyncScope, defaults: UserDefaults = .standard
    ) {
        guard claim(scope, defaults) else { return }
        defaults.set(ended, forKey: lastImportAtKey)
        defaults.set(started, forKey: lastImportStartedAtKey)
    }

    /// A silent push for the current scope. Without one (no engine start
    /// yet) there is no import it could defer.
    static func recordRemotePush(at date: Date, defaults: UserDefaults = .standard) {
        guard let scope = currentScope(defaults), claim(scope, defaults) else { return }
        defaults.set(date, forKey: lastRemotePushAtKey)
    }

    /// Forgets every stamp: the next completed fetch is the first again.
    static func invalidate(_ defaults: UserDefaults = .standard) {
        for key in [scopeKey, lastImportAtKey, lastImportStartedAtKey, lastRemotePushAtKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Removes the mirroring era's stamps. Idempotent.
    static func removeLegacyStamps(_ defaults: UserDefaults = .standard) {
        for key in legacyKeys { defaults.removeObject(forKey: key) }
    }

    /// Makes `scope` the stamps' scope, dropping another scope's stamps.
    /// False when `scope` is not the current one.
    private static func claim(_ scope: SyncScope, _ defaults: UserDefaults) -> Bool {
        guard currentScope(defaults) == scope else { return false }
        guard defaults.string(forKey: scopeKey) != scope.key else { return true }
        for key in [lastImportAtKey, lastImportStartedAtKey, lastRemotePushAtKey] {
            defaults.removeObject(forKey: key)
        }
        defaults.set(scope.key, forKey: scopeKey)
        return true
    }
}
