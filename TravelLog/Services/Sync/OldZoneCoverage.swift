//
//  OldZoneCoverage.swift
//  TravelLog
//
//  Whether a migrated store holds everything the old app's zone holds, and
//  the handoff that says so. A handoff ends every fresh install's chance to
//  fill itself from the old zone, so it is written only when this device
//  proved, record by record and change tag by change tag, that a fresh
//  capture of the old zone is in its migration source, and that its whole
//  store is acknowledged in the new zone without a server version having
//  replaced a migrated row with different values. Anything less is a
//  coverage gap: no handoff, re-checked later. Reads run files and CloudKit
//  metadata only, so it outlives the legacy reader.
//

import CloudKit
import Foundation

// MARK: - Mirroring evidence (the run's mirror-evidence.ndjson)

/// What the legacy store's CloudKit metadata said (`LegacyStoreGateway`
/// writes it; same JSON as its `MirroringEvidence`).
nonisolated enum OldZoneEvidenceSummary: Codable, Sendable, Hashable {
    case noMirroringTables
    case noRecordMetadata(entityRowCount: Int)
    case records(count: Int)
    case unreadable(reason: String)
}

/// One line of `mirror-evidence.ndjson`: a record the legacy store mirrored,
/// with the change tag of the last server version it saw.
nonisolated struct OldZoneEvidenceRecord: Codable, Sendable, Hashable {
    static let fileName = "mirror-evidence.ndjson"

    var recordName: String
    var recordType: String
    var entity: String
    var pk: Int64
    var changeTag: String?
    var zoneName: String?
    /// The mirrored row is still in the store.
    var rowExists: Bool
    /// A local change not yet exported (the store holds that server version
    /// plus newer local edits).
    var needsUpload: Bool
    /// Deleted locally, delete not yet exported.
    var needsCloudDelete: Bool

    private enum CodingKeys: String, CodingKey {
        case recordName, recordType, entity, pk = "_pk", changeTag, zoneName, rowExists, needsUpload, needsCloudDelete
    }

    enum ReadError: Error, Equatable, Sendable {
        case unreadable
        case malformed(line: Int)
    }

    /// Every record in the file. A malformed line fails the whole read: an
    /// evidence file that cannot be read proves nothing.
    static func read(from url: URL) throws(ReadError) -> [OldZoneEvidenceRecord] {
        guard let data = try? Data(contentsOf: url) else { throw .unreadable }
        return try decode(data)
    }

    static func decode(_ data: Data) throws(ReadError) -> [OldZoneEvidenceRecord] {
        let decoder = JSONDecoder()
        var records: [OldZoneEvidenceRecord] = []
        var line = 0
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            line += 1
            guard let record = try? decoder.decode(OldZoneEvidenceRecord.self, from: Data(slice)) else {
                throw .malformed(line: line)
            }
            records.append(record)
        }
        return records
    }

    enum FileState: Sendable, Equatable {
        case readable
        /// Confirmed gone (ENOENT).
        case absent
        /// Not read: I/O, data protection, a folder that can't be searched.
        /// Possibly passing.
        case unreadable
        /// Read whole, and it does not decode.
        case corrupt(size: Int, sha256: String)
    }

    /// What reading `url` comes to (`LegacyDeleteIntent`, `WipeRetirement`).
    static func inspect(_ url: URL) -> FileState {
        if MigrationRunner.confirmedAbsent(url) { return .absent }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        do {
            _ = try decode(data)
            return .readable
        } catch {
            return .corrupt(size: data.count, sha256: MigrationCloudState.LegacyDeletesUnknown.digest(data))
        }
    }

    /// Mirrored into the old zone (older systems wrote no zone name).
    var isInOldZone: Bool { zoneName == nil || zoneName == LegacyCloudZone.zoneName }
}

// MARK: - Coverage

