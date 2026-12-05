import CloudKit
import Foundation
import Testing
@testable import TravelLog

// Pure tests of the update's sync work (WP6): zone scope, old-zone capture,
// coverage and handoff, account ownership, the old-zone monitor and the
// hydration probe and driver. CloudKit is faked; nothing here talks to it.

// MARK: - Fakes

/// An old zone with versioned changes, paged like CloudKit's zone changes.
private final class FakeOldZone: OldZoneChangeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var version = 0
    private var live: [String: (type: String, tag: String?, version: Int, date: Date)] = [:]
    private var deleted: [(name: String, type: String, version: Int)] = []
    private var _exists = true
    private var _failures: [OldZoneFetchError] = []
    private var _expiredBelow = 0
    private var _fetches = 0
    var pageSize = 1000
    /// Runs before each fetch (outside the lock): another device writing.
    var beforeFetch: (@Sendable (FakeOldZone, Int) -> Void)?

    init(records: [String: String] = [:], type: String = "CD_Trip") {
        for (name, tag) in records.sorted(by: { $0.key < $1.key }) { put(name, tag: tag, type: type) }
    }

    func put(_ name: String, tag: String?, type: String = "CD_Trip", date: Date = Date(timeIntervalSinceReferenceDate: 1000)) {
        lock.withLock {
            version += 1
            live[name] = (type, tag, version, date)
        }
    }

    func delete(_ name: String) {
        lock.withLock {
            guard let record = live.removeValue(forKey: name) else { return }
            version += 1
            deleted.append((name, record.type, version))
        }
    }

    var exists: Bool {
        get { lock.withLock { _exists } }
        set { lock.withLock { _exists = newValue } }
    }

    var fetches: Int { lock.withLock { _fetches } }

    func failNext(_ errors: OldZoneFetchError...) { lock.withLock { _failures += errors } }

    /// Tokens older than the current version no longer work.
    func expireTokens() { lock.withLock { _expiredBelow = version } }

    var stamps: [String: OldZoneRecordStamp] {
        lock.withLock { live.mapValues { OldZoneRecordStamp(recordType: $0.type, changeTag: $0.tag) } }
    }

    func changes(since token: Data?) async throws(OldZoneFetchError) -> OldZoneChangePage {
        let count = lock.withLock { _fetches += 1; return _fetches }
        beforeFetch?(self, count)
        let result: Result<OldZoneChangePage, OldZoneFetchError> = lock.withLock {
            if !_failures.isEmpty { return .failure(_failures.removeFirst()) }
            guard _exists else { return .failure(.zoneMissing) }
            let from = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
            if token != nil, from < _expiredBelow { return .failure(.tokenExpired) }
            enum Event { case put(String, String, String?, Date), delete(String, String) }
            var events: [(Int, Event)] = live.filter { $0.value.version > from }
                .map { ($0.value.version, .put($0.key, $0.value.type, $0.value.tag, $0.value.date)) }
            if token != nil {
                events += deleted.filter { $0.version > from }.map { ($0.version, .delete($0.name, $0.type)) }
            }
            events.sort { $0.0 < $1.0 }
            let taken = events.prefix(pageSize)
            var page = OldZoneChangePage()
            for (_, event) in taken {
                switch event {
                case .put(let name, let type, let tag, let date):
                    page.modifications.append(.init(recordName: name, recordType: type, changeTag: tag, modifiedAt: date))
                case .delete(let name, let type):
                    page.deletions.append(.init(recordName: name, recordType: type))
                }
            }
            let through = taken.count < events.count ? taken.last!.0 : version
            page.token = Data(String(through).utf8)
            page.moreComing = taken.count < events.count
            return .success(page)
        }
        return try result.get()
    }
}

extension MigrationHandoffEvaluator {
    /// Readiness that does not change while the evaluation runs.
    fileprivate func evaluate(
        facts: MigrationCloudFacts, ownership: AccountOwnership.Record?, account: String,
        fixed readiness: MigrationHandoff.Readiness
    ) async -> Outcome {
        await evaluate(
            facts: facts, ownership: ownership, account: account, readiness: { readiness },
            tombstones: { _ in LegacyDeleteTombstones() })
    }
}

/// Runs `hook` before each fetch of the wrapped zone.
private struct HookedZone: OldZoneChangeSource {
    let zone: FakeOldZone
    let hook: @Sendable () async -> Void
    init(_ zone: FakeOldZone, hook: @escaping @Sendable () async -> Void) { self.zone = zone; self.hook = hook }
    func changes(since token: Data?) async throws(OldZoneFetchError) -> OldZoneChangePage {
        await hook()
        return try await zone.changes(since: token)
    }
}

private final class FakeAccounts: CloudAccountReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _name: String?
    private var _fails = false
    init(_ name: String?) { _name = name }
    var name: String? {
        get { lock.withLock { _name } }
        set { lock.withLock { _name = newValue } }
    }
    var fails: Bool {
        get { lock.withLock { _fails } }
        set { lock.withLock { _fails = newValue } }
    }
    func currentUserRecordName() async throws -> String? {
        if fails { throw CKError(.networkUnavailable) }
        return name
    }
}

private struct FakeLookup: OldZoneRecordLookup {
    var existing: Set<String> = []
    var failing: Set<String> = []
    func lookup(recordNames: [String]) async -> AccountOwnership.LookupResult {
        var result = AccountOwnership.LookupResult()
        for name in recordNames {
            if failing.contains(name) { result.failed += 1 }
            else if existing.contains(name) { result.found.insert(name) }
            else { result.missing.insert(name) }
        }
        return result
    }
}

private final class FakeHandoffStore: MigrationHandoffStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _presence: MigrationHandoff.Presence
    private var _saved: [[CKRecord]] = []
    var failSave = false
    init(_ presence: MigrationHandoff.Presence = .absent) { _presence = presence }
    var presence: MigrationHandoff.Presence {
        get { lock.withLock { _presence } }
        set { lock.withLock { _presence = newValue } }
    }
    var saved: [[CKRecord]] { lock.withLock { _saved } }
    func markerPresence() async -> MigrationHandoff.Presence { presence }
    func save(_ records: [CKRecord]) async throws {
        if failSave { throw CKError(.networkFailure) }
        lock.withLock { _saved.append(records); _presence = .present }
    }
}

/// A mirror that imports the fake zone's live records, `lag` rounds late.
private final class FakeMirror: HydrationMirror, @unchecked Sendable {
    let zone: FakeOldZone
    private let lock = NSLock()
    private var _rounds = 0
    private var imported: [String: OldZoneRecordStamp] = [:]
    let lag: Int
    var failImport = false
    init(zone: FakeOldZone, lag: Int = 0) { self.zone = zone; self.lag = lag }
    var rounds: Int { lock.withLock { _rounds } }
    func importRound(storeAt url: URL, timeout: Duration) async throws(HydrationDriver.Failure) {
        if failImport { throw .retryable(reason: "mirror") }
        let current = zone.stamps
        lock.withLock {
            _rounds += 1
            if _rounds > lag { imported = current }
        }
    }
    func evidence(ofStoreAt url: URL, scratch directory: URL) throws(HydrationDriver.Failure) -> [OldZoneEvidenceRecord] {
        lock.withLock {
            imported.enumerated().map { index, entry in
                TravelLogDataTests.evidence(entry.key, tag: entry.value.changeTag, type: entry.value.recordType, pk: Int64(index))
            }
        }
    }
}

@MainActor
private final class FakeGate: MigrationSyncGate {
    var cloudFacts: MigrationCloudFacts?
    var state = MigrationCloudState()
    var failSave = false
    var rehydration = EmptyStoreRehydration.retryLater
    var rehydrated: [String] = []
    init(_ facts: MigrationCloudFacts?) { cloudFacts = facts }
    func loadCloudState() -> MigrationCloudState { state }
    func saveCloudState(_ state: MigrationCloudState) throws {
        if failSave { throw CocoaError(.fileWriteUnknown) }
        self.state = state
    }
    func rehydrateEmptyStore(account: String) async -> EmptyStoreRehydration {
        rehydrated.append(account)
        return rehydration
    }
}

/// An evidence file that is there and can't be read (EACCES, as data
/// protection before the first unlock).
private func makeUnreadableEvidence(in directory: URL) throws {
    let file = directory.appending(path: OldZoneEvidenceRecord.fileName)
    try Data("{}".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path(percentEncoded: false))
}

/// `StoreSyncAdapter` whose writes fail while `isFull` (SQLITE_FULL).
private final class FullDiskStore: SyncStore, @unchecked Sendable {
    let base: StoreSyncAdapter
    var isFull = true
    init(_ base: StoreSyncAdapter) { self.base = base }
    struct DiskFull: Error {}
    func syncSchema() -> [String: SyncTableSchema] { base.syncSchema() }
    func localChanges(after seq: Int64, limit: Int) throws -> SyncLocalChangePage { try base.localChanges(after: seq, limit: limit) }
    func latestChangeSeq() throws -> Int64 { try base.latestChangeSeq() }
    func rows(_ keys: [SyncRowKey]) throws -> [SyncRowKey: SyncRow] { try base.rows(keys) }
    func rows(of entity: String, after id: UUID?, limit: Int) throws -> [SyncRow] { try base.rows(of: entity, after: id, limit: limit) }
    func rows(of entity: String, naturalKeys: [SyncValue]) throws -> [SyncRow] { try base.rows(of: entity, naturalKeys: naturalKeys) }
    func tombstones(_ keys: [SyncRowKey]) throws -> [SyncRowKey: Int64] { try base.tombstones(keys) }
    func tombstones(of entity: String, after id: UUID?, limit: Int) throws -> [SyncTombstone] {
        try base.tombstones(of: entity, after: id, limit: limit)
    }
    func applyRemote(_ batch: SyncRemoteBatch, scope: SyncScope) async throws {
        if isFull { throw DiskFull() }
        try await base.applyRemote(batch, scope: scope)
    }
    func recordMetadata(_ scope: SyncScope, recordNames: [String]) throws -> [String: SyncRecordMetadata] {
        try base.recordMetadata(scope, recordNames: recordNames)
    }
    func blockedRecordMetadata(_ scope: SyncScope) throws -> [SyncRecordMetadata] { try base.blockedRecordMetadata(scope) }
    func saveRecordMetadata(_ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String]) throws {
        try base.saveRecordMetadata(scope, upserting: upserting, deleting: recordNames)
    }
    func saveRecordMetadata(
        _ scope: SyncScope, upserting: [SyncRecordMetadata], deleting recordNames: [String], basedOnWipeID: UUID?
    ) throws {
        try base.saveRecordMetadata(scope, upserting: upserting, deleting: recordNames, basedOnWipeID: basedOnWipeID)
    }
    func loadSyncState(_ scope: SyncScope) throws -> SyncPersistedState? { try base.loadSyncState(scope) }
    func saveSyncState(_ scope: SyncScope, _ state: SyncPersistedState) throws { try base.saveSyncState(scope, state) }
    func resetSyncBookkeeping(_ scope: SyncScope, keeping state: SyncPersistedState) throws {
        try base.resetSyncBookkeeping(scope, keeping: state)
    }
    func committedWipeID() throws -> UUID? { try base.committedWipeID() }
    func forgetWipedData(
        entities: Set<String>, rewritingBookkeeping transform: (_ wipeID: UUID, _ bookkeeping: Data?) throws -> Data?
    ) throws -> Int {
        try base.forgetWipedData(entities: entities, rewritingBookkeeping: transform)
    }
    func setLocalChangeHandler(_ handler: (@Sendable (Int64) -> Void)?) { base.setLocalChangeHandler(handler) }
}

/// Row ids of old-zone records, by record name; unlisted names fail.
private struct FakeDeleteIDs: LegacyRecordIDResolving {
    var ids: [String: LegacyRecordID] = [:]
    func rowIDs(of recordNames: [String]) async -> [String: LegacyRecordID] {
        Dictionary(uniqueKeysWithValues: recordNames.map { ($0, ids[$0] ?? .failed(code: 4)) })
    }
}

/// `FakeDeleteIDs` that runs `during` while the ids are read.
private struct InterleavedDeleteIDs: LegacyRecordIDResolving {
    var ids: [String: LegacyRecordID]
    let during: @Sendable () async -> Void
    func rowIDs(of recordNames: [String]) async -> [String: LegacyRecordID] {
        await during()
        return await FakeDeleteIDs(ids: ids).rowIDs(of: recordNames)
    }
}

private func evidence(
    _ name: String, tag: String?, type: String = "CD_Trip", pk: Int64 = 1, rowExists: Bool = true,
    needsUpload: Bool = false, needsCloudDelete: Bool = false, zone: String? = LegacyCloudZone.zoneName
) -> OldZoneEvidenceRecord {
    OldZoneEvidenceRecord(
        recordName: name, recordType: type, entity: String(type.dropFirst(3)), pk: pk, changeTag: tag,
        zoneName: zone, rowExists: rowExists, needsUpload: needsUpload, needsCloudDelete: needsCloudDelete)
}

private func snapshot(_ records: [String: String?], account: String = "_alice", type: String = "CD_Trip") -> OldZoneSnapshot {
    OldZoneSnapshot(
        accountRecordName: account, zoneExists: true,
        records: records.mapValues { OldZoneRecordStamp(recordType: type, changeTag: $0) }, token: nil,
        capturedAt: Date(timeIntervalSinceReferenceDate: 0))
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("wp6-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeEvidence(_ records: [OldZoneEvidenceRecord], in directory: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var data = Data()
    for record in records { data.append(try encoder.encode(record)); data.append(0x0A) }
    try data.write(to: directory.appendingPathComponent(OldZoneEvidenceRecord.fileName))
}

private let ready = MigrationHandoff.Readiness(
    running: true, uploadSweepDone: true, pendingChanges: 0, heldFetched: 0, oversized: 0,
    rowsChecked: true, rowCount: 12)

// MARK: - Zone scope

struct SyncZoneScopeTests {
    private func record(_ name: String, type: String = "trip", zone: CKRecordZone.ID = CloudSyncEngine.zoneID) -> CKRecord {
        CKRecord(recordType: type, recordID: CKRecord.ID(recordName: name, zoneID: zone))
    }

    @Test("Every fetch is scoped to the engine's own zone")
    func scopedFetch() {
        let options = CloudSyncEngine.fetchOptions(from: CKSyncEngine.FetchChangesOptions())
        #expect(options.scope.contains(CloudSyncEngine.zoneID))
        #expect(!options.scope.contains(LegacyCloudZone.zoneID))
        let widened = CloudSyncEngine.fetchOptions(from: CKSyncEngine.FetchChangesOptions(scope: .all))
        #expect(!widened.scope.contains(LegacyCloudZone.zoneID))
    }

    @Test("Fetched changes from another zone never reach the store")
    func zoneFilter() {
        let trip = "trip.\(UUID().uuidString)"
        let own = record(trip)
        let old = record("A1B2", type: "CD_Trip", zone: LegacyCloudZone.zoneID)
        let filtered = CloudSyncEngine.ownZoneChanges(
            modifications: [own, old],
            deletions: [
                (CKRecord.ID(recordName: "stay.\(UUID().uuidString)", zoneID: LegacyCloudZone.zoneID), "stay"),
                (CKRecord.ID(recordName: trip, zoneID: CloudSyncEngine.zoneID), "trip"),
            ])
        #expect(filtered.records.map(\.recordID.recordName) == [trip])
        #expect(filtered.deletions == [trip])
    }

    @Test("Handoff records are ignored on fetch, and record naming rejects their names")
    func handoffIgnored() {
        let handoffs = MigrationHandoff.records(
            runID: "RUN1", rowCount: 3, coveredOldZoneRecords: 2, completedAt: .now)
        #expect(handoffs.map(\.recordID.recordName) == ["handoff-RUN1", "handoff"])
        #expect(handoffs.allSatisfy { $0.recordID.zoneID == CloudSyncEngine.zoneID })
        let filtered = CloudSyncEngine.ownZoneChanges(
            modifications: handoffs,
            deletions: handoffs.map { ($0.recordID, MigrationHandoff.recordType) })
        #expect(filtered.records.isEmpty)
        #expect(filtered.deletions.isEmpty)
        for record in handoffs {
            #expect(SyncRecordNaming.parse(recordName: record.recordID.recordName) == nil)
        }
    }

    @Test("A migrated row a server version replaces with other values diverges; merges by key and singletons do not")
    func firstContactDivergence() {
        let local: SyncColumns = ["id": .blob(Data([1])), "custom_name": .text("Alps"), "start_time": .real(10)]
        var server = local
        #expect(!CloudSyncEngine.firstContactDiverges(entity: "trip", local: local, final: server, localDirty: []))
        server["custom_name"] = .text("Alps v1")
        #expect(CloudSyncEngine.firstContactDiverges(entity: "trip", local: local, final: server, localDirty: []))
        // A column this device changed since keeps its own value in the merge.
        #expect(!CloudSyncEngine.firstContactDiverges(
            entity: "trip", local: local, final: server, localDirty: ["custom_name"]))
        // A natural-key version without local edits replaces the row unmerged.
        #expect(CloudSyncEngine.firstContactDiverges(entity: "hex_visit", local: local, final: server, localDirty: []))
        #expect(CloudSyncEngine.firstContactDiverges(entity: "year_wrapped", local: local, final: server, localDirty: []))
        #expect(!CloudSyncEngine.firstContactDiverges(
            entity: "photo_import_state", local: local, final: server, localDirty: []))
        // The id column's encoding is not a value.
        var reencoded = local
        reencoded["id"] = .blob(Data([2]))
        #expect(!CloudSyncEngine.firstContactDiverges(entity: "stay", local: local, final: reencoded, localDirty: []))
    }

    @Test("The old zone's identity and the released record types")
    func legacyZone() {
        #expect(LegacyCloudZone.zoneID.zoneName == "com.apple.coredata.cloudkit.zone")
        #expect(LegacyCloudZone.zoneID.ownerName == CKCurrentUserDefaultName)
        #expect(LegacyCloudZone.knownRecordTypes.count == 15)
        #expect(LegacyCloudZone.isKnownRecordType("CD_TripTitleVariant"))
        #expect(!LegacyCloudZone.isKnownRecordType("CDMR"))
        #expect(!LegacyCloudZone.isKnownRecordType("trip"))
    }
}

