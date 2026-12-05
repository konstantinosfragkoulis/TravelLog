//
//  OldZoneCapture.swift
//  TravelLog
//
//  A metadata-only picture of the old app's CloudKit zone: every record's
//  name, type and change tag, with the change token it was read at. The
//  coverage proof behind a migration handoff, the hydration's completeness
//  check and the old-app monitor all read the zone through here. A capture
//  is stable only once a fetch since its token returns nothing, so a zone
//  another device is still writing never counts as captured. Read only: no
//  fields are fetched and nothing is written.
//

import CloudKit
import Foundation

/// One old-zone record as a metadata-only fetch sees it.
nonisolated struct OldZoneRecordStamp: Codable, Sendable, Hashable {
    var recordType: String
    /// Nil when the server returned none (never for a stored record).
    var changeTag: String?
}

/// One page of changes from the old zone.
nonisolated struct OldZoneChangePage: Sendable, Equatable {
    struct Modification: Sendable, Equatable {
        var recordName: String
        var recordType: String
        var changeTag: String?
        var modifiedAt: Date?
    }

    struct Deletion: Sendable, Equatable {
        var recordName: String
        var recordType: String
    }

    var modifications: [Modification] = []
    var deletions: [Deletion] = []
    /// The token after this page (archived `CKServerChangeToken`).
    var token: Data?
    var moreComing = false
}

nonisolated enum OldZoneFetchError: Error, Sendable, Equatable {
    /// The zone does not exist in this account (never created, or deleted).
    case zoneMissing
    /// The token is too old to fetch from: start again from nil.
    case tokenExpired
    /// A record in the page could not be read: nothing about the zone is proven.
    case recordUnreadable
    /// Network, account, throttling or anything else: try again later.
    case transient(code: Int)
}

/// The old zone of the signed-in account, page by page.
nonisolated protocol OldZoneChangeSource: Sendable {
    func changes(since token: Data?) async throws(OldZoneFetchError) -> OldZoneChangePage
}

/// The signed-in iCloud account.
nonisolated protocol CloudAccountReading: Sendable {
    /// The user record name, nil when the device has no usable account.
    /// Throws when iCloud cannot tell (network, a temporary account state).
    func currentUserRecordName() async throws -> String?
}

/// The old zone at one change token, for one account.
nonisolated struct OldZoneSnapshot: Codable, Sendable, Equatable {
    var accountRecordName: String
    var zoneExists: Bool
    var records: [String: OldZoneRecordStamp]
    var token: Data?
    var capturedAt: Date
    /// The newest modification date any fetched record carried.
    var newestModification: Date?

    var isEmpty: Bool { records.isEmpty }

    static func empty(account: String, at date: Date) -> OldZoneSnapshot {
        OldZoneSnapshot(accountRecordName: account, zoneExists: false, records: [:], token: nil, capturedAt: date)
    }
}

/// What changed in the old zone since a snapshot.
nonisolated struct OldZoneDelta: Sendable, Equatable {
    var modified = 0
    var deleted = 0
    var newestModification: Date?
    /// The zone appeared or vanished.
    var zoneExistenceChanged = false

    var isEmpty: Bool { modified == 0 && deleted == 0 && !zoneExistenceChanged }
}