nonisolated enum OldZoneCoverage {

    /// Captured records the source does not prove it holds.
    struct Gap: Codable, Sendable, Equatable {
        /// No evidence record (or one of another type, or one for a row that
        /// is gone without a pending delete).
        var missing = 0
        /// The source saw another version.
        var tagDiffers = 0
        /// A change tag could not be read on either side.
        var tagUnknown = 0
        /// A record type the released app never wrote.
        var unknownType = 0
        /// Migrated rows a server version replaced with other values on
        /// first contact (`MigrationHandoff.Readiness.divergedOnFirstContact`).
        var diverged = 0
        /// Records the legacy store deleted whose row id could not be read
        /// from the old zone, so no tombstone can stand for the delete.
        var unresolvedDeletes = 0

        var total: Int { missing + tagDiffers + tagUnknown + unknownType + diverged + unresolvedDeletes }
    }

    enum Result: Sendable, Equatable {
        case covered(records: Int)
        case gap(Gap)

        var isCovered: Bool { if case .covered = self { true } else { false } }
    }

    /// What proves the migration source held the old zone.
    enum Proof: Sendable, Equatable {
        /// A local legacy store: its mirroring evidence. A store with no
        /// mirroring tables or no record metadata has none (empty).
        case evidence([OldZoneEvidenceRecord])
        /// A hydrated store: the capture its mirror was proven against.
        case hydration(OldZoneSnapshot)
    }

    /// Whether `capture` is covered by `proof`. An empty capture (no zone,
    /// or no records) is covered by anything.
    static func evaluate(_ capture: OldZoneSnapshot, against proof: Proof) -> Result {
        var gap = Gap()
        switch proof {
        case .evidence(let evidence):
            var byName: [String: OldZoneEvidenceRecord] = [:]
            for record in evidence where record.isInOldZone {
                byName[record.recordName] = record
            }
            for (name, stamp) in capture.records {
                guard LegacyCloudZone.isKnownRecordType(stamp.recordType) else { gap.unknownType += 1; continue }
                guard let source = byName[name], source.recordType == stamp.recordType else {
                    gap.missing += 1
                    continue
                }
                guard let captured = stamp.changeTag, let seen = source.changeTag else {
                    gap.tagUnknown += 1
                    continue
                }
                guard captured == seen else { gap.tagDiffers += 1; continue }
                // The same server version: in the store (perhaps with newer
                // local edits), or deliberately deleted from it after this
                // device saw exactly that version. A row gone without a
                // pending delete is unexplained.
                if !source.rowExists && !source.needsCloudDelete { gap.missing += 1 }
            }
        case .hydration(let proven):
            for (name, stamp) in capture.records {
                guard LegacyCloudZone.isKnownRecordType(stamp.recordType) else { gap.unknownType += 1; continue }
                guard let source = proven.records[name], source.recordType == stamp.recordType else {
                    gap.missing += 1
                    continue
                }
                guard let captured = stamp.changeTag, let seen = source.changeTag else {
                    gap.tagUnknown += 1
                    continue
                }
                if captured != seen { gap.tagDiffers += 1 }
            }
        }
        return gap.total == 0 ? .covered(records: capture.records.count) : .gap(gap)
    }

    /// Captured records covered only because the legacy store deleted that
    /// very version (`needsCloudDelete` at the captured tag): deletes the old
    /// app never sent, which a tombstone in the new zone must stand for.
    static func pendingDeletes(_ capture: OldZoneSnapshot, evidence: [OldZoneEvidenceRecord]) -> [OldZoneEvidenceRecord] {
        evidence.filter { record in
            guard record.isInOldZone, !record.rowExists, record.needsCloudDelete,
                  let stamp = capture.records[record.recordName], stamp.recordType == record.recordType,
                  let tag = stamp.changeTag else { return false }
            return tag == record.changeTag
        }
    }

    /// Hydration's completeness check: the mirror store holds exactly the
    /// captured versions. Every captured record has a live mirrored row at
    /// the captured change tag, and no live row exists outside the capture
    /// (a change the mirror imported after the capture's token).
    struct MirrorCheck: Sendable, Equatable {
        var gap = Gap()
        /// Live mirrored rows the capture does not hold.
        var extra = 0
        var isProven: Bool { gap.total == 0 && extra == 0 }
    }

    static func mirrorCheck(capture: OldZoneSnapshot, mirror evidence: [OldZoneEvidenceRecord]) -> MirrorCheck {
        var check = MirrorCheck()
        var live: [String: OldZoneEvidenceRecord] = [:]
        for record in evidence where record.isInOldZone && record.rowExists {
            live[record.recordName] = record
        }
        for (name, stamp) in capture.records {
            guard LegacyCloudZone.isKnownRecordType(stamp.recordType) else { check.gap.unknownType += 1; continue }
            guard let mirrored = live[name], mirrored.recordType == stamp.recordType else {
                check.gap.missing += 1
                continue
            }
            guard let captured = stamp.changeTag, let seen = mirrored.changeTag else {
                check.gap.tagUnknown += 1
                continue
            }
            if captured != seen { check.gap.tagDiffers += 1 }
        }
        check.extra = live.keys.filter { capture.records[$0] == nil }.count
        return check
    }
}

// MARK: - Handoff