// MARK: - Capture

struct OldZoneCaptureTests {
    @Test("A capture pages through the zone and is stable once a fetch since its token is quiet")
    func stableCapture() async throws {
        let zone = FakeOldZone(records: ["r1": "t1", "r2": "t2", "r3": "t3"])
        zone.pageSize = 2
        let capture = try await OldZoneCapture.capture(account: "_alice", source: zone)
        #expect(capture.records == ["r1": .init(recordType: "CD_Trip", changeTag: "t1"),
                                    "r2": .init(recordType: "CD_Trip", changeTag: "t2"),
                                    "r3": .init(recordType: "CD_Trip", changeTag: "t3")])
        #expect(capture.zoneExists)
        #expect(capture.accountRecordName == "_alice")
    }

    @Test("Changes while capturing are folded in before the capture counts")
    func changesDuringCapture() async throws {
        let zone = FakeOldZone(records: ["r1": "t1", "r2": "t2"])
        zone.beforeFetch = { zone, fetch in
            if fetch == 2 { zone.put("r1", tag: "t1b"); zone.delete("r2"); zone.put("r3", tag: "t3") }
        }
        let capture = try await OldZoneCapture.capture(account: "_alice", source: zone)
        #expect(capture.records.mapValues(\.changeTag) == ["r1": "t1b", "r3": "t3"])
        #expect(zone.fetches >= 3)
    }

    @Test("A zone that never settles is unstable; one that expires the token restarts")
    func unstableAndExpired() async throws {
        let busy = FakeOldZone(records: ["r1": "t1"])
        busy.beforeFetch = { zone, fetch in zone.put("r\(fetch)", tag: "t\(fetch)") }
        await #expect(throws: OldZoneCapture.Failure.unstable) {
            _ = try await OldZoneCapture.capture(account: "_alice", source: busy)
        }
        let expiring = FakeOldZone(records: ["r1": "t1"])
        expiring.beforeFetch = { zone, fetch in if fetch == 2 { zone.put("r2", tag: "t2"); zone.expireTokens() } }
        let capture = try await OldZoneCapture.capture(account: "_alice", source: expiring)
        #expect(capture.records.mapValues(\.changeTag) == ["r1": "t1", "r2": "t2"])
    }

    @Test("A missing zone captures empty; an unreadable record or a network error fails")
    func missingAndFailures() async throws {
        let missing = FakeOldZone()
        missing.exists = false
        let capture = try await OldZoneCapture.capture(account: "_alice", source: missing)
        #expect(capture.isEmpty && !capture.zoneExists)

        let unreadable = FakeOldZone(records: ["r1": "t1"])
        unreadable.failNext(.recordUnreadable)
        await #expect(throws: OldZoneCapture.Failure.unreadable) {
            _ = try await OldZoneCapture.capture(account: "_alice", source: unreadable)
        }
        let offline = FakeOldZone(records: ["r1": "t1"])
        offline.failNext(.transient(code: 4))
        await #expect(throws: OldZoneCapture.Failure.transient(code: 4)) {
            _ = try await OldZoneCapture.capture(account: "_alice", source: offline)
        }
    }
}

// MARK: - Coverage

struct OldZoneCoverageTests {
    @Test("Every captured record at the same change tag is covered")
    func covered() {
        let capture = snapshot(["r1": "t1", "r2": "t2"])
        let proof = OldZoneCoverage.Proof.evidence([
            evidence("r1", tag: "t1"), evidence("r2", tag: "t2", needsUpload: true), evidence("r9", tag: "t9"),
        ])
        #expect(OldZoneCoverage.evaluate(capture, against: proof) == .covered(records: 2))
    }

    @Test("A record the source lacks is a gap (the device never downloaded it)")
    func missingRecord() {
        let capture = snapshot(["r1": "t1", "Q": "tq"])
        let result = OldZoneCoverage.evaluate(capture, against: .evidence([evidence("r1", tag: "t1")]))
        #expect(result == .gap(.init(missing: 1)))
    }

    @Test("Another version, or a tag that cannot be read on either side, is a gap")
    func tags() {
        let capture = snapshot(["r1": "t1-new", "r2": "t2", "r3": nil])
        let result = OldZoneCoverage.evaluate(capture, against: .evidence([
            evidence("r1", tag: "t1"), evidence("r2", tag: nil), evidence("r3", tag: "t3"),
        ]))
        #expect(result == .gap(.init(tagDiffers: 1, tagUnknown: 2)))
    }

    @Test("Wrong type, other zone, unknown record type and unexplained missing rows are gaps")
    func otherGaps() {
        var capture = snapshot(["r1": "t1", "r2": "t2", "r3": "t3"])
        capture.records["x"] = .init(recordType: "CDMR", changeTag: "tx")
        capture.records["r4"] = .init(recordType: "CD_Trip", changeTag: "t4")
        let result = OldZoneCoverage.evaluate(capture, against: .evidence([
            evidence("r1", tag: "t1", type: "CD_Stay"),
            evidence("r2", tag: "t2", zone: "other.zone"),
            evidence("r3", tag: "t3", rowExists: false),
            evidence("r4", tag: "t4", rowExists: false, needsCloudDelete: true),
        ]))
        #expect(result == .gap(.init(missing: 3, unknownType: 1)))
    }

    @Test("An empty or missing old zone is covered by anything, even no evidence")
    func emptyZone() {
        var missing = snapshot([:])
        missing.zoneExists = false
        #expect(OldZoneCoverage.evaluate(missing, against: .evidence([])) == .covered(records: 0))
        #expect(OldZoneCoverage.evaluate(snapshot([:]), against: .evidence([])) == .covered(records: 0))
        // A store that never mirrored covers nothing that is in the zone.
        #expect(OldZoneCoverage.evaluate(snapshot(["r1": "t1"]), against: .evidence([])) == .gap(.init(missing: 1)))
    }

    @Test("A hydrated source covers the zone while it still equals the proven capture")
    func hydrationSource() {
        let proven = snapshot(["r1": "t1", "r2": "t2"])
        #expect(OldZoneCoverage.evaluate(proven, against: .hydration(proven)) == .covered(records: 2))
        // Deleted since: still covered (nothing in the zone is missing here).
        #expect(OldZoneCoverage.evaluate(snapshot(["r1": "t1"]), against: .hydration(proven)) == .covered(records: 1))
        // An old-app edit or a new record after hydration is a gap.
        #expect(OldZoneCoverage.evaluate(snapshot(["r1": "t1b", "r2": "t2", "r3": "t3"]), against: .hydration(proven))
            == .gap(.init(missing: 1, tagDiffers: 1)))
    }

    @Test("A mirror is proven only when it holds exactly the captured versions")
    func mirrorCheck() {
        let capture = snapshot(["r1": "t1", "r2": "t2"])
        #expect(OldZoneCoverage.mirrorCheck(capture: capture, mirror: [
            evidence("r1", tag: "t1"), evidence("r2", tag: "t2"),
        ]).isProven)
        let stale = OldZoneCoverage.mirrorCheck(capture: capture, mirror: [evidence("r1", tag: "t0"), evidence("r2", tag: "t2")])
        #expect(stale.gap == .init(tagDiffers: 1))
        let incomplete = OldZoneCoverage.mirrorCheck(capture: capture, mirror: [evidence("r1", tag: "t1")])
        #expect(incomplete.gap == .init(missing: 1))
        let ahead = OldZoneCoverage.mirrorCheck(capture: capture, mirror: [
            evidence("r1", tag: "t1"), evidence("r2", tag: "t2"), evidence("r3", tag: "t3"),
        ])
        #expect(ahead.extra == 1 && !ahead.isProven)
        let deletedRow = OldZoneCoverage.mirrorCheck(capture: capture, mirror: [
            evidence("r1", tag: "t1"), evidence("r2", tag: "t2", rowExists: false),
        ])
        #expect(deletedRow.gap == .init(missing: 1))
    }

    @Test("The evidence file reads back; a malformed line fails the read")
    func evidenceFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeEvidence([evidence("r1", tag: "t1"), evidence("r2", tag: nil)], in: directory)
        let file = directory.appendingPathComponent(OldZoneEvidenceRecord.fileName)
        let records = try OldZoneEvidenceRecord.read(from: file)
        #expect(records.map(\.recordName) == ["r1", "r2"])
        // WP1's documented line format.
        let line = #"{"_pk":12,"changeTag":null,"entity":"Trip","needsCloudDelete":false,"needsUpload":false,"recordName":"R1","recordType":"CD_Trip","rowExists":true,"zoneName":"com.apple.coredata.cloudkit.zone"}"#
        try Data((line + "\n{oops\n").utf8).write(to: file)
        #expect(throws: OldZoneEvidenceRecord.ReadError.malformed(line: 2)) { try OldZoneEvidenceRecord.read(from: file) }
        try Data((line + "\n").utf8).write(to: file)
        #expect(try OldZoneEvidenceRecord.read(from: file).first?.pk == 12)
    }
}

// MARK: - Ownership

struct AccountOwnershipTests {
    private func decide(
        _ source: AccountOwnership.Source, lookup: FakeLookup = FakeLookup()
    ) async -> AccountOwnership.Record {
        await AccountOwnership.decide(source: source, account: "_alice", lookup: lookup, now: .distantPast)
    }

    private func legacy(_ records: [OldZoneEvidenceRecord]) throws -> (AccountOwnership.Source, URL) {
        let directory = try temporaryDirectory()
        try writeEvidence(records, in: directory)
        return (.legacyStore(.records(count: records.count),
                             evidenceFile: directory.appendingPathComponent(OldZoneEvidenceRecord.fileName)), directory)
    }

    @Test("Evidence without records: never mirrored or nothing to own is local-only; anything else unknown")
    func evidenceRows() async {
        #expect(await decide(.legacyStore(.noMirroringTables, evidenceFile: nil)).state == .provenLocalOnly)
        #expect(await decide(.legacyStore(.noRecordMetadata(entityRowCount: 0), evidenceFile: nil)).state == .provenLocalOnly)
        #expect(await decide(.legacyStore(.noRecordMetadata(entityRowCount: 4), evidenceFile: nil)).state == .unknown)
        #expect(await decide(.legacyStore(.unreadable(reason: "metadataTable"), evidenceFile: nil)).state == .unknown)
        // Records claimed but the file is gone.
        #expect(await decide(.legacyStore(.records(count: 3), evidenceFile: URL(fileURLWithPath: "/nonexistent"))).state == .unknown)
        #expect(await decide(.hydration(account: "_alice")) == .init(
            state: .ownerCurrent, accountRecordName: "_alice", decidedAt: .distantPast))
        #expect(await decide(.adoptedExisting).state == .unchanged)
        #expect(await decide(.empty).state == .provenLocalOnly)
    }

    @Test("One sampled record in the account's old zone proves it; none is no match; a partial match is a match")
    func sampled() async throws {
        let (source, directory) = try legacy((1...30).map { evidence("r\($0)", tag: "t\($0)", pk: Int64($0)) })
        defer { try? FileManager.default.removeItem(at: directory) }
        let none = await decide(source)
        #expect(none.state == .sampledNoMatch && none.sampled == 20 && none.matched == 0)
        #expect(none.accountRecordName == "_alice")
        let sample = AccountOwnership.sampleCandidates(try OldZoneEvidenceRecord.read(
            from: directory.appendingPathComponent(OldZoneEvidenceRecord.fileName)))
        let partial = await decide(source, lookup: FakeLookup(existing: [sample[3]], failing: [sample[4]]))
        #expect(partial.state == .sampledMatch && partial.matched == 1)
    }

    @Test("A network error with no hit is undecided; an empty sample is unknown")
    func networkAndEmpty() async throws {
        let (source, directory) = try legacy([evidence("r1", tag: "t1"), evidence("r2", tag: "t2")])
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await decide(source, lookup: FakeLookup(failing: ["r2"])).state == .undecided)
        #expect(await decide(source, lookup: FakeLookup(failing: ["r1", "r2"])).state == .undecided)
        // No candidate: no change tags, another zone or an unknown type.
        let (empty, emptyDirectory) = try legacy([
            evidence("r1", tag: nil), evidence("r2", tag: "t2", zone: "other.zone"), evidence("r3", tag: "t3", type: "CDMR"),
        ])
        defer { try? FileManager.default.removeItem(at: emptyDirectory) }
        let record = await decide(empty, lookup: FakeLookup(existing: ["r1", "r2", "r3"]))
        #expect(record.state == .unknown)
    }

    @Test("The sample is deterministic, evenly spread and at most 20 names")
    func sampleShape() {
        let records = (0..<100).map { evidence(String(format: "n%03d", $0), tag: "t") }
        let sample = AccountOwnership.sampleCandidates(records.reversed())
        #expect(sample.count == 20)
        #expect(sample == AccountOwnership.sampleCandidates(records))
        #expect(sample.first == "n000" && sample.last == "n095")
        #expect(AccountOwnership.sampleCandidates(Array(records.prefix(5))).count == 5)
    }

    @Test("Unknown or unmatched evidence never starts without the user's confirmation, a nil previous user included")
    func authorization() {
        func record(_ state: AccountOwnership.State, _ account: String? = "_alice") -> AccountOwnership.Record {
            .init(state: state, accountRecordName: account, decidedAt: .distantPast)
        }
        let sentinel = AccountOwnership.sentinel
        for state in [AccountOwnership.State.unknown, .sampledNoMatch] {
            for last in [nil, sentinel, "_bob"] as [String?] {
                #expect(AccountOwnership.authorize(record(state), account: "_alice", lastSyncedUser: last) == .needsConfirmation)
            }
            // `adoptCurrentAccount` records the confirmed account.
            #expect(AccountOwnership.authorize(record(state), account: "_alice", lastSyncedUser: "_alice") == .start)
        }
        #expect(AccountOwnership.authorize(nil, account: "_alice", lastSyncedUser: nil) == .notReady)
        #expect(AccountOwnership.authorize(record(.undecided), account: "_alice", lastSyncedUser: "_alice") == .notReady)
        #expect(AccountOwnership.authorize(record(.provenLocalOnly, nil), account: "_alice", lastSyncedUser: nil) == .start)
        #expect(AccountOwnership.authorize(record(.provenLocalOnly, nil), account: "_alice", lastSyncedUser: "_bob") == .needsConfirmation)
        #expect(AccountOwnership.authorize(record(.sampledMatch), account: "_alice", lastSyncedUser: nil) == .start)
        #expect(AccountOwnership.authorize(record(.sampledMatch), account: "_bob", lastSyncedUser: nil) == .needsConfirmation)
        #expect(AccountOwnership.authorize(record(.sampledMatch), account: "_bob", lastSyncedUser: "_alice") == .needsConfirmation)
        #expect(AccountOwnership.authorize(record(.ownerCurrent), account: "_alice", lastSyncedUser: sentinel) == .start)
        #expect(AccountOwnership.authorize(record(.unchanged, nil), account: "_alice", lastSyncedUser: "_alice") == .start)
    }

    @Test("Seeding: owners seed themselves, unknown and unmatched seed the sentinel, a signed-in user is never replaced")
    func seeding() {
        func seed(_ state: AccountOwnership.State, _ last: String?, account: String = "_alice") -> String? {
            AccountOwnership.seededLastUser(
                for: .init(state: state, accountRecordName: "_alice", decidedAt: .distantPast),
                account: account, lastSyncedUser: last)
        }
        #expect(seed(.sampledMatch, nil) == "_alice")
        #expect(seed(.ownerCurrent, AccountOwnership.sentinel) == "_alice")
        #expect(seed(.sampledNoMatch, nil) == AccountOwnership.sentinel)
        #expect(seed(.unknown, nil) == AccountOwnership.sentinel)
        #expect(seed(.unknown, AccountOwnership.sentinel) == nil)
        #expect(seed(.provenLocalOnly, nil) == nil)
        for state in AccountOwnership.State.allCases { #expect(seed(state, "_bob") == nil) }
        #expect(seed(.sampledMatch, nil, account: "_bob") == AccountOwnership.sentinel)
    }

    @Test("An account change drops a decision about the previous account that no start used")
    func accountChange() {
        let matched = AccountOwnership.Record(state: .sampledMatch, accountRecordName: "_alice", decidedAt: .distantPast)
        #expect(AccountOwnership.invalidated(matched, newAccount: "_bob", lastSyncedUser: nil) == nil)
        #expect(AccountOwnership.invalidated(matched, newAccount: nil, lastSyncedUser: AccountOwnership.sentinel) == nil)
        // Used by a start: the account policy rules from here.
        #expect(AccountOwnership.invalidated(matched, newAccount: "_bob", lastSyncedUser: "_alice") == matched)
        #expect(AccountOwnership.invalidated(matched, newAccount: "_alice", lastSyncedUser: nil) == matched)
        let local = AccountOwnership.Record(state: .provenLocalOnly, decidedAt: .distantPast)
        #expect(AccountOwnership.invalidated(local, newAccount: "_bob", lastSyncedUser: nil) == local)
        #expect(AccountOwnership.needsDecision(matched, account: "_bob", lastSyncedUser: nil))
        #expect(!AccountOwnership.needsDecision(matched, account: "_bob", lastSyncedUser: "_alice"))
        #expect(AccountOwnership.needsDecision(
            .init(state: .undecided, accountRecordName: "_alice", decidedAt: .distantPast), account: "_alice", lastSyncedUser: nil))
        #expect(AccountOwnership.needsDecision(nil, account: "_alice", lastSyncedUser: nil))
    }
}

