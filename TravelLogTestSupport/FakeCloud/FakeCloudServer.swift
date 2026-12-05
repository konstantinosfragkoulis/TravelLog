//
//  FakeCloudServer.swift
//  TravelLogTestSupport
//
//  One iCloud container for several simulated devices: per account, the
//  new zone (the update's records, tombstones as payload records, the
//  migration handoff records) and the old app's mirror zone (record names,
//  change tags, row ids and the rows' content for hydration). Change feeds
//  with tokens, version-checked saves (serverRecordChanged, unknownItem),
//  and an upload log so a test can say exactly what each device sent.
//  Every device reaches it through its own `FakeCloudServices`, which reads
//  the device's signed-in account at each call and carries the device's
//  injected failures.
//

import CloudKit
import Foundation
@testable import TravelLog

nonisolated final class FakeCloudServer: @unchecked Sendable {

    // MARK: Records

    struct NewRecord: Sendable, Equatable {
        var name: String
        var recordType: String
        var payload: Data
        var tag: String
        var seq: Int64
        var savedBy: String
    }

    struct OldRecord: Sendable, Equatable {
        var name: String
        var content: LegacyRowContent
        var tag: String
        var seq: Int64
        var modifiedAt: Date
        /// A record whose type the released app never wrote (the content is a placeholder).
        var recordTypeOverride: String?
        var recordType: String { recordTypeOverride ?? content.recordType }
    }

    struct Upload: Sendable, Equatable {
        var device: String
        var account: String
        var recordName: String
        var isTombstone: Bool
    }

    private final class Zones {
        var newRecords: [String: NewRecord] = [:]
        var newSeq: Int64 = 0
        var handoffs: [String: NewRecord] = [:]
        var oldExists = false
        var oldRecords: [String: OldRecord] = [:]
        var oldDeletions: [(name: String, type: String, seq: Int64)] = []
        var oldSeq: Int64 = 0
        /// Tokens below this seq are expired (`tokenExpired`).
        var oldTokenFloor: Int64 = 0
    }

    private let lock = NSLock()
    private var zones: [String: Zones] = [:]
    private var tagCounter = 0
    private var _uploads: [Upload] = []
    private var _conflicts: [Upload] = []
    private var _deliveries: [Delivery] = []
    private var _unreadable: Set<String> = []
    private var _handoffWrites: [(device: String, account: String)] = []
    /// Called (outside the lock) before every old-zone page is served:
    /// an old-app device writing while the update reads.
    private var _oldZoneWillServe: (@Sendable (FakeCloudServer, String) -> Void)?

    init() {}

    private func zone(_ account: String) -> Zones {
        if let zone = zones[account] { return zone }
        let zone = Zones()
        zones[account] = zone
        return zone
    }

    private func nextTag() -> String {
        tagCounter += 1
        return "tag-\(tagCounter)"
    }

    // MARK: Old zone (the old app's mirror)

    /// The old app mirrored these rows into `account`'s old zone. Returns
    /// each row's record name.
    @discardableResult
    func seedOldZone(account: String, trips: [LegacyTrip], at date: Date = Date(timeIntervalSinceReferenceDate: 786_000_000))
        -> [UUID: String] {
        lock.withLock {
            let zone = zone(account)
            zone.oldExists = true
            var names: [UUID: String] = [:]
            for trip in trips {
                for row in LegacyRowContent.rows(of: trip) {
                    let name = "\(row.recordType.dropFirst(3))-\(row.rowID.uuidString.prefix(8))-\(UUID().uuidString)"
                    zone.oldSeq += 1
                    zone.oldRecords[name] = OldRecord(
                        name: name, content: row, tag: nextTag(), seq: zone.oldSeq, modifiedAt: date)
                    names[row.rowID] = name
                }
            }
            return names
        }
    }

    /// An old-app device changed (or added) a row: a new version with a new tag.
    @discardableResult
    /// `recordType` names a type the content can't (a kept table's: the
    /// content is then a placeholder carrying only its row id).
    func writeOldRecord(account: String, name: String? = nil, content: LegacyRowContent, recordType: String? = nil,
                        at date: Date = Date(timeIntervalSinceReferenceDate: 786_500_000)) -> String {
        lock.withLock {
            let zone = zone(account)
            zone.oldExists = true
            let type = recordType ?? content.recordType
            let existing = name ?? zone.oldRecords.values.first(where: { $0.content.rowID == content.rowID })?.name
            let recordName = existing ?? "\(type.dropFirst(3))-\(content.rowID.uuidString.prefix(8))-\(UUID().uuidString)"
            zone.oldSeq += 1
            zone.oldRecords[recordName] = OldRecord(
                name: recordName, content: content, tag: nextTag(), seq: zone.oldSeq, modifiedAt: date,
                recordTypeOverride: recordType)
            return recordName
        }
    }

    /// A record of a type the released app never wrote.
    func writeForeignOldRecord(account: String, recordType: String) {
        lock.withLock {
            let zone = zone(account)
            zone.oldExists = true
            zone.oldSeq += 1
            let name = "foreign-\(UUID().uuidString)"
            zone.oldRecords[name] = OldRecord(
                name: name, content: .trip(id: UUID(), name: "", start: .distantPast, end: .distantPast),
                tag: nextTag(), seq: zone.oldSeq, modifiedAt: .now, recordTypeOverride: recordType)
        }
    }

    func deleteOldRecord(account: String, name: String) {
        lock.withLock {
            let zone = zone(account)
            guard let record = zone.oldRecords.removeValue(forKey: name) else { return }
            zone.oldSeq += 1
            zone.oldDeletions.append((name, record.recordType, zone.oldSeq))
        }
    }

    func expireOldZoneTokens(account: String) {
        lock.withLock { let zone = zone(account); zone.oldTokenFloor = zone.oldSeq + 1 }
    }

    func oldRecords(account: String) -> [String: OldRecord] {
        lock.withLock { zone(account).oldRecords }
    }

    func oldRecordName(account: String, rowID: UUID) -> String? {
        lock.withLock { zone(account).oldRecords.values.first(where: { $0.content.rowID == rowID })?.name }
    }

    /// The rows the old zone holds now.
    func oldZoneTrips(account: String) -> [LegacyTrip] {
        LegacyRowContent.trips(from: lock.withLock { zone(account).oldRecords.values.map(\.content) })
    }

    var oldZoneWillServe: (@Sendable (FakeCloudServer, String) -> Void)? {
        get { lock.withLock { _oldZoneWillServe } }
        set { lock.withLock { _oldZoneWillServe = newValue } }
    }

    struct OldToken: Codable { var seq: Int64 }

    /// One page of old-zone changes since `token`, metadata only.
    func oldZoneChanges(account: String, since token: Data?, pageSize: Int) throws(OldZoneFetchError) -> OldZoneChangePage {
        if let hook = oldZoneWillServe { hook(self, account) }
        lock.lock()
        defer { lock.unlock() }
        let zone = zone(account)
        guard zone.oldExists else { throw .zoneMissing }
        var since: Int64 = 0
        if let token {
            guard let decoded = try? JSONDecoder().decode(OldToken.self, from: token) else { throw .tokenExpired }
            since = decoded.seq
            if since < zone.oldTokenFloor { throw .tokenExpired }
        }
        // One ordered stream of changes: a page's token covers every
        // modification and deletion up to its last change, none skipped.
        enum Change { case modified(OldRecord), deleted(name: String, type: String) }
        let changes = (zone.oldRecords.values.filter { $0.seq > since }.map { ($0.seq, Change.modified($0)) }
            + zone.oldDeletions.filter { $0.seq > since }.map { ($0.seq, Change.deleted(name: $0.name, type: $0.type)) })
            .sorted { $0.0 < $1.0 }
        var page = OldZoneChangePage()
        let slice = changes.prefix(pageSize)
        for (_, change) in slice {
            switch change {
            case .modified(let record):
                page.modifications.append(.init(
                    recordName: record.name, recordType: record.recordType, changeTag: record.tag,
                    modifiedAt: record.modifiedAt))
            case .deleted(let name, let type):
                page.deletions.append(.init(recordName: name, recordType: type))
            }
        }
        let through: Int64
        if changes.count > pageSize, let last = slice.last {
            through = last.0
            page.moreComing = true
        } else {
            through = zone.oldSeq
        }
        page.token = try? JSONEncoder().encode(OldToken(seq: through))
        return page
    }

    // MARK: New zone (the update's records)

    struct NewToken: Codable { var seq: Int64 }

    struct NewZoneChanges {
        var records: [NewRecord]
        var handoffs: [NewRecord]
        var token: Data
    }

    func newZoneChanges(account: String, since token: Data?, device: String = "") -> NewZoneChanges {
        lock.withLock {
            let zone = zone(account)
            let since = token.flatMap { try? JSONDecoder().decode(NewToken.self, from: $0) }?.seq ?? 0
            let changes = NewZoneChanges(
                records: zone.newRecords.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq },
                handoffs: zone.handoffs.values.filter { $0.seq > since },
                token: (try? JSONEncoder().encode(NewToken(seq: zone.newSeq))) ?? Data())
            _deliveries.append(Delivery(device: device, account: account, recordNames: changes.records.map(\.name)))
            return changes
        }
    }

    /// One fetch's delivered records (new zone).
    struct Delivery: Sendable {
        var device: String
        var account: String
        var recordNames: [String]
    }

    /// The new-zone fetches `device` made, in order.
    func deliveries(to device: String) -> [Delivery] {
        lock.withLock { _deliveries.filter { $0.device == device } }
    }

    /// The payload asset of `name` does not download on `device` (its
    /// fetches deliver the record without a payload, to fetch again).
    func setAssetUnreadable(_ name: String, for device: String, _ unreadable: Bool = true) {
        lock.withLock {
            if unreadable { _unreadable.insert("\(device)|\(name)") } else { _unreadable.remove("\(device)|\(name)") }
        }
    }

    func assetUnreadable(_ name: String, for device: String) -> Bool {
        lock.withLock { _unreadable.contains("\(device)|\(name)") }
    }

    /// Saves `device` sent that the server rejected as conflicts (serverRecordChanged).
    func conflicts(by device: String) -> [String] {
        lock.withLock { _conflicts.filter { $0.device == device }.map(\.recordName) }
    }

    enum SaveResult: Sendable, Equatable {
        case saved(tag: String)
        /// serverRecordChanged with the server's version.
        case conflict(NewRecord)
        /// The version the save was based on is gone.
        case unknownItem
    }

    /// A version-checked save (`savePolicy = .ifServerRecordUnchanged`): a
    /// save without a base tag creates the record and conflicts with an
    /// existing one; one with a base tag must match the current version.
    func save(account: String, device: String, name: String, recordType: String, payload: Data,
              baseTag: String?, isTombstone: Bool) -> SaveResult {
        lock.withLock {
            let zone = zone(account)
            let current = zone.newRecords[name]
            if let current, current.tag != baseTag {
                // No base (a create) or another base: serverRecordChanged.
                _conflicts.append(Upload(device: device, account: account, recordName: name, isTombstone: isTombstone))
                return .conflict(current)
            }
            if current == nil, baseTag != nil { return .unknownItem }
            zone.newSeq += 1
            let tag = nextTag()
            zone.newRecords[name] = NewRecord(
                name: name, recordType: recordType, payload: payload, tag: tag, seq: zone.newSeq, savedBy: device)
            _uploads.append(Upload(device: device, account: account, recordName: name, isTombstone: isTombstone))
            return .saved(tag: tag)
        }
    }

    func newRecords(account: String) -> [String: NewRecord] {
        lock.withLock { zone(account).newRecords }
    }

    var uploads: [Upload] { lock.withLock { _uploads } }

    func uploads(by device: String, account: String? = nil) -> [Upload] {
        uploads.filter { $0.device == device && (account == nil || $0.account == account) }
    }

    // MARK: Handoff records

    func handoffMarkerPresent(account: String) -> Bool {
        lock.withLock { zone(account).handoffs[MigrationHandoff.markerRecordName] != nil }
    }

    func handoffRecordNames(account: String) -> Set<String> {
        lock.withLock { Set(zone(account).handoffs.keys) }
    }

    func handoffWriters(account: String) -> [String] {
        lock.withLock { _handoffWrites.filter { $0.account == account }.map(\.device) }
    }

    fileprivate func saveHandoff(account: String, device: String, records: [CKRecord]) {
        lock.withLock {
            let zone = zone(account)
            for record in records {
                zone.newSeq += 1
                zone.handoffs[record.recordID.recordName] = NewRecord(
                    name: record.recordID.recordName, recordType: record.recordType, payload: Data(),
                    tag: nextTag(), seq: zone.newSeq, savedBy: device)
            }
            _handoffWrites.append((device, account))
        }
    }

    /// Another device's handoff (run record and marker), written directly.
    func writeHandoff(account: String, device: String, runID: String = UUID().uuidString) {
        saveHandoff(account: account, device: device, records: MigrationHandoff.records(
            runID: runID, rowCount: 1, coveredOldZoneRecords: 1, completedAt: Date(timeIntervalSinceReferenceDate: 786_100_000)))
    }

    /// A zone reset took the handoff records with every other new-zone record.
    func removeHandoffRecords(account: String) {
        lock.withLock { zone(account).handoffs = [:] }
    }

    // MARK: Delete All Data elsewhere

    /// The update's handoff stays after a wipe (plan 1.11 item 7).
    func zoneExists(account: String) -> Bool { lock.withLock { zones[account] != nil } }
}