nonisolated enum OldZoneCapture {

    enum Failure: Error, Sendable, Equatable {
        /// The zone kept changing through every stabilization round.
        case unstable
        /// A record could not be read.
        case unreadable
        /// The token expired while folding a delta: capture again.
        case tokenExpired
        case transient(code: Int)
    }

    /// Fetches since the captured token that must come back empty before a
    /// capture counts; a zone still changing after these is retried later.
    static let maxStabilizationRounds = 5

    /// The whole zone, then fetches since its token until one is quiet.
    static func capture(
        account: String, source: some OldZoneChangeSource, now: @Sendable () -> Date = { .now }
    ) async throws(Failure) -> OldZoneSnapshot {
        var restarts = 0
        while true {
            do throws(Failure) {
                var snapshot = try await fullPass(account: account, source: source, now: now)
                for _ in 0..<maxStabilizationRounds {
                    let delta = try await fold(into: &snapshot, source: source)
                    if delta.isEmpty {
                        snapshot.capturedAt = now()
                        return snapshot
                    }
                }
                throw Failure.unstable
            } catch {
                // An expired token restarts the capture; a zone that keeps
                // expiring it is as good as unstable.
                guard error == .tokenExpired else { throw error }
                restarts += 1
                guard restarts <= maxStabilizationRounds else { throw Failure.unstable }
            }
        }
    }

    /// Reads the zone from the beginning, without the stability check.
    static func fullPass(
        account: String, source: some OldZoneChangeSource, now: @Sendable () -> Date = { .now }
    ) async throws(Failure) -> OldZoneSnapshot {
        var snapshot = OldZoneSnapshot(
            accountRecordName: account, zoneExists: true, records: [:], token: nil, capturedAt: now())
        do {
            _ = try await drain(into: &snapshot, source: source)
        } catch .zoneMissing {
            return .empty(account: account, at: now())
        } catch {
            throw map(error)
        }
        return snapshot
    }

    /// Folds every change since `snapshot.token` into it and returns what
    /// changed. A snapshot of a missing zone re-reads from the beginning.
    @discardableResult
    static func fold(
        into snapshot: inout OldZoneSnapshot, source: some OldZoneChangeSource
    ) async throws(Failure) -> OldZoneDelta {
        if !snapshot.zoneExists {
            var fresh = snapshot
            fresh.zoneExists = true
            fresh.records = [:]
            fresh.token = nil
            do {
                var delta = try await drain(into: &fresh, source: source)
                delta.zoneExistenceChanged = true
                snapshot = fresh
                return delta
            } catch .zoneMissing {
                return OldZoneDelta()
            } catch {
                throw map(error)
            }
        }
        var working = snapshot
        do {
            let delta = try await drain(into: &working, source: source)
            snapshot = working
            return delta
        } catch .zoneMissing {
            var delta = OldZoneDelta(deleted: snapshot.records.count)
            delta.zoneExistenceChanged = true
            snapshot.zoneExists = false
            snapshot.records = [:]
            snapshot.token = nil
            return delta
        } catch {
            throw map(error)
        }
    }

    /// Pages from `snapshot.token` until the server has no more.
    private static func drain(
        into snapshot: inout OldZoneSnapshot, source: some OldZoneChangeSource
    ) async throws(OldZoneFetchError) -> OldZoneDelta {
        var delta = OldZoneDelta()
        while true {
            let page = try await source.changes(since: snapshot.token)
            for change in page.modifications {
                snapshot.records[change.recordName] = OldZoneRecordStamp(
                    recordType: change.recordType, changeTag: change.changeTag)
                delta.modified += 1
                if let date = change.modifiedAt {
                    delta.newestModification = max(delta.newestModification ?? date, date)
                    snapshot.newestModification = max(snapshot.newestModification ?? date, date)
                }
            }
            // Deletions after modifications: a record a page reports as both
            // is gone.
            for deletion in page.deletions {
                snapshot.records[deletion.recordName] = nil
                delta.deleted += 1
            }
            snapshot.token = page.token
            guard page.moreComing else { return delta }
        }
    }

    private static func map(_ error: OldZoneFetchError) -> Failure {
        switch error {
        case .zoneMissing: .transient(code: CKError.Code.zoneNotFound.rawValue)
        case .tokenExpired: .tokenExpired
        case .recordUnreadable: .unreadable
        case .transient(let code): .transient(code: code)
        }
    }
}

// MARK: - CloudKit

/// The old zone of the private database, metadata only (`desiredKeys: []`).
nonisolated struct CloudKitOldZoneSource: OldZoneChangeSource {
    let database: CKDatabase
    var pageSize = 400

    init(database: CKDatabase = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
        .privateCloudDatabase) {
        self.database = database
    }

    func changes(since token: Data?) async throws(OldZoneFetchError) -> OldZoneChangePage {
        var serverToken: CKServerChangeToken?
        if let token {
            guard let decoded = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: token)
            else { throw .tokenExpired }
            serverToken = decoded
        }
        do {
            let result = try await database.recordZoneChanges(
                inZoneWith: LegacyCloudZone.zoneID, since: serverToken, desiredKeys: [], resultsLimit: pageSize)
            var page = OldZoneChangePage(moreComing: result.moreComing)
            for (id, outcome) in result.modificationResultsByID {
                guard case .success(let modification) = outcome else { throw OldZoneFetchError.recordUnreadable }
                let record = modification.record
                page.modifications.append(.init(
                    recordName: id.recordName, recordType: record.recordType,
                    changeTag: record.recordChangeTag, modifiedAt: record.modificationDate))
            }
            page.deletions = result.deletions.map { .init(recordName: $0.recordID.recordName, recordType: $0.recordType) }
            page.token = try? NSKeyedArchiver.archivedData(withRootObject: result.changeToken, requiringSecureCoding: true)
            return page
        } catch let error as OldZoneFetchError {
            throw error
        } catch {
            throw Self.fetchError(error)
        }
    }

    static func fetchError(_ error: any Error) -> OldZoneFetchError {
        guard let error = error as? CKError else { return .transient(code: -1) }
        switch error.code {
        case .zoneNotFound, .userDeletedZone: return .zoneMissing
        case .changeTokenExpired: return .tokenExpired
        default: return .transient(code: error.code.rawValue)
        }
    }
}

/// The signed-in account of the app's container.
nonisolated struct CloudKitAccountReader: CloudAccountReading {
    let container: CKContainer

    init(container: CKContainer = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)) {
        self.container = container
    }

    /// Nil only when the device has no usable account (signed out or
    /// restricted); a status iCloud could not determine throws.
    func currentUserRecordName() async throws -> String? {
        switch try await container.accountStatus() {
        case .available: return try await container.userRecordID().recordName
        case .noAccount, .restricted: return nil
        default: throw CKError(.accountTemporarilyUnavailable)
        }
    }
}