// MARK: - Start refusal

@MainActor
struct MigrationStartCheckTests {
    private func defaults() throws -> (UserDefaults, String) {
        let suite = "WP6Start-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    @Test("No update gate, or a store not yet active, never starts")
    func notActive() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(await MigrationStartCheck.evaluate(
            gate: nil, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .notActive)
        #expect(await MigrationStartCheck.evaluate(
            gate: FakeGate(nil), account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .notActive)
    }

    @Test("Ownership is decided once and stored; the authorizing states start")
    func decidesAndStarts() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", evidence: .noMirroringTables))
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .start)
        #expect(gate.state.ownership?.state == .provenLocalOnly)
        #expect(gate.state.handoff == .pending)
        #expect(defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == nil)

        let hydrated = FakeGate(.init(origin: .hydration, runID: "R", hydrationAccount: "_alice"))
        #expect(await MigrationStartCheck.evaluate(
            gate: hydrated, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .start)
        #expect(defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == "_alice")
    }

    @Test("Unknown evidence seeds the sentinel and asks; the confirmed account then starts")
    func unknownAsks() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", evidence: .noRecordMetadata(entityRowCount: 9)))
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .needsConfirmation)
        #expect(defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == AccountOwnership.sentinel)
        // `adoptCurrentAccount`.
        defaults.set("_alice", forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName)
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .start)
    }

    @Test("A failed check or an unsaved decision does not start, and is retried")
    func notReady() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeEvidence([evidence("r1", tag: "t1")], in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(failing: ["r1"]), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .notReady)
        #expect(gate.state.ownership?.state == .undecided)
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(existing: ["r1"]), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .start)
        #expect(gate.state.ownership?.state == .sampledMatch)

        let unsaved = FakeGate(.init(origin: .freshEmpty))
        unsaved.failSave = true
        #expect(await MigrationStartCheck.evaluate(
            gate: unsaved, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts("_alice"), handoffs: FakeHandoffStore(), userRows: { false }) == .notReady)
        #expect(MigrationStartCheck.retryDelay(attempt: 1) == .seconds(60))
    }

    @Test("Lookups that ran while another account signed in prove nothing and record nothing")
    func accountSwitchDuringLookup() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeEvidence([evidence("r1", tag: "t1")], in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        #expect(await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(existing: ["r1"]),
            accounts: FakeAccounts("_bob"), handoffs: FakeHandoffStore(), userRows: { false }) == .notReady)
        #expect(gate.state.ownership == nil)
        #expect(defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == nil)
        #expect(MigrationStartCheck.retryDelay(attempt: 9) == .seconds(900))
    }
}

// MARK: - Handoff

struct MigrationHandoffTests {
    private let owner = AccountOwnership.Record(state: .sampledMatch, accountRecordName: "_alice", decidedAt: .distantPast)

    @Test("The gate needs an authorizing ownership, the whole store uploaded and coverage")
    func gate() {
        let covered = OldZoneCoverage.Result.covered(records: 3)
        let legacy = MigrationHandoff.Source.legacyStore(.records(count: 3))
        #expect(MigrationHandoff.decide(source: legacy, ownership: owner, account: "_alice", readiness: ready, coverage: covered)
            == .write(rowCount: 12, coveredOldZoneRecords: 3))
        for state in [AccountOwnership.State.unknown, .sampledNoMatch, .undecided, .unchanged] {
            let other = AccountOwnership.Record(state: state, accountRecordName: "_alice", decidedAt: .distantPast)
            #expect(MigrationHandoff.decide(source: legacy, ownership: other, account: "_alice", readiness: ready, coverage: covered)
                == .wait(.ownership))
        }
        #expect(MigrationHandoff.decide(source: legacy, ownership: owner, account: "_bob", readiness: ready, coverage: covered)
            == .wait(.accountMismatch))
        var notSwept = ready
        notSwept.uploadSweepDone = false
        var unacknowledged = ready
        unacknowledged.rowsWithoutServerRecord = 1
        var pending = ready
        pending.pendingChanges = 2
        var oversized = ready
        oversized.oversized = 1
        var unscanned = ready
        unscanned.rowsChecked = false
        for readiness in [notSwept, unacknowledged, pending, oversized, unscanned] {
            #expect(MigrationHandoff.decide(source: legacy, ownership: owner, account: "_alice", readiness: readiness, coverage: covered)
                == .wait(.notUploaded))
        }
        #expect(MigrationHandoff.decide(source: legacy, ownership: owner, account: "_alice", readiness: ready,
                                        coverage: .gap(.init(missing: 1))) == .gap(.init(missing: 1)))
        var diverged = ready
        diverged.divergedOnFirstContact = 2
        #expect(MigrationHandoff.decide(source: legacy, ownership: owner, account: "_alice", readiness: diverged, coverage: covered)
            == .gap(.init(diverged: 2)))
        #expect(MigrationHandoff.decide(source: .none, ownership: owner, account: "_alice", readiness: ready, coverage: covered)
            == .notApplicable)
        #expect(MigrationHandoff.decide(source: .legacyStore(.unreadable(reason: "x")), ownership: owner, account: "_alice",
                                        readiness: ready, coverage: covered) == .wait(.evidenceUnreadable))
    }

    @Test("Origins without a migration source never hand off")
    func notApplicableOrigins() {
        for origin in [MigrationCloudFacts.Origin.adoptedExisting, .freshEmpty, .continuedWithoutOlderTrips, .continuedWithoutICloudData] {
            #expect(MigrationCloudFacts(origin: origin).initialHandoff == .notApplicable)
        }
        #expect(MigrationCloudFacts(origin: .legacyStore).initialHandoff == .pending)
        #expect(MigrationCloudFacts(origin: .hydration).initialHandoff == .pending)
    }

    private func legacyFacts(_ records: [OldZoneEvidenceRecord]) throws -> MigrationCloudFacts {
        let directory = try temporaryDirectory()
        try writeEvidence(records, in: directory)
        return MigrationCloudFacts(origin: .legacyStore, runID: "RUN1", runDirectory: directory, evidence: .records(count: records.count))
    }

    @Test("A handoff is written only after the upload sweep and with proven coverage")
    func writesOnlyWhenCovered() async throws {
        let facts = try legacyFacts([evidence("r1", tag: "t1"), evidence("r2", tag: "t2")])
        defer { try? FileManager.default.removeItem(at: facts.runDirectory!) }
        let zone = FakeOldZone(records: ["r1": "t1", "r2": "t2"])
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs(), now: { Date(timeIntervalSinceReferenceDate: 5) })
        var notSwept = ready
        notSwept.uploadSweepDone = false
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: notSwept)
            == .waiting(.notUploaded))
        #expect(store.saved.isEmpty)

        // Trip Q reached the old zone from another device; this one never had it.
        zone.put("Q", tag: "tq")
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready)
            == .gap(.init(missing: 1)))
        #expect(store.saved.isEmpty)

        zone.delete("Q")
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready)
            == .wrote(at: Date(timeIntervalSinceReferenceDate: 5)))
        let saved = try #require(store.saved.first)
        #expect(saved.map(\.recordID.recordName) == ["handoff-RUN1", "handoff"])
        #expect(saved.allSatisfy { $0.recordType == MigrationHandoff.recordType })
        #expect(saved.first?[MigrationHandoff.Field.coveredOldZoneRecords] as? Int == 2)
        #expect(saved.first?[MigrationHandoff.Field.rowCount] as? Int == 12)
    }

    @Test("Readiness lost while the old zone was read (a zone reset, new work) writes nothing")
    func readinessRechecked() async throws {
        let facts = try legacyFacts([evidence("r1", tag: "t1")])
        defer { try? FileManager.default.removeItem(at: facts.runDirectory!) }
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: FakeOldZone(records: ["r1": "t1"]), store: store,
            deleteIDs: FakeDeleteIDs())
        final class Reads: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let reads = Reads()
        var reset = ready
        reset.uploadSweepDone = false
        let outcome = await evaluator.evaluate(
            facts: facts, ownership: owner, account: "_alice",
            readiness: { [reset] in reads.next() == 1 ? ready : reset },
            tombstones: { _ in LegacyDeleteTombstones() })
        #expect(outcome == .waiting(.notUploaded))
        #expect(reads.count == 2)
        #expect(store.saved.isEmpty)
        var blocked = ready
        blocked.blockedRecords = 1
        #expect(!blocked.mayBeReady)
    }

    @Test("Another account, a failed capture or a failed save writes nothing that counts")
    func failures() async throws {
        let facts = try legacyFacts([evidence("r1", tag: "t1")])
        defer { try? FileManager.default.removeItem(at: facts.runDirectory!) }
        let zone = FakeOldZone(records: ["r1": "t1"])
        let accounts = FakeAccounts("_bob")
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(accounts: accounts, oldZone: zone, store: store, deleteIDs: FakeDeleteIDs())
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready)
            == .waiting(.accountMismatch))
        accounts.name = "_alice"
        zone.failNext(.transient(code: 3))
        if case .failed = await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready) {} else {
            Issue.record("a failed capture must not decide")
        }
        store.failSave = true
        if case .failed = await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready) {} else {
            Issue.record("a failed save must not count as written")
        }
        #expect(store.saved.isEmpty)
        // The account switched while the zone was read.
        store.failSave = false
        zone.beforeFetch = { _, _ in accounts.name = "_bob" }
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready)
            == .waiting(.accountMismatch))
        #expect(store.saved.isEmpty)
    }

    @Test("A hydrated device hands off against its proven capture")
    func hydratedHandoff() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try HydrationDriver.writeCapture(snapshot(["r1": "t1", "Q": "tq"]), to: HydrationDriver.captureURL(in: directory))
        let facts = MigrationCloudFacts(origin: .hydration, runID: "RUN2", runDirectory: directory, hydrationAccount: "_alice")
        let zone = FakeOldZone(records: ["r1": "t1", "Q": "tq"])
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs())
        let hydrationOwner = AccountOwnership.Record(state: .ownerCurrent, accountRecordName: "_alice", decidedAt: .distantPast)
        let outcome = await evaluator.evaluate(facts: facts, ownership: hydrationOwner, account: "_alice", fixed: ready)
        if case .wrote = outcome {} else { Issue.record("expected a handoff, got \(outcome)") }
        zone.put("Q", tag: "tq2")
        #expect(await evaluator.evaluate(facts: facts, ownership: hydrationOwner, account: "_alice", fixed: ready)
            == .gap(.init(tagDiffers: 1)))
    }

    @Test("Without readable evidence there is no handoff")
    func unreadableEvidence() async {
        let facts = MigrationCloudFacts(
            origin: .legacyStore, runID: "R", runDirectory: URL(fileURLWithPath: "/nonexistent"), evidence: .records(count: 2))
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: FakeOldZone(), store: FakeHandoffStore(),
            deleteIDs: FakeDeleteIDs())
        #expect(await evaluator.evaluate(facts: facts, ownership: owner, account: "_alice", fixed: ready)
            == .waiting(.evidenceUnreadable))
    }

    @Test("Handoff marker lookups: a missing record or zone is absence, anything else unknown")
    func markerPresence() {
        #expect(CloudKitHandoffStore.presence(after: CKError(.unknownItem)) == .absent)
        #expect(CloudKitHandoffStore.presence(after: CKError(.zoneNotFound)) == .absent)
        #expect(CloudKitHandoffStore.presence(after: CKError(.networkUnavailable))
            == .unknown(code: CKError.Code.networkUnavailable.rawValue))
        #expect(CloudKitHandoffStore.presence(after: CocoaError(.fileNoSuchFile)) == .unknown(code: -1))
    }
}

// MARK: - Monitor

@MainActor
struct OldZoneMonitorTests {
    private final class Log {
        var raised: [String] = []
        var withdrawn = 0
        var statuses: [MigrationReceipt.SyncSummary.Monitor] = []
    }

    private func monitor(
        _ zone: FakeOldZone, now: @escaping @Sendable () -> Date
    ) throws -> (OldZoneMonitor, Log, UserDefaults, String) {
        let suite = "WP6Monitor-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let log = Log()
        let monitor = OldZoneMonitor(
            defaults: defaults, source: zone, raise: { log.raised.append($0) }, withdraw: { log.withdrawn += 1 },
            recordStatus: { log.statuses.append($0) }, now: now)
        return (monitor, log, defaults, suite)
    }