/// The record a migrated device writes into the new zone once the old
/// zone's contents are proven to be there. While none exists, a fresh
/// install fills itself from the old zone (hydration). Records carry no
/// personal data. The sync engine never applies them (`ownZoneChanges`).
nonisolated enum MigrationHandoff {

    static let recordType = "MigrationHandoff"

    /// Every handoff also (re)writes this fixed-name record, so a fresh
    /// install learns whether any device handed off with one lookup.
    static let markerRecordName = "handoff"

    static func recordName(runID: String) -> String { "handoff-\(runID)" }

    static var markerID: CKRecord.ID {
        CKRecord.ID(recordName: markerRecordName, zoneID: CloudSyncEngine.zoneID)
    }

    enum Field {
        static let completedAt = "completedAt"
        static let rowCount = "rowCount"
        static let coveredOldZoneRecords = "coveredOldZoneRecords"
    }

    /// Persisted in the migration state (`MigrationCloudState`).
    enum State: Codable, Sendable, Equatable {
        /// No migration source to hand off (an adopted store, a fresh empty
        /// install, continued without older trips or without iCloud data).
        case notApplicable
        case pending
        case coverageGap(Int)
        case done(at: Date)

        var isFinal: Bool {
            switch self {
            case .notApplicable, .done: true
            case .pending, .coverageGap: false
            }
        }
    }

    /// The engine's side of the gate (`CloudSyncEngine.handoffReadiness`).
    struct Readiness: Sendable, Equatable {
        var running: Bool
        var uploadSweepDone: Bool
        /// Outbox entries plus the engine's own pending saves.
        var pendingChanges: Int
        /// Fetched versions not yet applied.
        var heldFetched: Int
        /// Rows too large to upload: they never reach the new zone.
        var oversized: Int
        /// Migrated rows a server version replaced with other values.
        var divergedOnFirstContact = 0
        /// Fetched records this build cannot read: the row they name never
        /// took this device's values (nor uploaded them).
        var blockedRecords = 0
        /// The row scan below ran.
        var rowsChecked = false
        var rowCount = 0
        /// Rows without a record the server acknowledged.
        var rowsWithoutServerRecord = 0
        /// Delete All Data has committed in this store
        /// (`MigrationHandoffEvaluator.evaluateAfterWipe`).
        var wipeCommitted = false

        /// The cheap conditions, before the row scan.
        var mayBeReady: Bool {
            running && uploadSweepDone && pendingChanges == 0 && heldFetched == 0 && oversized == 0
                && blockedRecords == 0
        }

        var isReady: Bool { mayBeReady && rowsChecked && rowsWithoutServerRecord == 0 }
    }

    /// Where this device's store came from, for the gate.
    enum Source: Sendable, Equatable {
        /// A local legacy store and its mirroring evidence.
        case legacyStore(OldZoneEvidenceSummary)
        /// Filled from the old zone; the proven capture.
        case hydration
        /// Nothing to hand off (see `State.notApplicable`).
        case none
    }

    enum Decision: Sendable, Equatable {
        case notApplicable
        /// Not yet: the ownership is not one a handoff may follow, or the
        /// store is not all in the new zone yet.
        case wait(WaitReason)
        case gap(OldZoneCoverage.Gap)
        case write(rowCount: Int, coveredOldZoneRecords: Int)
    }

    enum WaitReason: Sendable, Equatable {
        case ownership
        case accountMismatch
        case notUploaded
        case evidenceUnreadable
        /// The tombstones for the legacy store's unsent deletes are not all
        /// acknowledged yet.
        case deletesNotUploaded
    }

    /// The gate (plan 1.9 item 6). `coverage` is a fresh, stable capture of
    /// the current account's old zone evaluated against the source's proof;
    /// nil when the source has no usable proof.
    static func decide(
        source: Source, ownership: AccountOwnership.Record?, account: String,
        readiness: Readiness, coverage: OldZoneCoverage.Result?
    ) -> Decision {
        switch source {
        case .none:
            return .notApplicable
        case .legacyStore(.noRecordMetadata(let rows)) where rows > 0:
            return .wait(.evidenceUnreadable)
        case .legacyStore(.unreadable):
            return .wait(.evidenceUnreadable)
        case .legacyStore, .hydration:
            break
        }
        guard let ownership, ownership.authorizesHandoff else { return .wait(.ownership) }
        if let bound = ownership.accountRecordName, bound != account { return .wait(.accountMismatch) }
        guard readiness.isReady else { return .wait(.notUploaded) }
        guard let coverage else { return .wait(.evidenceUnreadable) }
        switch coverage {
        case .gap(var gap):
            gap.diverged += readiness.divergedOnFirstContact
            return .gap(gap)
        case .covered(let records):
            guard readiness.divergedOnFirstContact == 0 else {
                return .gap(OldZoneCoverage.Gap(diverged: readiness.divergedOnFirstContact))
            }
            return .write(rowCount: readiness.rowCount, coveredOldZoneRecords: records)
        }
    }

    /// The run's record and the marker, saved together.
    static func records(
        runID: String, rowCount: Int, coveredOldZoneRecords: Int, completedAt: Date
    ) -> [CKRecord] {
        [recordName(runID: runID), markerRecordName].map { name in
            let record = CKRecord(
                recordType: recordType, recordID: CKRecord.ID(recordName: name, zoneID: CloudSyncEngine.zoneID))
            record[Field.completedAt] = completedAt as NSDate
            record[Field.rowCount] = rowCount as NSNumber
            record[Field.coveredOldZoneRecords] = coveredOldZoneRecords as NSNumber
            return record
        }
    }

    // MARK: After Delete All Data

    /// Whether `recordType` is one of the tables Delete All Data keeps.
    static func isKeptTable(_ recordType: String) -> Bool {
        LegacyCloudZone.syncEntity(forRecordType: recordType)
            .map { !CloudSyncBookkeeping.wipedEntities.contains($0) } ?? false
    }

    /// `snapshot` with only the records of the tables a wipe keeps.
    static func keptTables(of snapshot: OldZoneSnapshot) -> OldZoneSnapshot {
        var kept = snapshot
        kept.records = snapshot.records.filter { isKeptTable($0.value.recordType) }
        return kept
    }

    /// Whether the run's proof for the tables a wipe keeps is still to be
    /// saved (`MigrationCloudState.keptTableProof`): the store came from a
    /// legacy store or a hydration and its handoff is open.
    static func needsKeptProof(facts: MigrationCloudFacts, state: MigrationCloudState) -> Bool {
        state.keptTableProof == nil && !(state.handoff ?? facts.initialHandoff).isFinal
            && (facts.origin == .legacyStore || facts.origin == .hydration)
    }

    /// The part of the run's proof a wipe must not lose.
    static func keptProof(from proof: OldZoneCoverage.Proof) -> MigrationCloudState.KeptTableProof {
        switch proof {
        case .evidence(let records):
            MigrationCloudState.KeptTableProof(evidence: records.filter { isKeptTable($0.recordType) })
        case .hydration(let capture):
            MigrationCloudState.KeptTableProof(capture: keptTables(of: capture).records)
        }
    }

    static func proof(of kept: MigrationCloudState.KeptTableProof) -> OldZoneCoverage.Proof? {
        if let evidence = kept.evidence { return .evidence(evidence) }
        if let capture = kept.capture {
            return .hydration(OldZoneSnapshot(
                accountRecordName: "", zoneExists: true, records: capture, token: nil, capturedAt: .distantPast))
        }
        return nil
    }

    // MARK: The marker after the handoff

    /// The marker went missing for `account` (a zone reset, or a start that
    /// found none): the state with a repair due, nil when nothing changes
    /// (no done handoff of this account's).
    static func markerLost(_ state: MigrationCloudState, account: String) -> MigrationCloudState? {
        guard state.doneHandoffAccount == account else { return nil }
        var state = state
        let previous = state.markerRepair?.account == account ? state.markerRepair?.generation ?? 0 : 0
        state.markerRepair = .init(account: account, generation: previous + 1)
        return state
    }

    /// The marker was saved for `repair`: the state without it, nil when a
    /// later loss is still to repair.
    static func markerRepaired(
        _ state: MigrationCloudState, _ repair: MigrationCloudState.MarkerRepair
    ) -> MigrationCloudState? {
        guard state.markerRepair == repair else { return nil }
        var state = state
        state.markerRepair = nil
        return state
    }

    enum Presence: Sendable, Equatable {
        case absent
        case present
        /// The lookup failed: neither absence nor presence is proven.
        case unknown(code: Int)
    }
}

/// Reads and writes handoff records in the new zone.
nonisolated protocol MigrationHandoffStore: Sendable {
    func markerPresence() async -> MigrationHandoff.Presence
    /// Saves the records atomically. Throws when nothing was saved.
    func save(_ records: [CKRecord]) async throws
}

nonisolated struct CloudKitHandoffStore: MigrationHandoffStore {
    let database: CKDatabase

    init(database: CKDatabase = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
        .privateCloudDatabase) {
        self.database = database
    }

    func markerPresence() async -> MigrationHandoff.Presence {
        do {
            let results = try await database.records(for: [MigrationHandoff.markerID], desiredKeys: [])
            switch results[MigrationHandoff.markerID] {
            case .success?: return .present
            case .failure(let error)?: return Self.presence(after: error)
            case nil: return .unknown(code: -1)
            }
        } catch {
            return Self.presence(after: error)
        }
    }

    static func presence(after error: any Error) -> MigrationHandoff.Presence {
        guard let error = error as? CKError else { return .unknown(code: -1) }
        switch error.code {
        case .unknownItem, .zoneNotFound, .userDeletedZone: return .absent
        case .partialFailure:
            let inner = error.partialErrorsByItemID?[MigrationHandoff.markerID]
            return inner.map(presence(after:)) ?? .unknown(code: error.code.rawValue)
        default: return .unknown(code: error.code.rawValue)
        }
    }

    func save(_ records: [CKRecord]) async throws {
        let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: nil)
        operation.savePolicy = .allKeys
        operation.isAtomic = true
        operation.qualityOfService = .utility
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            operation.modifyRecordsResultBlock = { result in continuation.resume(with: result) }
            database.add(operation)
        }
    }
}

