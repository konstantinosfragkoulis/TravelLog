import Foundation
import Testing
@testable import TravelLog

/// "Imported before" holds for one account's sync zone: another account, or
/// the old mirroring zone, starts as never imported, so the scan gate and
/// one-shot latches wait for the new zone's first fetch.
struct CloudImportStampsTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "CloudImportStampsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func scope(_ user: String) -> SyncScope {
        SyncScope(userRecordName: user, zoneName: SyncRecordNaming.zoneName)
    }

    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test("An import of the current scope reads back with its push")
    func currentScopeReadsBack() {
        let defaults = makeDefaults()
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        CloudImportStamps.recordImport(started: t0, ended: t0 + 60, scope: scope("alice"), defaults: defaults)
        CloudImportStamps.recordRemotePush(at: t0 + 120, defaults: defaults)
        #expect(CloudImportStamps.read(defaults) == .init(
            lastImportAt: t0 + 60, lastImportStartedAt: t0, lastRemotePushAt: t0 + 120))
    }

    @Test("Another account's scope never reads this one's stamps, and a push claims the stamps for it")
    func otherScopeReadsNothing() {
        let defaults = makeDefaults()
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        CloudImportStamps.recordImport(started: t0, ended: t0 + 60, scope: scope("alice"), defaults: defaults)

        defaults.set("bob", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(CloudImportStamps.read(defaults) == .init())

        CloudImportStamps.recordRemotePush(at: t0 + 120, defaults: defaults)
        #expect(CloudImportStamps.read(defaults) == .init(lastRemotePushAt: t0 + 120))

        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(CloudImportStamps.read(defaults) == .init())
    }

    @Test("An adoption (invalidate, then the new account) and a switch back before any write never revive the old import")
    func adoptionThenSwitchBack() {
        let defaults = makeDefaults()
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        CloudImportStamps.recordImport(started: t0, ended: t0 + 60, scope: scope("alice"), defaults: defaults)

        // `CloudSyncController.adoptCurrentAccount`, twice, with no fetch between.
        CloudImportStamps.invalidate(defaults)
        defaults.set("bob", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(CloudImportStamps.read(defaults) == .init())
        CloudImportStamps.invalidate(defaults)
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(CloudImportStamps.read(defaults) == .init())
    }

    @Test("A zone reset or purge in the same scope forgets the import until the next completed fetch")
    func invalidateInSameScope() {
        let defaults = makeDefaults()
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        CloudImportStamps.recordImport(started: t0, ended: t0 + 60, scope: scope("alice"), defaults: defaults)
        CloudImportStamps.recordRemotePush(at: t0 + 30, defaults: defaults)

        CloudImportStamps.invalidate(defaults)
        #expect(CloudImportStamps.read(defaults) == .init())

        CloudImportStamps.recordImport(started: t0 + 100, ended: t0 + 160, scope: scope("alice"), defaults: defaults)
        #expect(CloudImportStamps.read(defaults) == .init(lastImportAt: t0 + 160, lastImportStartedAt: t0 + 100))
    }

    @Test("A stopped engine's late report for another scope is not stamped")
    func lateReportOfOldScopeIgnored() {
        let defaults = makeDefaults()
        defaults.set("bob", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        CloudImportStamps.recordImport(started: t0, ended: t0 + 60, scope: scope("bob"), defaults: defaults)
        CloudImportStamps.recordImport(started: t0 + 100, ended: t0 + 160, scope: scope("alice"), defaults: defaults)
        #expect(CloudImportStamps.read(defaults).lastImportAt == t0 + 60)
        let otherZone = SyncScope(userRecordName: "bob", zoneName: "SomeOtherZone")
        CloudImportStamps.recordImport(started: t0 + 100, ended: t0 + 160, scope: otherZone, defaults: defaults)
        #expect(CloudImportStamps.read(defaults).lastImportAt == t0 + 60)
    }

    @Test("Before any engine start nothing is imported and a push is not stamped")
    func noScopeYet() {
        let defaults = makeDefaults()
        CloudImportStamps.recordRemotePush(at: t0, defaults: defaults)
        #expect(CloudImportStamps.read(defaults) == .init())
        #expect(defaults.object(forKey: CloudImportStamps.lastRemotePushAtKey) == nil)
    }

    @Test("The mirroring era's stamps never count and are removed")
    func legacyMirrorStampsIgnored() {
        let defaults = makeDefaults()
        for key in CloudImportStamps.legacyKeys { defaults.set(t0, forKey: key) }
        defaults.set("alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(CloudImportStamps.read(defaults) == .init())
        CloudImportStamps.removeLegacyStamps(defaults)
        for key in CloudImportStamps.legacyKeys { #expect(defaults.object(forKey: key) == nil) }
    }
}