    @Test("A baseline, then quiet checks; an old-app change raises the banner once per change")
    func changes() async throws {
        let zone = FakeOldZone(records: ["r1": "t1"])
        let (monitor, log, defaults, suite) = try monitor(zone, now: { Date(timeIntervalSinceReferenceDate: 100_000) })
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(await monitor.check(account: "_alice", trigger: .syncStarted) == .baselined)
        #expect(await monitor.check(account: "_alice", trigger: .syncStarted) == .skipped)
        #expect(await monitor.check(account: "_alice", trigger: .oldSubscriptionPush) == .skipped)
        defaults.removeObject(forKey: "unused")
        // Due again once the interval passed (rewind the stored check time).
        var baseline = try #require(monitor.baseline)
        baseline.lastCheckAt = .distantPast
        defaults.set(try JSONEncoder().encode(baseline), forKey: OldZoneMonitor.baselineKey)
        #expect(await monitor.check(account: "_alice", trigger: .foreground) == .quiet)
        baseline = try #require(monitor.baseline)
        baseline.lastCheckAt = .distantPast
        defaults.set(try JSONEncoder().encode(baseline), forKey: OldZoneMonitor.baselineKey)
        zone.put("r1", tag: "t1b", date: Date(timeIntervalSinceReferenceDate: 7))
        let outcome = await monitor.check(account: "_alice", trigger: .oldSubscriptionPush)
        #expect(outcome == .changed(occurrence: Date(timeIntervalSinceReferenceDate: 7).formatted(.iso8601)))
        #expect(log.raised.count == 1)
        #expect(log.statuses == [.baselined, .quiet, .changesSeen])
    }

    @Test("Check intervals: foreground every 6 hours, pushes every minute, a clock set back is due")
    func intervals() {
        let last = Date(timeIntervalSinceReferenceDate: 0)
        #expect(!OldZoneMonitor.isDue(.foreground, lastCheckAt: last, now: last.addingTimeInterval(3600)))
        #expect(OldZoneMonitor.isDue(.foreground, lastCheckAt: last, now: last.addingTimeInterval(6 * 3600)))
        #expect(!OldZoneMonitor.isDue(.oldSubscriptionPush, lastCheckAt: last, now: last.addingTimeInterval(30)))
        #expect(OldZoneMonitor.isDue(.oldSubscriptionPush, lastCheckAt: last, now: last.addingTimeInterval(61)))
        #expect(OldZoneMonitor.isDue(.foreground, lastCheckAt: last, now: last.addingTimeInterval(-1)))
        #expect(OldZoneMonitor.isDue(.syncStarted, lastCheckAt: nil, now: last))
    }

    @Test("An account change drops the baseline and the banner; the zone appearing later is a change")
    func accountAndZone() async throws {
        let zone = FakeOldZone()
        zone.exists = false
        let (monitor, log, defaults, suite) = try monitor(zone, now: { .now })
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(await monitor.check(account: "_alice", trigger: .syncStarted) == .baselined)
        #expect(monitor.baseline?.zoneExists == false)
        zone.exists = true
        zone.put("r1", tag: "t1")
        var baseline = try #require(monitor.baseline)
        baseline.lastCheckAt = .distantPast
        defaults.set(try JSONEncoder().encode(baseline), forKey: OldZoneMonitor.baselineKey)
        if case .changed = await monitor.check(account: "_alice", trigger: .foreground) {} else {
            Issue.record("a zone that appeared is a change")
        }
        // Another account: the old baseline goes, a new one is taken.
        #expect(await monitor.check(account: "_bob", trigger: .syncStarted) == .baselined)
        #expect(log.withdrawn == 1)
        #expect(monitor.baseline?.accountRecordName == "_bob")
    }

    @Test("An account change during the first capture leaves no baseline for the old account")
    func accountChangeDuringBaseline() async throws {
        final class Box: @unchecked Sendable { var monitor: OldZoneMonitor? }
        let box = Box()
        let zone = HookedZone(FakeOldZone(records: ["r1": "t1"])) {
            await MainActor.run { box.monitor?.accountChanged() }
        }
        let suite = "WP6Monitor-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let log = Log()
        let monitor = OldZoneMonitor(
            defaults: defaults, source: zone, raise: { log.raised.append($0) }, withdraw: { log.withdrawn += 1 },
            recordStatus: { log.statuses.append($0) })
        box.monitor = monitor
        #expect(await monitor.check(account: "_alice", trigger: .syncStarted) == .skipped)
        #expect(monitor.baseline == nil)
        #expect(log.raised.isEmpty && log.statuses.isEmpty)
    }

    @Test("An expired token rebaselines without a banner; a network error is unavailable")
    func expiredAndOffline() async throws {
        let zone = FakeOldZone(records: ["r1": "t1"])
        let (monitor, log, defaults, suite) = try monitor(zone, now: { .now })
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(await monitor.check(account: "_alice", trigger: .syncStarted) == .baselined)
        var baseline = try #require(monitor.baseline)
        baseline.lastCheckAt = .distantPast
        defaults.set(try JSONEncoder().encode(baseline), forKey: OldZoneMonitor.baselineKey)
        zone.put("r2", tag: "t2")
        zone.expireTokens()
        #expect(await monitor.check(account: "_alice", trigger: .foreground) == .rebaselined)
        #expect(log.raised.isEmpty)
        baseline = try #require(monitor.baseline)
        baseline.lastCheckAt = .distantPast
        defaults.set(try JSONEncoder().encode(baseline), forKey: OldZoneMonitor.baselineKey)
        zone.failNext(.transient(code: 4))
        #expect(await monitor.check(account: "_alice", trigger: .foreground) == .unavailable)
    }
}

// MARK: - Hydration

struct HydrationProbeTests {
    @Test("Eligible only with an account, old-zone records and proven absence of a handoff")
    func eligibilityRule() {
        func rule(_ account: String?, retired: Bool = false, _ zone: HydrationProbe.OldZoneContents,
                  _ handoff: MigrationHandoff.Presence) -> HydrationProbe.Eligibility {
            HydrationProbe.eligibility(account: account, retired: retired, oldZone: zone, handoff: handoff)
        }
        #expect(rule("_a", .hasRecords, .absent) == .eligible(account: "_a"))
        #expect(rule(nil, .hasRecords, .absent) == .ineligible(.noAccount))
        #expect(rule("_a", retired: true, .hasRecords, .absent) == .ineligible(.oldZoneRetired))
        #expect(rule("_a", .hasRecords, .present) == .ineligible(.handoffExists))
        #expect(rule("_a", .unknown(code: 4), .present) == .ineligible(.handoffExists))
        #expect(rule("_a", .empty, .unknown(code: 4)) == .ineligible(.oldZoneEmpty))
        #expect(rule("_a", .hasRecords, .unknown(code: 4)) == .undetermined(code: 4))
        #expect(rule("_a", .unknown(code: 3), .absent) == .undetermined(code: 3))
    }

    @Test("The probe reads the account, the old zone and the handoff marker")
    func probe() async {
        let zone = FakeOldZone(records: ["r1": "t1"])
        #expect(await HydrationProbe.probe(
            accounts: FakeAccounts("_a"), oldZone: zone, handoffs: FakeHandoffStore(), retired: { false })
            == .eligible(account: "_a"))
        #expect(await HydrationProbe.probe(
            accounts: FakeAccounts("_a"), oldZone: zone, handoffs: FakeHandoffStore(.present), retired: { false })
            == .ineligible(.handoffExists))
        let empty = FakeOldZone()
        empty.exists = false
        #expect(await HydrationProbe.probe(
            accounts: FakeAccounts("_a"), oldZone: empty, handoffs: FakeHandoffStore(.unknown(code: 1)), retired: { false })
            == .ineligible(.oldZoneEmpty))
        let offline = FakeAccounts("_a")
        offline.fails = true
        if case .undetermined = await HydrationProbe.probe(
            accounts: offline, oldZone: zone, handoffs: FakeHandoffStore(), retired: { false }) {} else {
            Issue.record("an unreadable account is undetermined")
        }
        #expect(HydrationProbe.backoff(attempt: 1) == .seconds(5))
        #expect(HydrationProbe.backoff(attempt: 20) == .seconds(300))
    }

    @Test("Right before activation: same account and still no handoff, else discard or retry")
    func recheck() async {
        #expect(await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: "_a", accounts: FakeAccounts("_a"), handoffs: FakeHandoffStore()) == .proceed)
        #expect(await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: "_a", accounts: FakeAccounts("_a"), handoffs: FakeHandoffStore(.present))
            == .discard(.handoffAppeared))
        #expect(await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: "_a", accounts: FakeAccounts("_b"), handoffs: FakeHandoffStore()) == .discard(.accountChanged))
        #expect(await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: "_a", accounts: FakeAccounts("_a"), handoffs: FakeHandoffStore(.unknown(code: 4)))
            == .retry(code: 4))
    }

    @Test("The mirror is proven against a stable capture, waiting out a lagging import and old-app changes")
    func driverStabilizes() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let zone = FakeOldZone(records: ["r1": "t1", "r2": "t2"])
        let mirror = FakeMirror(zone: zone, lag: 1)
        // An old-app device edits once mid-hydration.
        zone.beforeFetch = { zone, fetch in if fetch == 4 { zone.put("r3", tag: "t3") } }
        let outcome = try await HydrationDriver.hydrate(
            runDirectory: directory, account: "_a", accounts: FakeAccounts("_a"), oldZone: zone, mirror: mirror)
        #expect(outcome.capture.records.mapValues(\.changeTag) == ["r1": "t1", "r2": "t2", "r3": "t3"])
        #expect(outcome.rounds >= 2)
        #expect(HydrationDriver.readCapture(at: HydrationDriver.captureURL(in: directory)) == outcome.capture)
    }

    @Test("Unknown record types fail closed; an account change, an emptied zone or no proof in time end the run")
    func driverFailures() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let odd = FakeOldZone(records: ["r1": "t1"])
        odd.put("m1", tag: "tm", type: "CDMR")
        await #expect(throws: HydrationDriver.Failure.unknownRecordType) {
            _ = try await HydrationDriver.hydrate(
                runDirectory: directory, account: "_a", accounts: FakeAccounts("_a"), oldZone: odd, mirror: FakeMirror(zone: odd))
        }
        let zone = FakeOldZone(records: ["r1": "t1"])
        await #expect(throws: HydrationDriver.Failure.accountChanged) {
            _ = try await HydrationDriver.hydrate(
                runDirectory: directory, account: "_a", accounts: FakeAccounts("_b"), oldZone: zone, mirror: FakeMirror(zone: zone))
        }
        let emptied = FakeOldZone()
        await #expect(throws: HydrationDriver.Failure.oldZoneEmpty) {
            _ = try await HydrationDriver.hydrate(
                runDirectory: directory, account: "_a", accounts: FakeAccounts("_a"), oldZone: emptied, mirror: FakeMirror(zone: emptied))
        }
        // A mirror that never catches up runs out of time.
        let stuck = FakeMirror(zone: zone, lag: .max)
        await #expect(throws: HydrationDriver.Failure.retryable(reason: "timeLimit")) {
            _ = try await HydrationDriver.hydrate(
                runDirectory: directory, account: "_a", accounts: FakeAccounts("_a"), oldZone: zone, mirror: stuck,
                timeLimit: .milliseconds(50))
        }
        #expect(HydrationDriver.readCapture(at: HydrationDriver.captureURL(in: directory)) == nil)
    }
}

// MARK: - Store support

@MainActor
struct SyncStoreMigrationSupportTests {
    @Test("Natural-key holders are found by key; a zone reset keeps the state it is given")
    func naturalKeysAndReset() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(HexVisit(h3Index: "861f8d", firstVisited: .distantPast, centerLatitude: 1, centerLongitude: 2))
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        let held = try adapter.rows(of: "hex_visit", naturalKeys: [.text("861f8d"), .text("other")])
        #expect(held.map(\.id) == [NaturalKey.id(entity: "HexVisit", key: "861f8d")])
        #expect(try adapter.rows(of: "trip", naturalKeys: [.text("861f8d")]).isEmpty)

        let scope = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        var bookkeeping = CloudSyncBookkeeping()
        let replaced = FirstContactDivergence(
            recordName: "trip.A", entity: "trip", rowID: UUID(), generation: 0,
            columns: ["custom_name": .text("Alps")], replacedAt: .distantPast)
        bookkeeping.addDivergences([replaced, replaced])
        #expect(bookkeeping.divergences == [replaced])
        let kept = SyncPersistedState(engineState: nil, outboxCursor: 7, bookkeeping: try JSONEncoder().encode(bookkeeping))
        try adapter.saveSyncState(scope, SyncPersistedState(engineState: Data([1]), outboxCursor: 3, bookkeeping: nil))
        try adapter.resetSyncBookkeeping(scope, keeping: kept)
        #expect(try adapter.loadSyncState(scope) == kept)
    }
}

// MARK: - Follow-up: divergence, legacy deletes, empty-store recheck

/// Records the keys it is asked to tombstone and answers with `status`.
private final class FakeTombstones: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [[SyncRowKey]] = []
    var status: LegacyDeleteTombstones
    init(_ status: LegacyDeleteTombstones) { self.status = status }
    var asked: [[SyncRowKey]] { lock.withLock { _asked } }
    func write(_ keys: [SyncRowKey]) -> LegacyDeleteTombstones {
        lock.withLock { _asked.append(keys); return status }
    }
}

struct LegacyDeleteTombstoneTests {
    private let owner = AccountOwnership.Record(state: .sampledMatch, accountRecordName: "_alice", decidedAt: .distantPast)
    private let deletedID = UUID()

    private func facts(_ records: [OldZoneEvidenceRecord]) throws -> MigrationCloudFacts {
        let directory = try temporaryDirectory()
        try writeEvidence(records, in: directory)
        return MigrationCloudFacts(origin: .legacyStore, runID: "RUN1", runDirectory: directory, evidence: .records(count: records.count))
    }