// MARK: - Evaluating a handoff

/// One handoff evaluation: the gate's cheap conditions, then a fresh stable
/// capture of the account's old zone checked against the run's proof, then
/// the write. The caller persists the outcome.
nonisolated struct MigrationHandoffEvaluator: Sendable {
    var accounts: any CloudAccountReading
    var oldZone: any OldZoneChangeSource
    var store: any MigrationHandoffStore
    var deleteIDs: any LegacyRecordIDResolving
    var now: @Sendable () -> Date = { .now }

    enum Outcome: Sendable, Equatable {
        case wrote(at: Date)
        case gap(OldZoneCoverage.Gap)
        case waiting(MigrationHandoff.WaitReason)
        case notApplicable
        /// The capture, the account read or the write failed: try again later.
        case failed(String)
    }

    /// The conditions that need neither the row scan nor CloudKit: nil when
    /// they hold.
    static func precondition(
        facts: MigrationCloudFacts, ownership: AccountOwnership.Record?, account: String
    ) -> Outcome? {
        let everythingUploaded = MigrationHandoff.Readiness(
            running: true, uploadSweepDone: true, pendingChanges: 0, heldFetched: 0, oversized: 0,
            rowsChecked: true)
        switch MigrationHandoff.decide(
            source: facts.handoffSource, ownership: ownership, account: account,
            readiness: everythingUploaded, coverage: .covered(records: 0)) {
        case .notApplicable: return .notApplicable
        case .wait(let reason): return .waiting(reason)
        case .gap, .write: return nil
        }
    }

    /// What proves the run's source held the old zone; nil when unreadable.
    static func proof(for facts: MigrationCloudFacts) -> OldZoneCoverage.Proof? {
        switch facts.origin {
        case .legacyStore:
            switch facts.evidence {
            case .noMirroringTables?, .noRecordMetadata(entityRowCount: 0)?:
                return .evidence([])
            case .records?:
                guard let file = facts.evidenceFile,
                      let records = try? OldZoneEvidenceRecord.read(from: file) else { return nil }
                return .evidence(records)
            case .noRecordMetadata?, .unreadable?, nil:
                return nil
            }
        case .hydration:
            return facts.hydrationCaptureFile.flatMap(HydrationDriver.readCapture(at:)).map { .hydration($0) }
        case .adoptedExisting, .freshEmpty, .continuedWithoutOlderTrips, .continuedWithoutICloudData:
            return nil
        }
    }

    /// `readiness` is read before the capture and again right before the
    /// write: a zone reset or new work while the old zone was read voids it.
    /// `tombstones` writes and reports the tombstones that stand for the
    /// legacy store's unsent deletes (`CloudSyncEngine.tombstoneLegacyDeletes`).
    /// `keptProof` is the run's proof for the tables a wipe keeps, for the
    /// check after a wipe (`MigrationCloudState.keptTableProof`). `standing`
    /// are the rows the start's legacy-delete tombstones stand for
    /// (`MigrationCloudState.LegacyDeletes.standing`): acknowledged before
    /// any write, whatever the old zone still lists.
    func evaluate(
        facts: MigrationCloudFacts, ownership: AccountOwnership.Record?, account: String,
        keptProof: MigrationCloudState.KeptTableProof? = nil, standing: [SyncRowKey] = [],
        readiness: @Sendable () async throws -> MigrationHandoff.Readiness,
        tombstones: @Sendable ([SyncRowKey]) async throws -> LegacyDeleteTombstones
    ) async -> Outcome {
        if let blocked = Self.precondition(facts: facts, ownership: ownership, account: account) { return blocked }
        guard let before = try? await readiness() else { return .failed("readiness") }
        guard before.isReady else { return .waiting(.notUploaded) }
        if before.wipeCommitted {
            return await evaluateAfterWipe(
                account: account, runID: facts.runID, keptProof: keptProof, standing: standing,
                readiness: readiness, tombstones: tombstones)
        }
        guard let proof = Self.proof(for: facts), let runID = facts.runID else {
            return .waiting(.evidenceUnreadable)
        }
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        let capture: OldZoneSnapshot
        do {
            capture = try await OldZoneCapture.capture(account: account, source: oldZone, now: now)
        } catch {
            return .failed("capture.\(error)")
        }
        // The zone read must have been this account's from start to end.
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        guard let after = try? await readiness() else { return .failed("readiness") }
        let coverage = OldZoneCoverage.evaluate(capture, against: proof)
        switch MigrationHandoff.decide(
            source: facts.handoffSource, ownership: ownership, account: account,
            readiness: after, coverage: coverage) {
        case .notApplicable: return .notApplicable
        case .wait(let reason): return .waiting(reason)
        case .gap(let gap): return .gap(gap)
        case .write(var rowCount, var covered):
            var deletes: [OldZoneEvidenceRecord] = []
            if case .evidence(let evidence) = proof { deletes = OldZoneCoverage.pendingDeletes(capture, evidence: evidence) }
            if !deletes.isEmpty || !standing.isEmpty {
                if !deletes.isEmpty, let unsettled = await settle(deletes, account: account, tombstones: tombstones) {
                    return unsettled
                }
                if let unsent = await standingUploaded(standing, tombstones: tombstones) { return unsent }
                // Settling awaited the network and the store: everything the
                // write rests on is read again.
                guard await currentAccount() == account else { return .waiting(.accountMismatch) }
                guard let final = try? await readiness() else { return .failed("readiness") }
                switch MigrationHandoff.decide(
                    source: facts.handoffSource, ownership: ownership, account: account,
                    readiness: final, coverage: coverage) {
                case .notApplicable: return .notApplicable
                case .wait(let reason): return .waiting(reason)
                case .gap(let gap): return .gap(gap)
                case .write(let rows, let records): (rowCount, covered) = (rows, records)
                }
            }
            guard !Task.isCancelled else { return .failed("cancelled") }
            let at = now()
            do {
                try await store.save(MigrationHandoff.records(
                    runID: runID, rowCount: rowCount, coveredOldZoneRecords: covered, completedAt: at))
            } catch {
                return .failed("save.\((error as? CKError)?.code.rawValue ?? -1)")
            }
            return .wrote(at: at)
        }
    }

    /// Delete All Data committed before the handoff: the run's files went
    /// with it (`WipeRetirement`), and the old zone's records of wiped tables
    /// are what the user deleted, so no fresh device may fill itself from
    /// them. The marker is written once everything this store holds is in
    /// the new zone (`readiness`, the kept tables included) and the old
    /// zone's records of the tables the wipe keeps are covered by the run's
    /// proof for them (`keptProof`, saved before the wipe), their unsent
    /// deletes settled as before. Without that proof, any such record is a
    /// gap, so a fresh device still fills itself from the old zone.
    private func evaluateAfterWipe(
        account: String, runID: String?, keptProof: MigrationCloudState.KeptTableProof?, standing: [SyncRowKey],
        readiness: @Sendable () async throws -> MigrationHandoff.Readiness,
        tombstones: @Sendable ([SyncRowKey]) async throws -> LegacyDeleteTombstones
    ) async -> Outcome {
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        let full: OldZoneSnapshot
        do {
            full = try await OldZoneCapture.capture(account: account, source: oldZone, now: now)
        } catch {
            return .failed("capture.\(error)")
        }
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        var gap = OldZoneCoverage.Gap()
        // A record type the released app never wrote is judged on the whole
        // capture, before the wiped tables are set aside: as in any handoff,
        // it withholds the marker.
        gap.unknownType = full.records.values.count { !LegacyCloudZone.isKnownRecordType($0.recordType) }
        let capture = MigrationHandoff.keptTables(of: full)
        var covered = 0
        let proof = keptProof.flatMap(MigrationHandoff.proof(of:))
        if let proof {
            switch OldZoneCoverage.evaluate(capture, against: proof) {
            case .gap(let found):
                let unknown = gap.unknownType
                gap = found
                gap.unknownType += unknown
            case .covered(let records): covered = records
            }
        } else {
            gap.missing = capture.records.count
        }
        if gap.total == 0, case .evidence(let evidence)? = proof {
            let deletes = OldZoneCoverage.pendingDeletes(capture, evidence: evidence)
            if !deletes.isEmpty, let unsettled = await settle(deletes, account: account, tombstones: tombstones) {
                return unsettled
            }
        }
        if gap.total == 0, let unsent = await standingUploaded(standing, tombstones: tombstones) { return unsent }
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        guard let after = try? await readiness() else { return .failed("readiness") }
        guard after.isReady, after.wipeCommitted else { return .waiting(.notUploaded) }
        gap.diverged = after.divergedOnFirstContact
        if gap.total > 0 { return .gap(gap) }
        guard !Task.isCancelled else { return .failed("cancelled") }
        let at = now()
        do {
            try await store.save(MigrationHandoff.records(
                runID: runID ?? "wipe", rowCount: after.rowCount, coveredOldZoneRecords: covered, completedAt: at))
        } catch {
            return .failed("save.\((error as? CKError)?.code.rawValue ?? -1)")
        }
        return .wrote(at: at)
    }

    /// Nil when the start's legacy-delete tombstones are all acknowledged in
    /// the new zone (or a row is live again under the id); asking queues
    /// any not yet sent (`CloudSyncEngine.tombstoneLegacyDeletes`).
    private func standingUploaded(
        _ standing: [SyncRowKey], tombstones: @Sendable ([SyncRowKey]) async throws -> LegacyDeleteTombstones
    ) async -> Outcome? {
        guard !standing.isEmpty else { return nil }
        guard let status = try? await tombstones(standing) else { return .failed("tombstones") }
        return status.pending == 0 ? nil : .waiting(.deletesNotUploaded)
    }

    /// Saves the marker again (`MigrationCloudState.markerRepair`): it went
    /// missing after the handoff was done.
    func resaveMarker(rowCount: Int, completedAt: Date, runID: String?) async -> Bool {
        do {
            try await store.save(MigrationHandoff.records(
                runID: runID ?? "resaved", rowCount: rowCount, coveredOldZoneRecords: 0, completedAt: completedAt))
            return true
        } catch {
            return false
        }
    }

    /// Nil when every unsent legacy delete has an acknowledged tombstone in
    /// the new zone (or a live twin keeps its id, or the record left the old
    /// zone); else why the handoff waits.
    func settle(
        _ deletes: [OldZoneEvidenceRecord], account: String,
        tombstones: @Sendable ([SyncRowKey]) async throws -> LegacyDeleteTombstones
    ) async -> Outcome? {
        // Natural-key and singleton rows take ids of their own: no record
        // name follows from the old one (their deletes stay covered as before).
        let candidates = deletes.compactMap { record in
            LegacyCloudZone.syncEntity(forRecordType: record.recordType).map { (record, $0) }
        }
        guard !candidates.isEmpty else { return nil }
        let ids = await deleteIDs.rowIDs(of: candidates.map(\.0.recordName))
        var keys: [SyncRowKey] = []
        var unresolved = 0
        for (record, entity) in candidates {
            switch ids[record.recordName] {
            case .id(let id, let tag)?:
                // Only the id of the very version the legacy store deleted:
                // a version changed since may carry another id.
                guard let tag, tag == record.changeTag else { return .failed("deleteIDs.changed") }
                keys.append(SyncRowKey(entity: entity, id: id))
            case .gone?: break
            case .unreadable?: unresolved += 1
            case .failed(let code)?: return .failed("deleteIDs.\(code)")
            case nil: return .failed("deleteIDs.missing")
            }
        }
        if unresolved > 0 { return .gap(OldZoneCoverage.Gap(unresolvedDeletes: unresolved)) }
        // The ids came from the account's old zone: still this account.
        guard await currentAccount() == account else { return .waiting(.accountMismatch) }
        guard !keys.isEmpty else { return nil }
        guard let status = try? await tombstones(keys) else { return .failed("tombstones") }
        return status.pending == 0 ? nil : .waiting(.deletesNotUploaded)
    }

    private func currentAccount() async -> String? {
        try? await accounts.currentUserRecordName()
    }
}