// MARK: - One device's view of the container

/// The device's signed-in iCloud account (`CloudAccountReading`).
nonisolated final class FakeCloudAccount: CloudAccountReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _current: String?
    private var _failures = 0

    init(_ account: String?) { _current = account }

    var current: String? {
        get { lock.withLock { _current } }
        set { lock.withLock { _current = newValue } }
    }

    /// The next `count` reads throw (iCloud could not tell).
    func failNext(_ count: Int = 1) { lock.withLock { _failures += count } }

    func currentUserRecordName() async throws -> String? {
        try lock.withLock {
            if _failures > 0 { _failures -= 1; throw CKError(.networkUnavailable) }
            return _current
        }
    }
}

/// Everything CloudKit a device does, against the shared server, for the
/// account signed in at each call. Failures are injected per device.
nonisolated final class FakeCloudServices: @unchecked Sendable,
    OldZoneChangeSource, OldZoneRecordLookup, MigrationHandoffStore, LegacyRecordIDResolving {

    enum Operation: Hashable, Sendable {
        case oldZoneFetch, lookup, markerPresence, handoffSave, deleteIDs, newZoneSave, newZoneFetch
    }

    let server: FakeCloudServer
    let device: String
    let account: FakeCloudAccount
    var pageSize = 400
    private let lock = NSLock()
    private var failures: [Operation: Int] = [:]
    private var permanent: Set<Operation> = []
    private var _calls: [Operation: Int] = [:]

    init(server: FakeCloudServer, device: String, account: FakeCloudAccount) {
        self.server = server
        self.device = device
        self.account = account
    }

    /// The next `count` calls of `operation` fail with a network error.
    func failNext(_ operation: Operation, _ count: Int = 1) {
        lock.withLock { failures[operation, default: 0] += count }
    }

    /// Every call of `operation` fails until `restore`.
    func failAlways(_ operation: Operation) { _ = lock.withLock { permanent.insert(operation) } }
    func restore(_ operation: Operation) { _ = lock.withLock { permanent.remove(operation) } }

    func calls(_ operation: Operation) -> Int { lock.withLock { _calls[operation, default: 0] } }

    /// Whether this call of `operation` fails (and counts it).
    func shouldFail(_ operation: Operation) -> Bool {
        lock.withLock {
            _calls[operation, default: 0] += 1
            if permanent.contains(operation) { return true }
            guard let left = failures[operation], left > 0 else { return false }
            failures[operation] = left - 1
            return true
        }
    }

    private var signedIn: String? { account.current }

    // MARK: OldZoneChangeSource

    func changes(since token: Data?) async throws(OldZoneFetchError) -> OldZoneChangePage {
        if shouldFail(.oldZoneFetch) { throw .transient(code: CKError.Code.networkUnavailable.rawValue) }
        guard let account = signedIn else { throw .transient(code: CKError.Code.notAuthenticated.rawValue) }
        return try server.oldZoneChanges(account: account, since: token, pageSize: pageSize)
    }

    // MARK: OldZoneRecordLookup

    func lookup(recordNames: [String]) async -> AccountOwnership.LookupResult {
        var result = AccountOwnership.LookupResult()
        if shouldFail(.lookup) { result.failed = recordNames.count; return result }
        guard let account = signedIn else { result.failed = recordNames.count; return result }
        let records = server.oldRecords(account: account)
        for name in recordNames {
            if records[name] != nil { result.found.insert(name) } else { result.missing.insert(name) }
        }
        return result
    }

    // MARK: MigrationHandoffStore

    func markerPresence() async -> MigrationHandoff.Presence {
        if shouldFail(.markerPresence) { return .unknown(code: CKError.Code.networkUnavailable.rawValue) }
        guard let account = signedIn else { return .unknown(code: CKError.Code.notAuthenticated.rawValue) }
        return server.handoffMarkerPresent(account: account) ? .present : .absent
    }

    func save(_ records: [CKRecord]) async throws {
        if shouldFail(.handoffSave) { throw CKError(.networkUnavailable) }
        guard let account = signedIn else { throw CKError(.notAuthenticated) }
        server.saveHandoff(account: account, device: device, records: records)
    }

    // MARK: LegacyRecordIDResolving

    func rowIDs(of recordNames: [String]) async -> [String: LegacyRecordID] {
        if shouldFail(.deleteIDs) {
            return Dictionary(uniqueKeysWithValues: recordNames.map { ($0, .failed(code: CKError.Code.networkUnavailable.rawValue)) })
        }
        guard let account = signedIn else {
            return Dictionary(uniqueKeysWithValues: recordNames.map { ($0, .failed(code: CKError.Code.notAuthenticated.rawValue)) })
        }
        let records = server.oldRecords(account: account)
        var result: [String: LegacyRecordID] = [:]
        for name in recordNames {
            if let record = records[name] {
                result[name] = .id(record.content.rowID, changeTag: record.tag)
            } else {
                result[name] = .gone
            }
        }
        return result
    }

    /// The services every update path of the controller reads.
    var migrationServices: CloudMigrationServices {
        CloudMigrationServices(accounts: account, oldZone: self, lookup: self, handoffs: self, deleteIDs: self)
    }
}