    private func run(
        ids: [String: LegacyRecordID], tombstones: FakeTombstones, extra: [String: String] = [:],
        type: String = "CD_Trip",
        readiness: @escaping @Sendable () async throws -> MigrationHandoff.Readiness = { ready }
    ) async throws -> (MigrationHandoffEvaluator.Outcome, FakeHandoffStore) {
        let facts = try facts([
            evidence("r1", tag: "t1"),
            evidence("d1", tag: "td", type: type, rowExists: false, needsCloudDelete: true),
        ])
        defer { try? FileManager.default.removeItem(at: facts.runDirectory!) }
        let zone = FakeOldZone(records: ["r1": "t1"].merging(extra) { a, _ in a })
        zone.put("d1", tag: "td", type: type)
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs(ids: ids))
        let outcome = await evaluator.evaluate(
            facts: facts, ownership: owner, account: "_alice", readiness: readiness,
            tombstones: { keys in tombstones.write(keys) })
        return (outcome, store)
    }

    @Test("A legacy pending delete is covered only once its tombstone is acknowledged in the new zone")
    func waitsForTombstone() async throws {
        let pending = FakeTombstones(LegacyDeleteTombstones(pending: 1))
        let (waiting, unsaved) = try await run(ids: ["d1": .id(deletedID, changeTag: "td")], tombstones: pending)
        #expect(waiting == .waiting(.deletesNotUploaded))
        #expect(unsaved.saved.isEmpty)
        #expect(pending.asked == [[SyncRowKey(entity: "trip", id: deletedID)]])

        let done = FakeTombstones(LegacyDeleteTombstones(acknowledged: 1))
        let (wrote, saved) = try await run(ids: ["d1": .id(deletedID, changeTag: "td")], tombstones: done)
        if case .wrote = wrote {} else { Issue.record("expected a handoff, got \(wrote)") }
        #expect(saved.saved.count == 1)
        // A twin the old app kept holds the id: nothing to delete.
        let twin = FakeTombstones(LegacyDeleteTombstones(keptLive: 1))
        if case .wrote = try await run(ids: ["d1": .id(deletedID, changeTag: "td")], tombstones: twin).0 {} else {
            Issue.record("a kept twin settles the delete")
        }
    }

    @Test("Only the deleted version's id counts; readiness is read again after settling")
    func versionAndRecheck() async throws {
        let done = FakeTombstones(LegacyDeleteTombstones(acknowledged: 1))
        // The record changed since the capture: its id may be another one.
        if case .failed = try await run(ids: ["d1": .id(deletedID, changeTag: "td2")], tombstones: done).0 {} else {
            Issue.record("an id from another version must not be tombstoned")
        }
        #expect(done.asked.isEmpty)
        final class Reads: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let reads = Reads()
        var reset = ready
        reset.uploadSweepDone = false
        let (outcome, store) = try await run(
            ids: ["d1": .id(deletedID, changeTag: "td")], tombstones: done,
            readiness: { [reset] in reads.next() < 3 ? ready : reset })
        #expect(outcome == .waiting(.notUploaded))
        #expect(reads.count == 3)
        #expect(store.saved.isEmpty)
    }

    @Test("An unreadable row id is a gap; a failed read waits; a record gone from the old zone needs nothing")
    func idOutcomes() async throws {
        let tombstones = FakeTombstones(LegacyDeleteTombstones(pending: 1))
        #expect(try await run(ids: ["d1": .unreadable], tombstones: tombstones).0
            == .gap(.init(unresolvedDeletes: 1)))
        if case .failed = try await run(ids: ["d1": .failed(code: 4)], tombstones: tombstones).0 {} else {
            Issue.record("a failed read decides nothing")
        }
        if case .wrote = try await run(ids: ["d1": .gone], tombstones: tombstones).0 {} else {
            Issue.record("a record that left the old zone needs no tombstone")
        }
        #expect(tombstones.asked.isEmpty)
        // Natural-key rows take ids of their own: covered as before, no lookup.
        if case .wrote = try await run(ids: [:], tombstones: tombstones, type: "CD_HexVisit").0 {} else {
            Issue.record("a natural-key delete stays covered")
        }
    }

    @Test("Pending deletes are the captured versions the legacy store deleted")
    func pendingDeletes() {
        let capture = snapshot(["d1": "td", "d2": "new", "r1": "t1"])
        let found = OldZoneCoverage.pendingDeletes(capture, evidence: [
            evidence("d1", tag: "td", rowExists: false, needsCloudDelete: true),
            evidence("d2", tag: "old", rowExists: false, needsCloudDelete: true),
            evidence("d3", tag: "t3", rowExists: false, needsCloudDelete: true),
            evidence("r1", tag: "t1"),
        ])
        #expect(found.map(\.recordName) == ["d1"])
    }

    @Test("Record types map to the synced tables a row id names")
    func entityMapping() {
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_Trip") == "trip")
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_TripTitleVariant") == "trip_title_variant")
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_LocationPing") == "location_ping")
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_HomeAreaOverride") == "home_area_override")
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_HexVisit") == nil)
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_YearWrapped") == nil)
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CD_PhotoImportState") == nil)
        #expect(LegacyCloudZone.syncEntity(forRecordType: "CDMR") == nil)
    }

    @Test("A legacy record's row id reads from CD_id")
    func rowIDField() {
        let id = UUID()
        let record = CKRecord(recordType: "CD_Trip", recordID: CKRecord.ID(recordName: "x", zoneID: LegacyCloudZone.zoneID))
        record["CD_id"] = id.uuidString
        #expect(CloudKitLegacyRecordIDResolver.rowID(in: record) == .id(id, changeTag: nil))
        record["CD_id"] = "not a uuid"
        #expect(CloudKitLegacyRecordIDResolver.rowID(in: record) == .unreadable)
        record["CD_id"] = nil
        #expect(CloudKitLegacyRecordIDResolver.rowID(in: record) == .unreadable)
        #expect(CloudKitLegacyRecordIDResolver.outcome(after: CKError(.unknownItem)) == .gone)
        #expect(CloudKitLegacyRecordIDResolver.outcome(after: CKError(.networkFailure))
            == .failed(code: CKError.Code.networkFailure.rawValue))
    }
}

struct FirstContactDivergenceTests {
    private func divergence(_ name: String, _ value: String, acknowledged: Date? = nil) -> FirstContactDivergence {
        FirstContactDivergence(
            recordName: name, entity: "trip", rowID: UUID(), generation: 0,
            columns: ["custom_name": .text(value)], replacedAt: .distantPast, acknowledgedAt: acknowledged)
    }

    @Test("Every replaced version is kept; only unacknowledged ones hold the handoff")
    func kept() {
        var bookkeeping = CloudSyncBookkeeping()
        bookkeeping.addDivergences([divergence("trip.A", "v1"), divergence("trip.B", "v1")])
        bookkeeping.addDivergences([divergence("trip.A", "v2")])
        #expect(bookkeeping.divergences?.count == 3)
        #expect(bookkeeping.unresolvedDivergences == 3)
        bookkeeping.divergences?[0].acknowledgedAt = .now
        #expect(bookkeeping.unresolvedDivergences == 2)
        var readiness = ready
        readiness.divergedOnFirstContact = bookkeeping.unresolvedDivergences
        #expect(MigrationHandoff.decide(
            source: .legacyStore(.records(count: 1)),
            ownership: .init(state: .sampledMatch, accountRecordName: "_a", decidedAt: .distantPast),
            account: "_a", readiness: readiness, coverage: .covered(records: 1)) == .gap(.init(diverged: 2)))
    }

    @Test("Bookkeeping written before divergences were kept still decodes, and the kept rows round-trip")
    func compatibility() throws {
        let name = SyncRecordNaming.recordName(entity: "trip", id: UUID())
        let old = #"{"zoneCreated":true,"initialFetchDone":true,"uploadSweepDone":true,"deferred":[],"deferredDeletions":[],"oversized":[],"awaitingTombstone":[],"firstContactDivergences":[""# + name + #""]}"#
        let decoded = try JSONDecoder().decode(CloudSyncBookkeeping.self, from: Data(old.utf8))
        #expect(decoded.uploadSweepDone && decoded.divergences == nil && decoded.sweepResendsTombstones == nil)
        // Name-only divergences of the first build stay unresolved until resolved.
        #expect(decoded.unresolvedDivergences == 1 && decoded.totalDivergences == 1)
        var resolved = decoded
        #expect(resolved.acknowledgeDivergences(at: .distantPast) == 1)
        #expect(resolved.unresolvedDivergences == 0 && resolved.totalDivergences == 1)
        #expect(resolved.firstContactDivergences == nil && resolved.divergences?.first?.recordName == name)
        var bookkeeping = decoded
        bookkeeping.addDivergences([divergence("trip.A", "v1")])
        let again = try JSONDecoder().decode(CloudSyncBookkeeping.self, from: try JSONEncoder().encode(bookkeeping))
        #expect(again == bookkeeping)
    }

    @Test("The update's state: old state decodes; an unresolved divergence keeps the legacy files")
    func cloudState() throws {
        let old = #"{"handoff":{"pending":{}}}"#
        let decoded = try JSONDecoder().decode(MigrationCloudState.self, from: Data(old.utf8))
        #expect(decoded.divergence == nil && decoded.emptyStoreRecheck == nil && !decoded.blocksLegacyRetirement)
        var state = decoded
        state.divergence = .init(total: 2, unresolved: 1)
        #expect(state.blocksLegacyRetirement)
        state.divergence = .init(total: 2, unresolved: 0, resolvedAt: .now)
        #expect(!state.blocksLegacyRetirement)
    }

    @Test("The notice comes back for a new divergence or a new week; dismissing resolves nothing")
    @MainActor
    func notice() throws {
        let suite = "WP6Notice-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = LegacyNoticeCenter(defaults: defaults)
        let monday = Date(timeIntervalSinceReferenceDate: 786_000_000)
        let occurrence = CloudSyncController.divergenceOccurrence(total: 2, now: monday)
        center.raise(.iCloudVersionsDiffer, occurrence: occurrence)
        #expect(center.current == .iCloudVersionsDiffer)
        center.dismiss(.iCloudVersionsDiffer)
        #expect(center.current == nil)
        center.raise(.iCloudVersionsDiffer, occurrence: CloudSyncController.divergenceOccurrence(total: 2, now: monday))
        #expect(center.current == nil)
        center.raise(.iCloudVersionsDiffer, occurrence: CloudSyncController.divergenceOccurrence(
            total: 2, now: monday.addingTimeInterval(7 * 86_400)))
        #expect(center.current == .iCloudVersionsDiffer)
        #expect(CloudSyncController.divergenceOccurrence(total: 3, now: monday) != occurrence)
    }
}

@MainActor
struct EmptyStoreRecheckTests {
    private func defaults() throws -> (UserDefaults, String) {
        let suite = "WP6Recheck-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func evaluate(
        _ gate: FakeGate, _ defaults: UserDefaults, handoff: MigrationHandoff.Presence = .absent,
        rows: Bool = false, account: String = "_alice"
    ) async -> MigrationStartCheck.Decision {
        await MigrationStartCheck.evaluate(
            gate: gate, account: "_alice", defaults: defaults, lookup: FakeLookup(), accounts: FakeAccounts(account),
            handoffs: FakeHandoffStore(handoff), userRows: { rows })
    }

    private let noAccount = MigrationCloudFacts(origin: .freshEmpty, emptyReason: .noAccount)

    @Test("An empty store that never looked in iCloud looks once before the first start")
    func rehydrates() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = FakeGate(noAccount)
        #expect(await evaluate(gate, defaults) == .rehydrate)
        #expect(gate.state == MigrationCloudState())
        #expect(defaults.string(forKey: CloudSyncDefaultsKeys.lastSyncedUserRecordName) == nil)
        // An unknown marker or another account settles nothing.
        #expect(await evaluate(gate, defaults, handoff: .unknown(code: 4)) == .notReady)
        #expect(await evaluate(gate, defaults, account: "_bob") == .notReady)
        #expect(gate.state == MigrationCloudState())
        // Once looked (here: nothing to fill from), the store starts as local-only.
        gate.state.emptyStoreRecheck = .init(outcome: .nothingToHydrate, at: .distantPast)
        #expect(await evaluate(gate, defaults) == .start)
        #expect(gate.state.ownership?.state == .provenLocalOnly)
    }

    @Test("A handoff, or rows of its own, means no look; the reason is recorded")
    func noLook() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let handedOff = FakeGate(noAccount)
        #expect(await evaluate(handedOff, defaults, handoff: .present) == .start)
        #expect(handedOff.state.emptyStoreRecheck?.outcome == .handoffExists)
        let used = FakeGate(noAccount)
        #expect(await evaluate(used, defaults, rows: true) == .start)
        #expect(used.state.emptyStoreRecheck?.outcome == .userRowsPresent)
        #expect(used.state.ownership?.state == .provenLocalOnly)
    }

    @Test("Only a store that activated empty for want of an account looks again")
    func otherReasons() async throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        for reason in [MigrationCloudFacts.EmptyReason.oldZoneEmpty, .handoffExists, .oldZoneRetired, .userContinued] {
            let gate = FakeGate(.init(origin: .freshEmpty, emptyReason: reason))
            #expect(await evaluate(gate, defaults) == .start)
            #expect(gate.state.emptyStoreRecheck == nil)
        }
        #expect(MigrationCloudFacts.EmptyReason(.noAccount) == .noAccount)
        #expect(MigrationCloudFacts.EmptyReason(.oldZoneEmpty) == .oldZoneEmpty)
        // A store whose ownership was decided already started once.
        let started = FakeGate(noAccount)
        started.state.ownership = .init(state: .provenLocalOnly, decidedAt: .distantPast)
        #expect(await evaluate(started, defaults) == .start)
        #expect(started.state.emptyStoreRecheck == nil)
    }

    @Test("User rows: any synced row counts, the per-device photo import state does not")
    func userRows() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        #expect(try !MigrationStartCheck.holdsUserRows(adapter))
        let context = ModelContext(container)
        context.insert(HexVisit(h3Index: "861f8d", firstVisited: .distantPast, centerLatitude: 1, centerLongitude: 2))
        try context.save()
        #expect(try MigrationStartCheck.holdsUserRows(adapter))
    }
}

// MARK: - Delete All Data: what sync bookkeeping kept of the wiped data

@MainActor
struct WipedSyncBookkeepingTests {
    private let wipedTrip = SyncRecordNaming.recordName(entity: "trip", id: UUID())
    private let keptHome = SyncRecordNaming.recordName(entity: "home", id: UUID())
    private let values = try! SyncPayloadCodec.encode(["custom_name": .text("Alps")], generation: 2)
    private let tombstone = try! SyncPayloadCodec.encodeTombstone(generation: 2)

    private func kept() -> CloudSyncBookkeeping {
        var bookkeeping = CloudSyncBookkeeping()
        bookkeeping.addDivergences([
            FirstContactDivergence(
                recordName: wipedTrip, entity: "trip", rowID: UUID(), generation: 0,
                columns: ["custom_name": .text("Alps")], replacedAt: .distantPast),
            FirstContactDivergence(
                recordName: keptHome, entity: "home", rowID: UUID(), generation: 0,
                columns: ["name": .text("Flat")], replacedAt: .distantPast, acknowledgedAt: .distantPast),
        ])
        bookkeeping.firstContactDivergences = [wipedTrip]
        bookkeeping.deferred = [
            CloudSyncFetchedRecord(recordName: wipedTrip, systemFields: Data([1]), payload: values),
            CloudSyncFetchedRecord(recordName: keptHome, systemFields: Data([3]), payload: values),
        ]
        bookkeeping.deferredDeletions = [wipedTrip]
        bookkeeping.oversized = [keptHome]
        return bookkeeping
    }