// MARK: - Legacy deletes before the first sync

/// The legacy store's unsent deletes (`needsCloudDelete`, no legacy row
/// left) become generation-0 tombstones before this account's engine first
/// starts, so a copy another device uploaded to the new zone first loses to
/// them when it is fetched, instead of coming back. Which ids a migrated
/// twin keeps is decided here, from the store as the migration left it,
/// never from a store a fetch has written to. The handoff's own check
/// (`MigrationHandoffEvaluator.settle`) later uploads and confirms them.
nonisolated enum LegacyDeleteIntent {
    enum Outcome: Sendable, Equatable {
        /// Nothing to do for this store and account (or it was done).
        case notNeeded
        case established(MigrationCloudState.LegacyDeletes)
        /// The old zone or the store could not be read: the engine waits.
        case retryLater(String)
        /// Definitely unknowable (recorded in `legacyDeletesUnknown`): sync
        /// goes on without them.
        case unknown(MigrationCloudState.LegacyDeletesUnknown)
    }

    /// This process: a decode failure seen at an earlier launch counts twice.
    static let launchID = UUID()

    /// The deletes to stand for: in the old zone, deleted by the legacy store
    /// and never sent.
    static func pending(_ evidence: [OldZoneEvidenceRecord]) -> [(record: OldZoneEvidenceRecord, entity: String)] {
        evidence.compactMap { record in
            guard record.isInOldZone, !record.rowExists, record.needsCloudDelete, record.changeTag != nil,
                  let entity = LegacyCloudZone.syncEntity(forRecordType: record.recordType) else { return nil }
            return (record, entity)
        }
    }

    /// What a wipe's retirement keeps of them: record name, type and change
    /// tag (`MigrationCloudState.pendingLegacyDeletes`).
    static func retained(_ evidence: [OldZoneEvidenceRecord]) -> [OldZoneEvidenceRecord] {
        pending(evidence).map { record, _ in
            OldZoneEvidenceRecord(
                recordName: record.recordName, recordType: record.recordType, entity: "", pk: 0,
                changeTag: record.changeTag, zoneName: record.zoneName, rowExists: false, needsUpload: false,
                needsCloudDelete: true)
        }
    }

    /// The journalled intents (`MigrationCloudState.legacyDeleteJournal`)
    /// whose row is absent stand: a missing tombstone is written at
    /// generation 0, as `establish` would have, and one already there (at any
    /// generation) stays. A row present again (restored since) is a twin and
    /// stands for nothing. Returns the keys that stand; throws when the store
    /// can't be read or written, the batch still stale after three tries.
    static func replay(_ keys: [SyncRowKey], account: String, store: any SyncStore) async throws -> [SyncRowKey] {
        for _ in 0..<3 {
            do {
                // As of before the reads: a local change to one of these rows
                // after them makes the batch stale.
                let seq = try store.latestChangeSeq()
                let wipe = try store.committedWipeID()
                let rows = try store.rows(keys)
                let tombstones = try store.tombstones(keys)
                let standing = keys.filter { rows[$0] == nil }
                var batch = SyncRemoteBatch()
                batch.deletes = standing.filter { tombstones[$0] == nil }.map { SyncTombstone(key: $0, generation: 0) }
                if !batch.deletes.isEmpty {
                    batch.basedOnSeq = seq
                    batch.basedOnWipeID = .some(wipe)
                    try await store.applyRemote(
                        batch, scope: SyncScope(userRecordName: account, zoneName: SyncRecordNaming.zoneName))
                }
                return standing
            } catch SyncStoreError.staleBatch {
                continue
            }
        }
        throw SyncStoreError.staleBatch
    }

    /// The deletes can't be read and nothing kept them. Possibly passing (data
    /// protection before the first unlock, I/O): nothing starts, a fetch
    /// could bring back a row the old app deleted. Definitely unknowable (a
    /// file read whole that fails to decode at two launches, or one confirmed
    /// gone): recorded, and sync goes on without them (council, 2026-12-06).
    /// The old zone is never diffed against the store instead.
    @MainActor
    private static func unreadable(
        facts: MigrationCloudFacts, saved: MigrationCloudState, gate: any MigrationSyncGate, account: String,
        store: any SyncStore, launch: UUID
    ) async -> Outcome {
        if let unknown = saved.legacyDeletesUnknown {
            return await proceedUnknown(unknown, gate: gate, account: account, store: store)
        }
        guard let file = facts.evidenceFile else { return .retryLater(evidenceUnreadable) }
        let inspected = await Task.detached(priority: .utility) { OldZoneEvidenceRecord.inspect(file) }.value
        var state = gate.loadCloudState()
        let unknown: MigrationCloudState.LegacyDeletesUnknown
        switch inspected {
        case .unreadable, .absent:
            // A file gone while state.json still reads may be passing (a
            // restore in progress); only a wipe's retirement or a rebuilt
            // record makes its absence final (and records it).
            return .retryLater(evidenceUnreadable)
        case .readable:
            // Readable since the first look: the next start reads it.
            return .retryLater("evidenceReadable")
        case .corrupt(let size, let sha):
            let previous = state.evidenceDecodeFailure
            guard let seen = previous, seen.launch != launch, seen.fileSize == size, seen.sha256 == sha else {
                if previous?.fileSize != size || previous?.sha256 != sha {
                    state.evidenceDecodeFailure = .init(launch: launch, fileSize: size, sha256: sha)
                    // Unsaved, the next launch only sees it for the first time.
                    try? gate.saveCloudState(state)
                }
                return .retryLater(evidenceCorrupt)
            }
            unknown = .init(reason: .evidenceCorrupt, fileSize: size, sha256: sha)
        }
        state.legacyDeletesUnknown = unknown
        // Durable before anything proceeds (`saveCloudState` also writes it to store_meta).
        do { try gate.saveCloudState(state) } catch { return .retryLater("saveCloudState") }
        return await proceedUnknown(unknown, gate: gate, account: account, store: store)
    }

    /// Sync goes on without the unknowable deletes, but never without the
    /// intents this account journalled (`legacyDeleteJournal`): they are
    /// replayed first, and stay journalled as standing tombstones to upload
    /// (`CloudSyncController.standing`).
    @MainActor
    private static func proceedUnknown(
        _ unknown: MigrationCloudState.LegacyDeletesUnknown, gate: any MigrationSyncGate, account: String,
        store: any SyncStore
    ) async -> Outcome {
        if let journalled = gate.loadCloudState().legacyDeleteJournal?[account], !journalled.isEmpty {
            do {
                _ = try await replay(journalled, account: account, store: store)
            } catch {
                return .retryLater("replay.\(error)")
            }
        }
        return .unknown(unknown)
    }

    /// `.retryLater`'s reason when the file read whole but did not decode.
    static let evidenceCorrupt = "evidenceCorrupt"

    /// `.retryLater`'s reason when the deletes cannot be read.
    static let evidenceUnreadable = "evidenceUnreadable"

    /// Whether the start for `account` must establish them first. Any start
    /// the account policy let through (one the user confirmed included):
    /// each delete stands only for the very version the account's old zone
    /// still holds, so another account's zone yields none.
    static func isDue(facts: MigrationCloudFacts, state: MigrationCloudState, account: String) -> Bool {
        guard facts.origin == .legacyStore, case .records? = facts.evidence, state.legacyDeletes?.account != account,
              !(state.handoff ?? facts.initialHandoff).isFinal else { return false }
        return true
    }

    /// Resolves the deleted records' row ids in the old zone and writes the
    /// tombstones (one store transaction, origin remote: the engine sends
    /// them when the handoff asks, or at once if a fetched copy meets one).
    /// `journal` saves the keys durably right before their tombstones are
    /// written (a throw writes nothing).
    static func establish(
        _ evidence: [OldZoneEvidenceRecord], account: String, accounts: any CloudAccountReading,
        deleteIDs: any LegacyRecordIDResolving, store: any SyncStore, now: Date = .now,
        journal: @MainActor ([SyncRowKey]) throws -> Void = { _ in }
    ) async -> Outcome {
        let pending = pending(evidence)
        var result = MigrationCloudState.LegacyDeletes(account: account, at: now, tombstoned: 0, keptTwins: 0, deferred: 0)
        guard !pending.isEmpty else { return .established(result) }
        let ids = await deleteIDs.rowIDs(of: pending.map(\.record.recordName))
        var keys: [SyncRowKey] = []
        for (record, entity) in pending {
            switch ids[record.recordName] {
            case .id(let id, let tag)?:
                // Only the version the legacy store deleted: the handoff
                // check decides a record changed since.
                if let tag, tag == record.changeTag {
                    keys.append(SyncRowKey(entity: entity, id: id))
                } else {
                    result.deferred += 1
                }
            case .gone?, .unreadable?:
                result.deferred += 1
            case .failed(let code)?:
                return .retryLater("deleteIDs.\(code)")
            case nil:
                return .retryLater("deleteIDs.missing")
            }
        }
        guard !keys.isEmpty else { return .established(result) }
        // The ids came from the signed-in account's old zone: still this one.
        guard (try? await accounts.currentUserRecordName()) == account else { return .retryLater("accountMismatch") }
        let decidedBefore = result
        for _ in 0..<3 {
            result = decidedBefore
            do {
                // As of before the reads: a local change (a restore) to one
                // of these rows after them makes the batch stale.
                let seq = try store.latestChangeSeq()
                let wipe = try store.committedWipeID()
                // Every table's, a wipe's too (maybe one committed while the
                // ids were read): a delete intent agrees with the wipe, and a
                // wiped row's copy another device uploaded must not come back.
                let rows = try store.rows(keys)
                let tombstones = try store.tombstones(keys)
                var batch = SyncRemoteBatch()
                var standing: [SyncRowKey] = []
                for key in keys {
                    if rows[key] != nil {
                        result.keptTwins += 1
                    } else {
                        result.tombstoned += 1
                        standing.append(key)
                        // Generation 0, a migrated row's: it wins over a copy
                        // at that generation, on either side.
                        if tombstones[key] == nil { batch.deletes.append(SyncTombstone(key: key, generation: 0)) }
                    }
                }
                if !batch.deletes.isEmpty {
                    do {
                        try await journal(batch.deletes.map(\.key))
                    } catch {
                        return .retryLater("journal")
                    }
                    batch.basedOnSeq = seq
                    batch.basedOnWipeID = .some(wipe)
                    try await store.applyRemote(
                        batch, scope: SyncScope(userRecordName: account, zoneName: SyncRecordNaming.zoneName))
                }
                result.standing = standing
                return .established(result)
            } catch SyncStoreError.staleBatch {
                continue
            } catch {
                return .retryLater("store.\(error)")
            }
        }
        return .retryLater("store.stale")
    }

    /// The start's step (`CloudSyncController.start`), before the engine
    /// exists: saves the run's proof for the tables a wipe keeps
    /// (`MigrationCloudState.keptTableProof`), then establishes the deletes
    /// when due and records it. `.retryLater` keeps the engine from starting.
    /// From the run's files or, once a wipe's retirement removed them, from
    /// the copy of the deletes it kept (`pendingLegacyDeletes`); without
    /// either nothing starts (`.retryLater`).
    @MainActor
    static func establishIfDue(
        gate: (any MigrationSyncGate)?, account: String, accounts: any CloudAccountReading,
        deleteIDs: any LegacyRecordIDResolving, store: any SyncStore, launch: UUID = launchID
    ) async -> Outcome {
        guard let gate, let facts = gate.cloudFacts else { return .notNeeded }
        let initial = gate.loadCloudState()
        let needsKeptProof = MigrationHandoff.needsKeptProof(facts: facts, state: initial)
        let due = isDue(facts: facts, state: initial, account: account)
        guard needsKeptProof || due else { return .notNeeded }
        // The run's files can be large: read off the main actor.
        let read = await Task.detached(priority: .utility, operation: {
            MigrationHandoffEvaluator.proof(for: facts)
        }).value
        let evidence: [OldZoneEvidenceRecord]
        if let proof = read {
            if needsKeptProof {
                var state = gate.loadCloudState()
                if state.keptTableProof == nil {
                    state.keptTableProof = MigrationHandoff.keptProof(from: proof)
                    // Unsaved, a later wipe's handoff counts these tables' records as gaps.
                    try? gate.saveCloudState(state)
                }
            }
            guard due, case .evidence(let all) = proof else { return .notNeeded }
            evidence = all
        } else {
            // Only C's copy was wanted: its handoff fails closed on its own.
            guard due else { return .notNeeded }
            // Gone or unreadable. A wipe's retirement saved the deletes into
            // state.json before it removed the files, maybe after the state
            // above was read.
            let saved: MigrationCloudState
            do {
                saved = try gate.reloadCloudState()
            } catch {
                // Not knowing whether they were kept: never fetch without them.
                return .retryLater("reloadCloudState")
            }
            guard isDue(facts: facts, state: saved, account: account) else { return .notNeeded }
            // The kept tables' part (`keptTableProof`) never stands for every
            // delete, a wipe's or not: the wiped tables' deletes stand too.
            guard let kept = saved.pendingLegacyDeletes else {
                return await unreadable(
                    facts: facts, saved: saved, gate: gate, account: account, store: store, launch: launch)
            }
            evidence = kept
        }
        let outcome = await establish(
            evidence, account: account, accounts: accounts, deleteIDs: deleteIDs, store: store,
            journal: { keys in
                var state = gate.loadCloudState()
                var journal = state.legacyDeleteJournal ?? [:]
                let journalled = journal[account] ?? []
                journal[account] = journalled + keys.filter { !journalled.contains($0) }
                state.legacyDeleteJournal = journal
                try gate.saveCloudState(state)
            })
        guard case .established(var done) = outcome else { return outcome }
        // An earlier attempt's intents, journalled before its tombstones were
        // written: a crash or a failed write (a full disk) may have kept them
        // from committing, and their records may have left the old zone since
        // (resolved `.gone` now). They are replayed before anything is
        // recorded, so the journal goes only once they are durable.
        var state = gate.loadCloudState()
        if let journalled = state.legacyDeleteJournal?[account] {
            let known = Set(done.standing ?? [])
            let earlier = journalled.filter { !known.contains($0) }
            if !earlier.isEmpty {
                do {
                    done.standing = (done.standing ?? []) + (try await replay(earlier, account: account, store: store))
                } catch {
                    return .retryLater("replay.\(error)")
                }
            }
        }
        // The account may have changed while the old zone was read.
        state = gate.loadCloudState()
        guard isDue(facts: facts, state: state, account: account) else { return .notNeeded }
        var journal = state.legacyDeleteJournal ?? [:]
        // Another account's standing tombstones stay owed: its next start
        // takes them back from the journal, whatever its old zone lists then.
        if let previous = state.legacyDeletes, previous.account != account, let owed = previous.standing, !owed.isEmpty {
            let journalled = journal[previous.account] ?? []
            journal[previous.account] = journalled + owed.filter { !journalled.contains($0) }
        }
        // This account's are recorded now; another's stay until its own start.
        journal[account] = nil
        state.legacyDeleteJournal = journal.isEmpty ? nil : journal
        state.legacyDeletes = done
        do { try gate.saveCloudState(state) } catch { return .retryLater("saveCloudState") }
        return .established(done)
    }
}