    private func decoded(_ state: SyncPersistedState?) throws -> CloudSyncBookkeeping {
        try JSONDecoder().decode(CloudSyncBookkeeping.self, from: try #require(state?.bookkeeping))
    }

    @Test("A wipe forgets the wiped tables' divergences and held versions, resolves the kept tables' ones, once per wipe")
    func forgets() throws {
        #expect(CloudSyncBookkeeping.wipedEntities
            == Set(SyncRecordNaming.applyOrder).subtracting(["home", "temporary_home", "routine_place"]))
        let first = UUID()
        let wipedAt = Date(timeIntervalSinceReferenceDate: 9)
        var bookkeeping = kept()
        let keptPlace = SyncRecordNaming.recordName(entity: "routine_place", id: UUID())
        let openHome = FirstContactDivergence(
            recordName: SyncRecordNaming.recordName(entity: "home", id: UUID()), entity: "home", rowID: UUID(),
            generation: 0, columns: ["name": .text("Cabin")], replacedAt: .distantPast)
        bookkeeping.addDivergences([openHome])
        bookkeeping.firstContactDivergences = [wipedTrip, keptPlace]
        #expect(bookkeeping.unresolvedDivergences == 4 && bookkeeping.totalDivergences == 5)
        let forgot = bookkeeping.forgetWipedData(first, at: wipedAt)
        #expect(forgot)
        // The trip's divergence and name go; the homes' stay with their
        // values, resolved (the wipe overrode them); the place's name stays
        // as a resolved entry.
        let left = bookkeeping.divergences ?? []
        #expect(left.map(\.recordName) == [keptHome, openHome.recordName, keptPlace])
        #expect(left.map(\.acknowledgedAt) == [.distantPast, wipedAt, wipedAt])
        #expect(left.first?.columns == ["name": .text("Flat")] && left[1].columns == openHome.columns)
        #expect(left.last?.entity == "routine_place" && left.last?.columns == [:])
        #expect(bookkeeping.firstContactDivergences == nil)
        #expect(bookkeeping.unresolvedDivergences == 0 && bookkeeping.totalDivergences == 3)
        // The home's held version and every held deletion stay: they bring back nothing wiped.
        #expect(bookkeeping.deferred.map(\.recordName) == [keptHome])
        #expect(bookkeeping.deferredDeletions == [wipedTrip] && bookkeeping.oversized == [keptHome])
        #expect(bookkeeping.handledWipeID == first)
        // Later, a wiped table's row replaced is no divergence (no row left
        // there is a migrated row); a kept table's still is.
        let laterHome = FirstContactDivergence(
            recordName: SyncRecordNaming.recordName(entity: "home", id: UUID()), entity: "home", rowID: UUID(),
            generation: 0, columns: ["name": .text("Barn")], replacedAt: .distantPast)
        bookkeeping.addDivergences((kept().divergences ?? []) + [laterHome])
        #expect(bookkeeping.divergences?.map(\.recordName) == [keptHome, openHome.recordName, keptPlace, laterHome.recordName])
        #expect(bookkeeping.unresolvedDivergences == 1)
        #expect(CloudSyncBookkeeping.tracksDivergence(of: "home", wipeCommitted: true))
        #expect(!CloudSyncBookkeeping.tracksDivergence(of: "trip", wipeCommitted: true))
        #expect(CloudSyncBookkeeping.tracksDivergence(of: "trip", wipeCommitted: false))
        let handled = bookkeeping
        let again = bookkeeping.forgetWipedData(first)
        #expect(!again && bookkeeping == handled)
        bookkeeping.deferred = kept().deferred
        let next = bookkeeping.forgetWipedData(UUID())
        #expect(next && bookkeeping.deferred.map(\.recordName) == [keptHome])
        // A held deletion of a wiped table stays (no values; its generation
        // must land); one to fetch again stays only to apply as a deletion.
        #expect(SyncPayloadCodec.isTombstone(tombstone) && !SyncPayloadCodec.isTombstone(values))
        #expect(!SyncPayloadCodec.isTombstone(Data([1, 2, 3])))
        let deletion = CloudSyncFetchedRecord(recordName: wipedTrip, systemFields: Data([1]), payload: tombstone)
        #expect(CloudSyncBookkeeping.keptAfterWipe(deletion) == deletion)
        let unreadable = CloudSyncFetchedRecord(
            recordName: wipedTrip, systemFields: Data([1]), payload: values, needsRefetch: true)
        let refetch = CloudSyncBookkeeping.keptAfterWipe(unreadable)
        #expect(refetch?.payload == nil && refetch?.onlyIfTombstone == true && refetch?.needsRefetch == true)
        let home = CloudSyncFetchedRecord(recordName: keptHome, systemFields: Data([3]), payload: values)
        #expect(CloudSyncBookkeeping.keptAfterWipe(home) == home)
        // Bookkeeping written before this field decodes as never having handled a wipe.
        let old = #"{"zoneCreated":true,"initialFetchDone":true,"uploadSweepDone":true,"deferred":[],"deferredDeletions":[],"oversized":[],"awaitingTombstone":[]}"#
        #expect(try JSONDecoder().decode(CloudSyncBookkeeping.self, from: Data(old.utf8)).handledWipeID == nil)
    }

    @Test("Every scope forgets in one pass after a committed wipe only; state and the active scope stay")
    func storeWide() throws {
        let suite = "WP6Wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let bob = SyncScope(userRecordName: "_bob", zoneName: SyncRecordNaming.zoneName)
        let alice = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        let bookkeeping = try JSONEncoder().encode(kept())
        let bobState = SyncPersistedState(engineState: Data([9]), outboxCursor: 4, bookkeeping: bookkeeping)
        let aliceState = SyncPersistedState(engineState: Data([8]), outboxCursor: 6, bookkeeping: bookkeeping)
        try adapter.saveSyncState(bob, bobState)
        try adapter.saveSyncState(alice, aliceState)
        // What alice's metadata keeps: a newer app's trip (values, and its
        // deletion), a trip with a newer build's columns and a home.
        let blockedTrip = SyncRecordNaming.recordName(entity: "trip", id: UUID())
        let blockedDeletion = SyncRecordNaming.recordName(entity: "trip", id: UUID())
        let extrasTrip = SyncRecordNaming.recordName(entity: "trip", id: UUID())
        func meta(_ name: String, unknown: Data? = nil, blocked: Data? = nil) throws -> SyncRecordMetadata {
            let key = try #require(SyncRecordNaming.parse(recordName: name))
            return SyncRecordMetadata(
                recordName: name, entity: key.entity, rowID: key.id, systemFields: Data([7]), unknownPayload: unknown,
                serverGeneration: 2, blockedPayload: blocked, blockedLocalDirty: blocked == nil ? [] : ["custom_name"])
        }
        let extras = Data([5, 5])
        let metadata = [
            try meta(blockedTrip, unknown: extras, blocked: values), try meta(blockedDeletion, blocked: tombstone),
            try meta(extrasTrip, unknown: extras), try meta(keptHome, unknown: extras, blocked: values),
        ]
        try adapter.saveRecordMetadata(alice, upserting: metadata, deleting: [])

        // No wipe, or one that rolled back: nothing is forgotten.
        #expect(try adapter.committedWipeID() == nil)
        #expect(try CloudSyncEngine.forgetWipedData(in: adapter) == 0)
        struct Refused: Error {}
        #expect(!DataWipe.execute(container: container, defaults: defaults, beforeCommit: { throw Refused() }))
        #expect(try adapter.committedWipeID() == nil)
        #expect(try CloudSyncEngine.forgetWipedData(in: adapter) == 0)
        #expect(try adapter.loadSyncState(bob) == bobState && adapter.loadSyncState(alice) == aliceState)
        let names = metadata.map(\.recordName)
        #expect(try adapter.recordMetadata(alice, recordNames: names).count == 4)

        // A batch computed before a wipe commits nothing after it.
        var batch = SyncRemoteBatch()
        batch.deletes = [SyncTombstone(key: SyncRowKey(entity: "trip", id: UUID()), generation: 0)]
        batch.basedOnWipeID = .some(nil)
        try adapter.applyRemoteNow(batch, scope: alice)
        #expect(DataWipe.execute(container: container, defaults: defaults))
        let wipe = try #require(try WipeReceipt.committed(in: container)?.id)
        #expect(try adapter.committedWipeID() == wipe)
        var stale = false
        do { try adapter.applyRemoteNow(batch, scope: alice) } catch SyncStoreError.staleBatch { stale = true }
        #expect(stale)
        batch.basedOnWipeID = .some(wipe)
        try adapter.applyRemoteNow(batch, scope: alice)
        // So is metadata read before it.
        var refusedMetadata = false
        do {
            try adapter.saveRecordMetadata(alice, upserting: metadata, deleting: [], basedOnWipeID: nil)
        } catch SyncStoreError.wipeUnhandled { refusedMetadata = true }
        #expect(refusedMetadata)
        // A trip created since the wipe keeps the newer build's columns.
        let context = ModelContext(container)
        let liveTrip = Trip(startDate: .now)
        context.insert(liveTrip)
        try context.save()
        let liveName = SyncRecordNaming.recordName(entity: "trip", id: liveTrip.id)
        try adapter.saveRecordMetadata(alice, upserting: [try meta(liveName, unknown: extras)], deleting: [])
        #expect(try CloudSyncEngine.forgetWipedData(in: adapter) == 2)
        for (scope, before) in [(bob, bobState), (alice, aliceState)] {
            let state = try adapter.loadSyncState(scope)
            #expect(state?.engineState == before.engineState && state?.outboxCursor == before.outboxCursor)
            let forgotten = try decoded(state)
            #expect(forgotten.divergences?.map(\.recordName) == [keptHome] && forgotten.firstContactDivergences == nil)
            #expect(forgotten.deferred.map(\.recordName) == [keptHome] && forgotten.handledWipeID == wipe)
        }
        let active = try container.database.read { db in
            try db.query("SELECT \"user_record_name\" FROM \"sync_state\" WHERE \"active\" = 1")
        }
        #expect(active.count == 1 && active.first?.first == .text("_alice"))
        // The wiped trips' kept values go; their change tags, a newer app's
        // deletion, the home and the live trip stay.
        let after = try adapter.recordMetadata(alice, recordNames: names + [liveName])
        #expect(after.count == 5 && after.values.allSatisfy { $0.systemFields == Data([7]) })
        #expect(after[blockedTrip]?.blockedPayload == nil && after[blockedTrip]?.unknownPayload == nil)
        #expect(after[blockedTrip]?.blockedLocalDirty == [])
        #expect(after[blockedDeletion]?.blockedPayload == tombstone && after[extrasTrip]?.unknownPayload == nil)
        #expect(after[keptHome]?.blockedPayload == values && after[keptHome]?.unknownPayload == extras)
        #expect(after[liveName]?.unknownPayload == extras)
        #expect(try adapter.blockedRecordMetadata(alice).map(\.recordName).sorted()
            == [blockedDeletion, keptHome].sorted())
        #expect(try CloudSyncEngine.forgetWipedData(in: adapter) == 0)

        // A state from before the wipe is not saved over what it forgot.
        var refused = false
        do { try adapter.saveSyncState(alice, aliceState) } catch SyncStoreError.wipeUnhandled { refused = true }
        let savedHandled = try decoded(adapter.loadSyncState(alice)).handledWipeID
        #expect(refused && savedHandled == wipe)
        var handledState = aliceState
        handledState.handledWipeID = wipe
        try adapter.saveSyncState(alice, handledState)
        // A second wipe is handled again.
        #expect(DataWipe.execute(container: container, defaults: defaults))
        #expect(try CloudSyncEngine.forgetWipedData(in: adapter) == 2)
        #expect(try decoded(adapter.loadSyncState(bob)).handledWipeID == WipeReceipt.committed(in: container)?.id)
    }

    @Test("With sync off the controller forgets in the saved bookkeeping")
    func syncOff() async throws {
        let suite = "WP6WipeOff-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let scope = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        try adapter.saveSyncState(scope, SyncPersistedState(
            engineState: nil, outboxCursor: 0, bookkeeping: try JSONEncoder().encode(kept())))
        let controller = CloudSyncController(defaults: defaults, cloud: CloudMigrationServices(
            accounts: FakeAccounts("_alice"), oldZone: FakeOldZone(), lookup: FakeLookup(),
            handoffs: FakeHandoffStore(), deleteIDs: FakeDeleteIDs()))
        controller.configure(store: adapter, hooks: .init(), migration: nil)
        await controller.forgetWipedData()
        #expect(try decoded(adapter.loadSyncState(scope)).totalDivergences == 3)
        #expect(DataWipe.execute(container: container, defaults: defaults))
        await controller.forgetWipedData()
        let forgotten = try decoded(adapter.loadSyncState(scope))
        #expect(forgotten.totalDivergences == 1 && forgotten.unresolvedDivergences == 0)
        #expect(forgotten.deferred.map(\.recordName) == [keptHome])
    }
}

// MARK: - The engine's batch and commit logic, called directly (no CloudKit)

@MainActor
struct EngineBatchLogicTests {
    @Test("A first fetched version replacing a migrated row is a divergence only while tracked")
    func firstContact() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let trip = Trip(startDate: .distantPast)
        context.insert(trip)
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        let schema = adapter.syncSchema()
        #expect(schema["trip"]?.defaults["custom_name"] != nil)
        let key = SyncRowKey(entity: "trip", id: trip.id)
        let local = try #require(try adapter.rows([key])[key])
        var server = local.columns
        server["custom_name"] = .text("Alps")
        let name = SyncRecordNaming.recordName(entity: "trip", id: trip.id)
        let fetched = CloudSyncFetchedRecord(
            recordName: name, systemFields: Data(), payload: try SyncPayloadCodec.encode(server, generation: local.generation))
        let scope = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        let replacedAt = Date(timeIntervalSinceReferenceDate: 5)
        func batch(tracking: Bool, wiped: Bool = false) throws -> (SyncRemoteBatch, CloudSyncEngine.ApplyEffects) {
            try CloudSyncEngine.makeBatch(.init(
                records: [fetched], deletions: [], scope: scope, outbox: SyncOutbox(cursor: 0), schema: schema,
                tracksDivergence: tracking, wipeCommitted: wiped, now: replacedAt), store: adapter)
        }
        let (tracked, effects) = try batch(tracking: true)
        #expect(tracked.upserts.map(\.row.id) == [trip.id] && tracked.upserts.first?.row.columns["custom_name"] == .text("Alps"))
        #expect(effects.diverged.count == 1 && effects.diverged.first?.columns == local.columns)
        #expect(effects.diverged.first?.replacedAt == replacedAt && effects.acknowledge[name] == 0)
        let (untracked, none) = try batch(tracking: false)
        #expect(untracked.upserts.count == 1 && none.diverged.isEmpty)
        // After a wipe a trip (a wiped table) is no migrated row.
        let (wipedBatch, afterWipe) = try batch(tracking: true, wiped: true)
        #expect(wipedBatch.upserts.count == 1 && afterWipe.diverged.isEmpty)

        // The divergence commits with the batch's state; never once a wipe is handled.
        let bookkeeping = CloudSyncBookkeeping()
        let state = CloudSyncEngine.persistedState(
            engineState: nil, outbox: SyncOutbox(cursor: 3), bookkeeping: bookkeeping, addingDivergences: effects.diverged)
        let saved = try JSONDecoder().decode(CloudSyncBookkeeping.self, from: try #require(state.bookkeeping))
        #expect(saved.divergences == effects.diverged && state.handledWipeID == nil)
        var handled = bookkeeping
        handled.handledWipeID = UUID()
        let after = CloudSyncEngine.persistedState(
            engineState: nil, outbox: SyncOutbox(cursor: 3), bookkeeping: handled, addingDivergences: effects.diverged)
        let none2 = try JSONDecoder().decode(CloudSyncBookkeeping.self, from: try #require(after.bookkeeping))
        #expect(none2.divergences == nil && after.handledWipeID == handled.handledWipeID)
    }

    @Test("A zone reset keeps divergences and the handled wipe; a wipe is handled store first")
    func resetAndWipe() throws {
        var bookkeeping = CloudSyncBookkeeping()
        bookkeeping.zoneCreated = true
        bookkeeping.uploadSweepDone = true
        let divergence = FirstContactDivergence(
            recordName: "trip.A", entity: "trip", rowID: UUID(), generation: 0,
            columns: ["custom_name": .text("Alps")], replacedAt: .distantPast)
        bookkeeping.addDivergences([divergence])
        bookkeeping.firstContactDivergences = ["trip.B"]
        let reset = bookkeeping.afterZoneReset(resendingTombstones: true)
        #expect(!reset.zoneCreated && !reset.uploadSweepDone && reset.sweepResendsTombstones == true)
        #expect(reset.divergences == [divergence] && reset.firstContactDivergences == ["trip.B"])
        #expect(bookkeeping.afterZoneReset(resendingTombstones: false).sweepResendsTombstones == nil)

        let suite = "WP6Reset-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let scope = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        try adapter.saveSyncState(scope, CloudSyncEngine.persistedState(
            engineState: nil, outbox: SyncOutbox(cursor: 0), bookkeeping: bookkeeping))
        #expect(DataWipe.execute(container: container, defaults: defaults))
        let wipe = try #require(try adapter.committedWipeID())
        var running = bookkeeping
        let hadDivergences = try CloudSyncEngine.forgetWipe(wipe, store: adapter, bookkeeping: &running)
        #expect(hadDivergences && running.totalDivergences == 0 && running.handledWipeID == wipe)
        let saved = try JSONDecoder().decode(
            CloudSyncBookkeeping.self, from: try #require(try adapter.loadSyncState(scope)?.bookkeeping))
        #expect(saved.totalDivergences == 0 && saved.handledWipeID == wipe)
        #expect(running.afterZoneReset(resendingTombstones: true).handledWipeID == wipe)
    }
}

// MARK: - Final review, round 1

struct WipeKeptTablesTests {
    @Test("After a wipe a kept table's migrated row replaced on first contact is still a divergence, across a restart")
    func keptTableStillDiverges() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let home = Home(label: "Lakeside Flat", latitude: 10.5, longitude: 20.5, startedAt: .distantPast)
        context.insert(home)
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        let schema = adapter.syncSchema()
        let key = SyncRowKey(entity: "home", id: home.id)
        let local = try #require(try adapter.rows([key])[key])
        var server = local.columns
        server["label"] = .text("Hilltop Flat")
        let fetched = CloudSyncFetchedRecord(
            recordName: SyncRecordNaming.recordName(entity: "home", id: home.id), systemFields: Data(),
            payload: try SyncPayloadCodec.encode(server, generation: local.generation))
        let scope = SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName)
        // A restarted engine reads the committed wipe as `wipeCommitted`.
        let (_, effects) = try CloudSyncEngine.makeBatch(.init(
            records: [fetched], deletions: [], scope: scope, outbox: SyncOutbox(cursor: 0), schema: schema,
            tracksDivergence: true, wipeCommitted: true), store: adapter)
        #expect(effects.diverged.map(\.entity) == ["home"])
        var handled = CloudSyncBookkeeping()
        handled.handledWipeID = UUID()
        let state = CloudSyncEngine.persistedState(
            engineState: nil, outbox: SyncOutbox(cursor: 0), bookkeeping: handled, addingDivergences: effects.diverged)
        let saved = try JSONDecoder().decode(CloudSyncBookkeeping.self, from: try #require(state.bookkeeping))
        #expect(saved.unresolvedDivergences == 1)
    }
}

struct WipedHandoffTests {
    private let owner = AccountOwnership.Record(state: .sampledMatch, accountRecordName: "_alice", decidedAt: .distantPast)

    private var wiped: MigrationHandoff.Readiness {
        var readiness = ready
        readiness.wipeCommitted = true
        return readiness
    }

    @Test("After a wipe the handoff needs only the kept tables' proof: it waits for the upload and checks their versions")
    func wipeWritesWithKeptProof() async throws {
        // The run's evidence file is gone (the wipe retired it).
        let facts = MigrationCloudFacts(
            origin: .legacyStore, runID: "RUN1", runDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID())"),
            evidence: .records(count: 3))
        let zone = FakeOldZone(records: ["t1": "a", "t2": "b"])
        zone.put("h1", tag: "h", type: "CD_Home")
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs(),
            now: { Date(timeIntervalSinceReferenceDate: 5) })
        let homeSeen = MigrationCloudState.KeptTableProof(evidence: [evidence("h1", tag: "h", type: "CD_Home")])
        func run(
            _ readiness: MigrationHandoff.Readiness, kept: MigrationCloudState.KeptTableProof?
        ) async -> MigrationHandoffEvaluator.Outcome {
            await evaluator.evaluate(
                facts: facts, ownership: owner, account: "_alice", keptProof: kept, readiness: { readiness },
                tombstones: { _ in LegacyDeleteTombstones() })
        }
        // Without a wipe the missing proof waits, as before.
        let unproven = await run(ready, kept: homeSeen)
        #expect(unproven == .waiting(.evidenceUnreadable))
        // Not uploaded yet: nothing is read or written.
        var pending = wiped
        pending.pendingChanges = 1
        let notUploaded = await run(pending, kept: homeSeen)
        #expect(notUploaded == .waiting(.notUploaded))
        // No kept proof saved before the wipe: the home in the old zone is unproven.
        let noProof = await run(wiped, kept: nil)
        #expect(noProof == .gap(.init(missing: 1)))
        // Another device's newer version of the home never reached this one.
        let older = MigrationCloudState.KeptTableProof(evidence: [evidence("h1", tag: "h0", type: "CD_Home")])
        let newer = await run(wiped, kept: older)
        #expect(newer == .gap(.init(tagDiffers: 1)))
        #expect(store.saved.isEmpty)
        // An unresolved divergence of a kept table holds it back too.
        var diverged = wiped
        diverged.divergedOnFirstContact = 1
        let divergedOutcome = await run(diverged, kept: homeSeen)
        #expect(divergedOutcome == .gap(.init(diverged: 1)))
        // The home's version is the one migrated: the marker goes; the wiped trips do not count.
        let wrote = await run(wiped, kept: homeSeen)
        #expect(wrote == .wrote(at: Date(timeIntervalSinceReferenceDate: 5)))
        let saved = try #require(store.saved.first)
        #expect(saved.map(\.recordID.recordName) == ["handoff-RUN1", "handoff"])
        #expect(saved.first?[MigrationHandoff.Field.coveredOldZoneRecords] as? Int == 1)
        // A hydrated store's kept capture proves the same way.
        let hydrated = await run(wiped, kept: .init(capture: ["h1": OldZoneRecordStamp(recordType: "CD_Home", changeTag: "h")]))
        #expect(hydrated == .wrote(at: Date(timeIntervalSinceReferenceDate: 5)))
    }

    @Test("After a wipe a kept table's unsent legacy delete must be uploaded before the marker")
    func wipeSettlesKeptDeletes() async throws {
        let facts = MigrationCloudFacts(
            origin: .legacyStore, runID: "RUN1", runDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID())"),
            evidence: .records(count: 1))
        let homeID = UUID()
        let zone = FakeOldZone()
        zone.put("h1", tag: "h", type: "CD_Home")
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store,
            deleteIDs: FakeDeleteIDs(ids: ["h1": .id(homeID, changeTag: "h")]))
        let kept = MigrationCloudState.KeptTableProof(evidence: [
            evidence("h1", tag: "h", type: "CD_Home", rowExists: false, needsCloudDelete: true),
        ])
        let pending = FakeTombstones(LegacyDeleteTombstones(pending: 1))
        let wiped = wiped
        let waiting = await evaluator.evaluate(
            facts: facts, ownership: owner, account: "_alice", keptProof: kept, readiness: { wiped },
            tombstones: { keys in pending.write(keys) })
        #expect(waiting == .waiting(.deletesNotUploaded))
        #expect(pending.asked == [[SyncRowKey(entity: "home", id: homeID)]])
        #expect(store.saved.isEmpty)
        let done = FakeTombstones(LegacyDeleteTombstones(acknowledged: 1))
        let wrote = await evaluator.evaluate(
            facts: facts, ownership: owner, account: "_alice", keptProof: kept, readiness: { wiped },
            tombstones: { keys in done.write(keys) })
        if case .wrote = wrote {} else { Issue.record("expected a handoff, got \(wrote)") }
    }

    @Test("After a wipe a record type the released app never wrote still withholds the marker, wiped tables aside or not")
    func wipeCountsUnknownTypes() async throws {
        let facts = MigrationCloudFacts(
            origin: .legacyStore, runID: "RUN1", runDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID())"),
            evidence: .records(count: 1))
        let zone = FakeOldZone()
        zone.put("h1", tag: "h", type: "CD_Home")
        zone.put("f1", tag: "f", type: "CD_FutureThing")
        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs())
        let wiped = wiped
        let outcome = await evaluator.evaluate(
            facts: facts, ownership: owner, account: "_alice",
            keptProof: .init(evidence: [evidence("h1", tag: "h", type: "CD_Home")]), readiness: { wiped },
            tombstones: { _ in LegacyDeleteTombstones() })
        #expect(outcome == .gap(.init(unknownType: 1)))
        #expect(store.saved.isEmpty)
    }

    @Test("The start's legacy-delete tombstones are acknowledged before any marker, whatever the old zone lists")
    func standingDeletesHoldTheMarker() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeEvidence([evidence("t1", tag: "a")], in: directory)
        let facts = MigrationCloudFacts(
            origin: .legacyStore, runID: "RUN1", runDirectory: directory, evidence: .records(count: 1))
        let zone = FakeOldZone(records: ["t1": "a"])
        let standing = [SyncRowKey(entity: "trip", id: UUID())]
        let ready = ready
        let wiped = wiped
        for readiness in [ready, wiped] {
            let store = FakeHandoffStore()
            let evaluator = MigrationHandoffEvaluator(
                accounts: FakeAccounts("_alice"), oldZone: zone, store: store, deleteIDs: FakeDeleteIDs())
            let pending = FakeTombstones(LegacyDeleteTombstones(pending: 1))
            let waiting = await evaluator.evaluate(
                facts: facts, ownership: owner, account: "_alice", keptProof: .init(evidence: []), standing: standing,
                readiness: { readiness }, tombstones: { keys in pending.write(keys) })
            #expect(waiting == .waiting(.deletesNotUploaded))
            #expect(pending.asked == [standing])
            #expect(store.saved.isEmpty)
            let done = FakeTombstones(LegacyDeleteTombstones(acknowledged: 1))
            let wrote = await evaluator.evaluate(
                facts: facts, ownership: owner, account: "_alice", keptProof: .init(evidence: []), standing: standing,
                readiness: { readiness }, tombstones: { keys in done.write(keys) })
            if case .wrote = wrote {} else { Issue.record("expected a handoff, got \(wrote)") }
        }
    }

    @Test("Only the tables a wipe keeps go into the kept proof")
    func keptProof() {
        let proof = MigrationHandoff.keptProof(from: .evidence([
            evidence("t1", tag: "a"), evidence("h1", tag: "h", type: "CD_Home"),
            evidence("p1", tag: "p", type: "CD_RoutinePlace"),
        ]))
        #expect(proof.evidence?.map(\.recordName) == ["h1", "p1"] && proof.capture == nil)
        let snapshot = OldZoneSnapshot(
            accountRecordName: "_alice", zoneExists: true,
            records: ["t1": .init(recordType: "CD_Trip", changeTag: "a"), "h1": .init(recordType: "CD_Home", changeTag: "h")],
            token: nil, capturedAt: .distantPast)
        #expect(MigrationHandoff.keptProof(from: .hydration(snapshot)).capture.map { Array($0.keys) } == ["h1"])
    }

    @Test("A lost marker is repaired only for the account whose handoff is done, and only the loss a save saw")
    func markerRepair() async {
        var state = MigrationCloudState(handoff: .done(at: .distantPast), handoffAccount: "_alice")
        #expect(MigrationHandoff.markerLost(state, account: "_bob") == nil)
        #expect(MigrationHandoff.markerLost(MigrationCloudState(handoff: .pending), account: "_alice") == nil)
        state = MigrationHandoff.markerLost(state, account: "_alice") ?? state
        let first = state.markerRepair
        #expect(first == .init(account: "_alice", generation: 1))
        // Lost again while the first save was in flight.
        state = MigrationHandoff.markerLost(state, account: "_alice") ?? state
        #expect(state.markerRepair?.generation == 2)
        #expect(MigrationHandoff.markerRepaired(state, first!) == nil)
        #expect(MigrationHandoff.markerRepaired(state, state.markerRepair!)?.markerRepair == nil)
        // A handoff done before `handoffAccount` was recorded: the ownership's account.
        let older = MigrationCloudState(
            ownership: owner, handoff: .done(at: .distantPast))
        #expect(older.doneHandoffAccount == "_alice")

        let store = FakeHandoffStore()
        let evaluator = MigrationHandoffEvaluator(
            accounts: FakeAccounts("_alice"), oldZone: FakeOldZone(), store: store, deleteIDs: FakeDeleteIDs())
        store.failSave = true
        #expect(await !evaluator.resaveMarker(rowCount: 3, completedAt: .distantPast, runID: "RUN1"))
        store.failSave = false
        #expect(await evaluator.resaveMarker(rowCount: 3, completedAt: .distantPast, runID: "RUN1"))
        #expect(store.saved.last?.map(\.recordID.recordName) == ["handoff-RUN1", "handoff"])
    }
}

struct LegacyDeleteIntentTests {
    private let owner = AccountOwnership.Record(state: .sampledMatch, accountRecordName: "_alice", decidedAt: .distantPast)