// MARK: - Row ids of deleted legacy records

/// What a legacy record's row id is, read from the old zone.
nonisolated enum LegacyRecordID: Sendable, Equatable {
    /// The row id, and the change tag of the version it was read from.
    case id(UUID, changeTag: String?)
    /// The record is no longer in the old zone: nothing to stand for.
    case gone
    /// The record has no readable `CD_id`.
    case unreadable
    /// The read failed: try again later.
    case failed(code: Int)
}

/// Reads the row ids (`CD_id`) of old-zone records, read-only.
nonisolated protocol LegacyRecordIDResolving: Sendable {
    func rowIDs(of recordNames: [String]) async -> [String: LegacyRecordID]
}

nonisolated struct CloudKitLegacyRecordIDResolver: LegacyRecordIDResolving {
    static let idField = "CD_id"
    let database: CKDatabase

    init(database: CKDatabase = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
        .privateCloudDatabase) {
        self.database = database
    }

    func rowIDs(of recordNames: [String]) async -> [String: LegacyRecordID] {
        var result: [String: LegacyRecordID] = [:]
        for start in stride(from: 0, to: recordNames.count, by: 200) {
            let chunk = recordNames[start..<min(start + 200, recordNames.count)]
            let ids = chunk.map { CKRecord.ID(recordName: $0, zoneID: LegacyCloudZone.zoneID) }
            do {
                let fetched = try await database.records(for: ids, desiredKeys: [Self.idField])
                for id in ids {
                    switch fetched[id] {
                    case .success(let record)?: result[id.recordName] = Self.rowID(in: record)
                    case .failure(let error)?: result[id.recordName] = Self.outcome(after: error)
                    case nil: result[id.recordName] = .failed(code: -1)
                    }
                }
            } catch {
                for id in ids { result[id.recordName] = Self.outcome(after: error) }
            }
        }
        return result
    }

    /// Core Data writes a UUID attribute as its string; data is accepted too.
    static func rowID(in record: CKRecord) -> LegacyRecordID {
        let tag = record.recordChangeTag
        switch record[idField] {
        case let text as String: return UUID(uuidString: text).map { .id($0, changeTag: tag) } ?? .unreadable
        case let uuid as NSUUID: return .id(uuid as UUID, changeTag: tag)
        case let data as Data where data.count == 16:
            return .id(data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }, changeTag: tag)
        default: return .unreadable
        }
    }

    static func outcome(after error: any Error) -> LegacyRecordID {
        guard let error = error as? CKError else { return .failed(code: -1) }
        switch error.code {
        case .unknownItem, .zoneNotFound, .userDeletedZone: return .gone
        default: return .failed(code: error.code.rawValue)
        }
    }
}