    @Test("Unsent legacy deletes become tombstones before the first fetch; a migrated twin keeps its row")
    func establishes() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let twin = Trip(startDate: .distantPast)
        context.insert(twin)
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        let deleted = UUID()
        let changed = UUID()
        let records = [
            evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true),
            evidence("d2", tag: "t2", rowExists: false, needsCloudDelete: true),
            evidence("d3", tag: "t3", rowExists: false, needsCloudDelete: true),
            evidence("d4", tag: "t4", rowExists: false, needsCloudDelete: true),
            // Not deletes to stand for: a live row, a sent delete.
            evidence("r1", tag: "t5"),
            evidence("s1", tag: "t6", rowExists: false),
        ]
        let ids: [String: LegacyRecordID] = [
            "d1": .id(deleted, changeTag: "t1"), "d2": .id(twin.id, changeTag: "t2"),
            "d3": .id(changed, changeTag: "other"), "d4": .gone,
        ]
        let seq = try adapter.latestChangeSeq()
        let outcome = await LegacyDeleteIntent.establish(
            records, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: FakeDeleteIDs(ids: ids),
            store: adapter, now: .distantPast)
        let keys = [SyncRowKey(entity: "trip", id: deleted), SyncRowKey(entity: "trip", id: twin.id),
                    SyncRowKey(entity: "trip", id: changed)]
        #expect(outcome == .established(.init(
            account: "_alice", at: .distantPast, tombstoned: 1, keptTwins: 1, deferred: 2, standing: [keys[0]])))
        #expect(try adapter.tombstones(keys) == [keys[0]: 0])
        #expect(try adapter.rows([keys[1]]).count == 1)
        // Written as a remote change: nothing is queued to send by itself.
        #expect(try adapter.localChanges(after: seq, limit: 100).changes.isEmpty)

        // A failed read or another account waits; nothing is written.
        let failing = await LegacyDeleteIntent.establish(
            records, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: FakeDeleteIDs(), store: adapter)
        if case .retryLater = failing {} else { Issue.record("expected a retry, got \(failing)") }
        let other = await LegacyDeleteIntent.establish(
            records, account: "_alice", accounts: FakeAccounts("_bob"), deleteIDs: FakeDeleteIDs(ids: ids), store: adapter)
        #expect(other == .retryLater("accountMismatch"))
    }

    @Test("A wipe committed while the ids are read: every table's delete still stands (a delete intent agrees with the wipe)")
    func wipeDuringTheLookup() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let suite = "LegacyDeleteIntent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let trip = UUID()
        let home = UUID()
        let records = [
            evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true),
            evidence("d2", tag: "t2", type: "CD_Home", rowExists: false, needsCloudDelete: true),
        ]
        let resolver = InterleavedDeleteIDs(ids: ["d1": .id(trip, changeTag: "t1"), "d2": .id(home, changeTag: "t2")]) {
            await MainActor.run {
                _ = DataWipe.execute(container: container, defaults: UserDefaults(suiteName: suite)!, sideEffects: .isolated)
            }
        }
        #expect(try adapter.committedWipeID() == nil)
        let outcome = await LegacyDeleteIntent.establish(
            records, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: resolver, store: adapter,
            now: .distantPast)
        #expect(try adapter.committedWipeID() != nil)
        let tripKey = SyncRowKey(entity: "trip", id: trip)
        let homeKey = SyncRowKey(entity: "home", id: home)
        #expect(outcome == .established(.init(
            account: "_alice", at: .distantPast, tombstoned: 2, keptTwins: 0, deferred: 0, standing: [tripKey, homeKey])))
        #expect(try adapter.tombstones([tripKey, homeKey]) == [tripKey: 0, homeKey: 0])
    }

    @Test("The run's deletes can't be read: nothing starts (fail closed) unless a wipe's retirement kept them all; the kept tables' part alone never stands")
    @MainActor
    func unreadableEvidenceFailsClosed() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let suite = "LegacyDeleteIntent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let trip = UUID()
        let home = UUID()
        let deletes = [
            evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true),
            evidence("d2", tag: "t2", type: "CD_Home", rowExists: false, needsCloudDelete: true),
        ]
        let ids = FakeDeleteIDs(ids: ["d1": .id(trip, changeTag: "t1"), "d2": .id(home, changeTag: "t2")])
        // The evidence file is there and can't be read (as before the first unlock).
        try makeUnreadableEvidence(in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 2)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        func run() async -> LegacyDeleteIntent.Outcome {
            await LegacyDeleteIntent.establishIfDue(
                gate: gate, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: ids, store: adapter)
        }
        let unreadable = await run()
        #expect(unreadable == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
        // Only the kept tables' part, no wipe: it never stands for every delete.
        gate.state.keptTableProof = .init(evidence: [deletes[1]])
        let keptOnly = await run()
        #expect(keptOnly == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
        #expect(gate.state.legacyDeletes == nil)
        #expect(try adapter.tombstones([SyncRowKey(entity: "home", id: home)]).isEmpty)

        // The retirement's copy of every table's deletes stands for them all.
        gate.state.pendingLegacyDeletes = LegacyDeleteIntent.retained(deletes)
        let kept = await run()
        let tripKey = SyncRowKey(entity: "trip", id: trip)
        let homeKey = SyncRowKey(entity: "home", id: home)
        if case .established(let done) = kept {
            #expect(done.tombstoned == 2 && done.standing == [tripKey, homeKey])
        } else {
            Issue.record("expected the deletes, got \(kept)")
        }
        #expect(gate.state.legacyDeletes?.standing == [tripKey, homeKey])
        #expect(try adapter.tombstones([tripKey, homeKey]) == [tripKey: 0, homeKey: 0])
    }

    @Test("Only the kept tables' part, even after a wipe: it never stands for the wiped tables' deletes, so nothing starts")
    @MainActor
    func keptTablesPartAloneWaits() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let suite = "LegacyDeleteIntent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let delete = evidence("d2", tag: "t2", type: "CD_Home", rowExists: false, needsCloudDelete: true)
        try makeUnreadableEvidence(in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: [delete]))
        _ = DataWipe.execute(container: container, defaults: defaults, sideEffects: .isolated)
        let outcome = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_alice", accounts: FakeAccounts("_alice"),
            deleteIDs: FakeDeleteIDs(ids: ["d2": .id(UUID(), changeTag: "t2")]), store: adapter)
        #expect(outcome == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
    }

    @Test("A file read whole that fails to decode at two launches makes the deletes unknowable; a passing read error never counts, and the same launch never counts twice")
    @MainActor
    func corruptEvidenceAtTwoLaunches() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: OldZoneEvidenceRecord.fileName)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        func run(_ launch: UUID, account: String = "_alice") async -> LegacyDeleteIntent.Outcome {
            await LegacyDeleteIntent.establishIfDue(
                gate: gate, account: account, accounts: FakeAccounts(account), deleteIDs: FakeDeleteIDs(), store: adapter,
                launch: launch)
        }
        let corrupt = Data("{\"recordName\": tru".utf8)
        let digest = MigrationCloudState.LegacyDeletesUnknown.digest(corrupt)
        // Launch 1: a passing read error. It waits and records nothing.
        try makeUnreadableEvidence(in: directory)
        let first = UUID()
        #expect(await run(first) == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
        #expect(gate.state.evidenceDecodeFailure == nil)
        // Launch 2: readable now, and corrupt. Seen once: it waits.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path(percentEncoded: false))
        try corrupt.write(to: file)
        let second = UUID()
        #expect(await run(second) == .retryLater(LegacyDeleteIntent.evidenceCorrupt))
        #expect(gate.state.evidenceDecodeFailure == .init(launch: second, fileSize: corrupt.count, sha256: digest))
        // The same launch again never counts twice.
        #expect(await run(second) == .retryLater(LegacyDeleteIntent.evidenceCorrupt))
        #expect(gate.state.legacyDeletesUnknown == nil)
        // Launch 3: the same failure. Unknowable: recorded, and sync goes on.
        let third = await run(UUID())
        let unknown = try #require(gate.state.legacyDeletesUnknown)
        #expect(third == .unknown(unknown))
        #expect(unknown.reason == .evidenceCorrupt && unknown.fileSize == corrupt.count && unknown.sha256 == digest)
        #expect(gate.state.legacyDeletes == nil)
        // Any account, any later start: never asked again, never cleared.
        #expect(await run(UUID(), account: "_bob") == .unknown(unknown))
        gate.state.ownership = nil
        #expect(await run(UUID()) == .unknown(unknown))
        #expect(gate.state.legacyDeletesUnknown == unknown)
        // Readable again (a restored file): the evidence is used.
        try writeEvidence([evidence("r1", tag: "t1")], in: directory)
        let readable = await run(UUID())
        if case .established = readable {} else { Issue.record("expected the evidence to be used, got \(readable)") }
        #expect(gate.state.legacyDeletesUnknown == unknown)
    }

    @Test("A different corrupt file at the next launch starts the count again; an evidence file gone while state.json reads waits (possibly passing)")
    @MainActor
    func changedCorruptionAndGoneEvidence() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: OldZoneEvidenceRecord.fileName)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        func run(_ launch: UUID) async -> LegacyDeleteIntent.Outcome {
            await LegacyDeleteIntent.establishIfDue(
                gate: gate, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: FakeDeleteIDs(), store: adapter,
                launch: launch)
        }
        try Data("not evidence".utf8).write(to: file)
        #expect(await run(UUID()) == .retryLater(LegacyDeleteIntent.evidenceCorrupt))
        // Still being written, say: other bytes at the next launch.
        try Data("not evidence either".utf8).write(to: file)
        #expect(await run(UUID()) == .retryLater(LegacyDeleteIntent.evidenceCorrupt))
        #expect(gate.state.legacyDeletesUnknown == nil)

        try FileManager.default.removeItem(at: file)
        #expect(await run(UUID()) == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
        #expect(await run(UUID()) == .retryLater(LegacyDeleteIntent.evidenceUnreadable))
        #expect(gate.state.legacyDeletesUnknown == nil)
        // A copy a wipe's retirement kept is always used instead.
        gate.state.pendingLegacyDeletes = []
        let kept = await run(UUID())
        if case .established = kept {} else { Issue.record("expected the kept copy to be used, got \(kept)") }
    }

    @Test("Unknowable deletes never skip this account's journalled intents: they are replayed before sync goes on, and stay owed as standing tombstones")
    @MainActor
    func unknownReplaysTheJournal() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not evidence".utf8).write(to: directory.appending(path: OldZoneEvidenceRecord.fileName))
        let key = SyncRowKey(entity: "trip", id: UUID())
        let unknown = MigrationCloudState.LegacyDeletesUnknown(reason: .evidenceCorrupt, at: .distantPast)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        gate.state.legacyDeletesUnknown = unknown
        // Journalled, then a crash before the tombstone committed.
        gate.state.legacyDeleteJournal = ["_alice": [key]]
        let outcome = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: FakeDeleteIDs(), store: adapter)
        #expect(outcome == .unknown(unknown))
        #expect(try adapter.tombstones([key]) == [key: 0])
        #expect(gate.state.legacyDeleteJournal == ["_alice": [key]])
        #expect(CloudSyncController.standing(gate.state, account: "_alice") == [key])
        #expect(CloudSyncController.standing(gate.state, account: "_bob").isEmpty)
    }

    @Test("A crash after the tombstones were written, before they were recorded: they stand on the next start, even once their records left the old zone")
    @MainActor
    func journalledTombstonesStand() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let trip = UUID()
        let tripKey = SyncRowKey(entity: "trip", id: trip)
        let deletes = [evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true)]
        try writeEvidence(deletes, in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        // The first attempt journals and writes the tombstone, then its
        // record can't be saved (a crash would do the same).
        let resolved = FakeDeleteIDs(ids: ["d1": .id(trip, changeTag: "t1")])
        _ = await LegacyDeleteIntent.establish(
            deletes, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: resolved, store: adapter,
            journal: { keys in gate.state.legacyDeleteJournal = ["_alice": keys] })
        #expect(gate.state.legacyDeleteJournal == ["_alice": [tripKey]])
        #expect(gate.state.legacyDeletes == nil)
        #expect(try adapter.tombstones([tripKey]) == [tripKey: 0])
        // Another account's start before Alice's comes back keeps her journal.
        let bob = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_bob", accounts: FakeAccounts("_bob"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .gone]), store: adapter)
        if case .established = bob {} else { Issue.record("expected Bob's start, got \(bob)") }
        #expect(gate.state.legacyDeletes?.account == "_bob")
        #expect(gate.state.legacyDeleteJournal == ["_alice": [tripKey]])

        // The record left the old zone meanwhile: resolved, it is gone.
        let outcome = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_alice", accounts: FakeAccounts("_alice"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .gone]), store: adapter)
        if case .established(let done) = outcome {
            #expect(done.deferred == 1 && done.standing == [tripKey])
        } else {
            Issue.record("expected the deletes, got \(outcome)")
        }
        #expect(gate.state.legacyDeletes?.standing == [tripKey])
        #expect(gate.state.legacyDeleteJournal == nil)

        // Bob's start again: Alice's recorded standing tombstones go back to
        // the journal, and her next start stands for them once more.
        _ = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_bob", accounts: FakeAccounts("_bob"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .gone]), store: adapter)
        #expect(gate.state.legacyDeletes?.account == "_bob")
        #expect(gate.state.legacyDeleteJournal == ["_alice": [tripKey]])
        _ = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_alice", accounts: FakeAccounts("_alice"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .gone]), store: adapter)
        #expect(gate.state.legacyDeletes?.standing == [tripKey])
    }

    @Test("A crash between journalling the intents and writing their tombstones: the next start writes them, even once their records left the old zone; a higher generation and a restored row stay")
    @MainActor
    func journalledIntentsReplayAfterACrash() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let restored = Trip(startDate: .distantPast)
        context.insert(restored)
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let deleted = SyncRowKey(entity: "trip", id: UUID())
        let later = SyncRowKey(entity: "trip", id: UUID())
        let twin = SyncRowKey(entity: "trip", id: restored.id)
        let deletes = [evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true)]
        try writeEvidence(deletes, in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        // The journal is saved, then the process dies before the tombstone
        // write (the throw stands for the crash: nothing after it runs).
        struct Crash: Error {}
        let crashed = await LegacyDeleteIntent.establish(
            deletes, account: "_alice", accounts: FakeAccounts("_alice"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .id(deleted.id, changeTag: "t1")]), store: adapter,
            journal: { _ in
                gate.state.legacyDeleteJournal = ["_alice": [deleted, later, twin]]
                throw Crash()
            })
        #expect(crashed == .retryLater("journal"))
        #expect(try adapter.tombstones([deleted]).isEmpty)
        // Another path deleted `later` at a higher generation meanwhile.
        var newer = SyncRemoteBatch()
        newer.deletes = [SyncTombstone(key: later, generation: 3)]
        try await adapter.applyRemote(newer, scope: SyncScope(userRecordName: "_alice", zoneName: SyncRecordNaming.zoneName))

        // The record left the old zone: resolved, it is gone.
        let outcome = await LegacyDeleteIntent.establishIfDue(
            gate: gate, account: "_alice", accounts: FakeAccounts("_alice"),
            deleteIDs: FakeDeleteIDs(ids: ["d1": .gone]), store: adapter)
        if case .established(let done) = outcome {
            #expect(done.standing == [deleted, later])
        } else {
            Issue.record("expected the deletes, got \(outcome)")
        }
        #expect(try adapter.tombstones([deleted, later, twin]) == [deleted: 0, later: 3])
        #expect(try adapter.rows([twin]).count == 1)
        #expect(gate.state.legacyDeletes?.standing == [deleted, later])
        #expect(gate.state.legacyDeleteJournal == nil)
    }

    @Test("The tombstone write fails (a full disk): the journal stays until a later start writes them, even once the records left the old zone")
    @MainActor
    func journalledIntentsReplayAfterAFailedWrite() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let adapter = StoreSyncAdapter(container: container)
        let full = FullDiskStore(adapter)
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let deleted = SyncRowKey(entity: "trip", id: UUID())
        try writeEvidence([evidence("d1", tag: "t1", rowExists: false, needsCloudDelete: true)], in: directory)
        let gate = FakeGate(.init(origin: .legacyStore, runID: "R", runDirectory: directory, evidence: .records(count: 1)))
        gate.state = MigrationCloudState(ownership: owner, handoff: .pending, keptTableProof: .init(evidence: []))
        func run(_ ids: [String: LegacyRecordID]) async -> LegacyDeleteIntent.Outcome {
            await LegacyDeleteIntent.establishIfDue(
                gate: gate, account: "_alice", accounts: FakeAccounts("_alice"), deleteIDs: FakeDeleteIDs(ids: ids),
                store: full)
        }
        let failed = await run(["d1": .id(deleted.id, changeTag: "t1")])
        if case .retryLater = failed {} else { Issue.record("expected a retry, got \(failed)") }
        #expect(gate.state.legacyDeleteJournal == ["_alice": [deleted]])
        #expect(gate.state.legacyDeletes == nil)
        #expect(try adapter.tombstones([deleted]).isEmpty)
        // Still full at the next start, its record gone: the replay fails, nothing is recorded.
        let stillFull = await run(["d1": .gone])
        if case .retryLater = stillFull {} else { Issue.record("expected a retry, got \(stillFull)") }
        #expect(gate.state.legacyDeleteJournal == ["_alice": [deleted]])
        #expect(gate.state.legacyDeletes == nil)

        full.isFull = false
        let outcome = await run(["d1": .gone])
        if case .established(let done) = outcome {
            #expect(done.deferred == 1 && done.standing == [deleted])
        } else {
            Issue.record("expected the deletes, got \(outcome)")
        }
        #expect(try adapter.tombstones([deleted]) == [deleted: 0])
        #expect(gate.state.legacyDeleteJournal == nil)
    }

    @Test("What a retirement keeps of the deletes: record name, type and change tag, every table's")
    func retained() {
        let records = [
            evidence("d1", tag: "t1", pk: 7, rowExists: false, needsCloudDelete: true),
            evidence("d2", tag: "t2", type: "CD_Home", pk: 8, rowExists: false, needsCloudDelete: true),
            evidence("r1", tag: "t3"),
            evidence("s1", tag: "t4", rowExists: false),
        ]
        let kept = LegacyDeleteIntent.retained(records)
        #expect(kept.map(\.recordName) == ["d1", "d2"])
        #expect(kept.map(\.recordType) == ["CD_Trip", "CD_Home"])
        #expect(kept.allSatisfy { $0.pk == 0 && $0.entity.isEmpty })
        #expect(LegacyDeleteIntent.pending(kept).map(\.record.recordName) == ["d1", "d2"])
    }

    @Test("Due once per account for a legacy store with evidence records, before the handoff, whatever the ownership")
    func due() {
        let facts = MigrationCloudFacts(origin: .legacyStore, runID: "RUN1", evidence: .records(count: 1))
        var state = MigrationCloudState(ownership: owner, handoff: .pending)
        #expect(LegacyDeleteIntent.isDue(facts: facts, state: state, account: "_alice"))
        // A start the user confirmed (an ownership no handoff follows) still stands for them.
        state.ownership?.state = .sampledNoMatch
        #expect(LegacyDeleteIntent.isDue(facts: facts, state: state, account: "_alice"))
        state.handoff = .done(at: .distantPast)
        #expect(!LegacyDeleteIntent.isDue(facts: facts, state: state, account: "_alice"))
        state.handoff = .pending
        state.legacyDeletes = .init(account: "_alice", at: .distantPast, tombstoned: 0, keptTwins: 0, deferred: 0)
        #expect(!LegacyDeleteIntent.isDue(facts: facts, state: state, account: "_alice"))
        #expect(LegacyDeleteIntent.isDue(facts: facts, state: state, account: "_bob"))
        let hydrated = MigrationCloudFacts(origin: .hydration, runID: "RUN1")
        #expect(!LegacyDeleteIntent.isDue(facts: hydrated, state: MigrationCloudState(ownership: owner), account: "_alice"))
    }
}
