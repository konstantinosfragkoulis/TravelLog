//
//  AccountOwnership.swift
//  TravelLog
//
//  Which iCloud account a migrated store belongs to, decided once after the
//  update activates the store and before the sync engine first starts. A
//  store the old app mirrored carries the record names of its old-zone
//  records; finding a sample of them in the signed-in account's old zone
//  proves that account synced this store. A store that never mirrored is
//  local-only and may sync to whichever account the user enables, as
//  today. Everything else (unreadable evidence, metadata without records,
//  a sample the account does not hold) never authorizes an upload by itself:
//  the user confirms the account first, through the existing account-change
//  prompt. A network failure leaves the decision open and the engine
//  stopped. Reads run files and CloudKit metadata only, so it outlives the
//  legacy reader.
//

import CloudKit
import CryptoKit
import Foundation

nonisolated enum AccountOwnership {

    enum State: String, Codable, Sendable, CaseIterable {
        /// The store never mirrored (or holds no rows): nothing to own.
        case provenLocalOnly
        /// The signed-in account's old zone holds sampled records.
        case sampledMatch
        /// None of the sampled records is in the signed-in account.
        case sampledNoMatch
        /// The evidence cannot say (unreadable, metadata without records,
        /// records without a readable change tag).
        case unknown
        /// The check failed (network, account): decide again later.
        case undecided
        /// Filled from this account's old zone.
        case ownerCurrent
        /// A store an earlier run of this build already used.
        case unchanged
    }

    /// The decision, persisted with the migration state.
    struct Record: Codable, Sendable, Equatable {
        var state: State
        /// The account a sampled, hydrated or undecided decision is about;
        /// nil for decisions that hold for any account.
        var accountRecordName: String?
        var sampled = 0
        var matched = 0
        var decidedAt: Date

        /// States a handoff may follow (plan 1.9 item 6 (a)).
        var authorizesHandoff: Bool {
            switch state {
            case .provenLocalOnly, .sampledMatch, .ownerCurrent: true
            case .sampledNoMatch, .unknown, .undecided, .unchanged: false
            }
        }
    }

    /// The previous-user value that makes the account policy ask before any
    /// upload (`CloudSyncAccountPolicy`): no account is ever named this.
    static let sentinel = "legacy-unverified"

    static let sampleLimit = 20

    /// Where the store came from, as far as ownership goes.
    enum Source: Sendable, Equatable {
        /// A local legacy store, its evidence summary and the run's evidence file.
        case legacyStore(OldZoneEvidenceSummary, evidenceFile: URL?)
        /// Filled from `account`'s old zone.
        case hydration(account: String)
        /// A store this build already used before (state.json absent).
        case adoptedExisting
        /// Activated empty: a fresh install, or continued without older trips
        /// or without iCloud data.
        case empty
    }

    /// What looking up sampled record names in the old zone found.
    struct LookupResult: Sendable, Equatable {
        var found: Set<String> = []
        var missing: Set<String> = []
        /// Names whose lookup failed (neither found nor proven missing).
        var failed = 0
    }

    // MARK: Decision

    /// Decides for `account` (the signed-in user's record name).
    /// `keptSample` is the run's sample a wipe's retirement kept
    /// (`MigrationCloudState.ownershipSample`), used once the evidence file
    /// is gone.
    static func decide(
        source: Source, account: String, lookup: some OldZoneRecordLookup, keptSample: [String]? = nil,
        now: Date = .now
    ) async -> Record {
        switch source {
        case .empty:
            return Record(state: .provenLocalOnly, decidedAt: now)
        case .adoptedExisting:
            return Record(state: .unchanged, decidedAt: now)
        case .hydration(let owner):
            return Record(state: .ownerCurrent, accountRecordName: owner, decidedAt: now)
        case .legacyStore(let evidence, let file):
            switch evidence {
            case .noMirroringTables, .noRecordMetadata(entityRowCount: 0):
                return Record(state: .provenLocalOnly, decidedAt: now)
            case .noRecordMetadata, .unreadable:
                return Record(state: .unknown, decidedAt: now)
            case .records:
                let sample: [String]
                if let file, let records = try? OldZoneEvidenceRecord.read(from: file) {
                    sample = sampleCandidates(records)
                } else if let keptSample {
                    sample = keptSample
                } else {
                    return Record(state: .unknown, decidedAt: now)
                }
                guard !sample.isEmpty else { return Record(state: .unknown, decidedAt: now) }
                let result = await lookup.lookup(recordNames: sample)
                return Record(
                    state: classify(sampleSize: sample.count, result),
                    accountRecordName: account, sampled: sample.count, matched: result.found.count, decidedAt: now)
            }
        }
    }

    /// Up to `limit` record names the old zone should hold if this account
    /// synced the store: mirrored into the old zone, of a released type, and
    /// carrying a change tag (a server version existed). Sorted by name and
    /// evenly strided, so the sample is the same on every attempt.
    static func sampleCandidates(_ evidence: [OldZoneEvidenceRecord], limit: Int = sampleLimit) -> [String] {
        let names = Set(evidence.lazy
            .filter { $0.isInOldZone && $0.changeTag != nil && LegacyCloudZone.isKnownRecordType($0.recordType) }
            .map(\.recordName)).sorted()
        guard names.count > limit else { return names }
        return (0..<limit).map { names[$0 * names.count / limit] }
    }

    /// One hit proves the account (Core Data's record names are random, and
    /// a later delete explains a miss). No hit with a failed lookup proves
    /// nothing either way.
    static func classify(sampleSize: Int, _ result: LookupResult) -> State {
        guard sampleSize > 0 else { return .unknown }
        if !result.found.isEmpty { return .sampledMatch }
        return result.failed > 0 ? .undecided : .sampledNoMatch
    }

    // MARK: Authorization

    enum Authorization: Sendable, Equatable {
        case start
        /// The user confirms the signed-in account first.
        case needsConfirmation
        /// No usable decision yet: the engine stays stopped.
        case notReady
    }

    /// Whether the stored decision must be made (again) for `account`: there
    /// is none, the last attempt failed, or it is about another account and
    /// no engine start has used it yet (the previous user is still unset or
    /// the sentinel). Once a signed-in user is recorded the account policy rules.
    static func needsDecision(_ record: Record?, account: String, lastSyncedUser: String?) -> Bool {
        guard let record else { return true }
        if record.state == .undecided { return true }
        if let bound = record.accountRecordName, bound != account, isUnclaimed(lastSyncedUser) { return true }
        return false
    }

    /// An account change: a decision about another account that no start
    /// has used is dropped, to be made again for the new one.
    static func invalidated(_ record: Record?, newAccount: String?, lastSyncedUser: String?) -> Record? {
        guard let record, let bound = record.accountRecordName else { return record }
        guard bound != newAccount, isUnclaimed(lastSyncedUser) else { return record }
        return nil
    }

    /// The previous-user value to write before starting, nil to leave it.
    /// Never overwrites a signed-in user: that one is the account policy's.
    static func seededLastUser(for record: Record, account: String, lastSyncedUser: String?) -> String? {
        guard isUnclaimed(lastSyncedUser) else { return nil }
        switch record.state {
        case .sampledMatch, .ownerCurrent:
            return record.accountRecordName == account ? account : (lastSyncedUser == nil ? sentinel : nil)
        case .sampledNoMatch, .unknown:
            return lastSyncedUser == nil ? sentinel : nil
        case .provenLocalOnly, .undecided, .unchanged:
            return nil
        }
    }

    /// Whether the engine may start for `account`, given the decision and the
    /// previous user (after seeding). Unknown and unmatched evidence starts
    /// only once the user adopted this account (`adoptCurrentAccount` records
    /// it as the previous user); an unset previous user never authorizes them.
    static func authorize(_ record: Record?, account: String, lastSyncedUser: String?) -> Authorization {
        guard let record else { return .notReady }
        switch record.state {
        case .undecided:
            return .notReady
        case .provenLocalOnly, .unchanged:
            return CloudSyncAccountPolicy.decide(currentUser: account, lastSyncedUser: lastSyncedUser) == .start
                ? .start : .needsConfirmation
        case .sampledMatch, .ownerCurrent:
            if lastSyncedUser == account { return .start }
            return isUnclaimed(lastSyncedUser) && record.accountRecordName == account ? .start : .needsConfirmation
        case .sampledNoMatch, .unknown:
            return lastSyncedUser == account ? .start : .needsConfirmation
        }
    }

    private static func isUnclaimed(_ lastSyncedUser: String?) -> Bool {
        lastSyncedUser == nil || lastSyncedUser == sentinel
    }
}

// MARK: - Migration state the sync layer keeps

/// The cloud part of the migration state, stored by the launch coordinator
/// in state.json (`MigrationSyncGate`).
nonisolated struct MigrationCloudState: Codable, Sendable, Equatable {
    var ownership: AccountOwnership.Record?
    var handoff: MigrationHandoff.State?
    /// Migrated rows iCloud replaced on first contact (`FirstContactDivergence`).
    var divergence: Divergence?
    /// The one look in iCloud for a store that activated empty without an
    /// account (`MigrationStartCheck`); nil until it was made.
    var emptyStoreRecheck: EmptyStoreRecheck?
    /// The legacy store's unsent deletes, made tombstones here before the
    /// first sync (`LegacyDeleteIntent`); nil until then.
    var legacyDeletes: LegacyDeletes?
    /// The account whose new zone the done handoff's marker was written to.
    var handoffAccount: String?
    /// The done handoff's marker is missing (a zone reset took it): it is
    /// saved again (`MigrationHandoffEvaluator.resaveMarker`).
    var markerRepair: MarkerRepair?
    /// The run's proof for the tables Delete All Data keeps, saved at a sync
    /// start: a wipe retires the run's files, and the handoff after it still
    /// checks those tables (`MigrationHandoffEvaluator.evaluateAfterWipe`).
    var keptTableProof: KeptTableProof?
    /// The record names the ownership decision samples from the run's
    /// evidence (`AccountOwnership.sampleCandidates`), kept by a wipe's
    /// retirement with `keptTableProof`: a decision still to be made reads
    /// them once the evidence file is gone. Names only, looked up for
    /// existence: they bring nothing back.
    var ownershipSample: [String]?
    /// The legacy store's unsent deletes, every table's (record name, type
    /// and change tag only: `LegacyDeleteIntent.retained`), kept by a wipe's
    /// retirement for a start that has not established them yet. A delete
    /// intent agrees with the wipe: it can only delete the very version the
    /// legacy store deleted, never bring anything back.
    var pendingLegacyDeletes: [OldZoneEvidenceRecord]?
    /// The rows `LegacyDeleteIntent.establish` is about to tombstone, by
    /// account, saved before it writes them: a crash before `legacyDeletes`
    /// is saved still leaves them to upload (`LegacyDeletes.standing`).
    var legacyDeleteJournal: [String: [SyncRowKey]]?
    /// The legacy store's unsent deletes are definitely unknowable: sync went
    /// on without them (council, 2026-12-06). Set once, for every account,
    /// mirrored in `store_meta` so it outlives state.json; never cleared, and
    /// never read as "no deletes".
    var legacyDeletesUnknown: LegacyDeletesUnknown?
    /// The evidence file was read and failed to decode at a start: the same
    /// failure at a later launch makes the deletes unknowable.
    var evidenceDecodeFailure: EvidenceDecodeFailure?

    init(
        ownership: AccountOwnership.Record? = nil, handoff: MigrationHandoff.State? = nil,
        divergence: Divergence? = nil, emptyStoreRecheck: EmptyStoreRecheck? = nil,
        legacyDeletes: LegacyDeletes? = nil, handoffAccount: String? = nil, markerRepair: MarkerRepair? = nil,
        keptTableProof: KeptTableProof? = nil, ownershipSample: [String]? = nil,
        pendingLegacyDeletes: [OldZoneEvidenceRecord]? = nil, legacyDeletesUnknown: LegacyDeletesUnknown? = nil
    ) {
        self.ownership = ownership
        self.handoff = handoff
        self.divergence = divergence
        self.emptyStoreRecheck = emptyStoreRecheck
        self.legacyDeletes = legacyDeletes
        self.handoffAccount = handoffAccount
        self.markerRepair = markerRepair
        self.keptTableProof = keptTableProof
        self.ownershipSample = ownershipSample
        self.pendingLegacyDeletes = pendingLegacyDeletes
        self.legacyDeletesUnknown = legacyDeletesUnknown
    }

    /// This state with what a wipe's retirement saved into `saved` (state.json
    /// as it is now) outside sync's own saves. Those are set once and never
    /// cleared, so a state loaded earlier keeps them.
    func keepingRetirementCopies(of saved: MigrationCloudState?) -> MigrationCloudState {
        var merged = self
        if merged.keptTableProof == nil { merged.keptTableProof = saved?.keptTableProof }
        if merged.ownershipSample == nil { merged.ownershipSample = saved?.ownershipSample }
        if merged.pendingLegacyDeletes == nil { merged.pendingLegacyDeletes = saved?.pendingLegacyDeletes }
        if merged.legacyDeletesUnknown == nil { merged.legacyDeletesUnknown = saved?.legacyDeletesUnknown }
        return merged
    }

    /// The account the done handoff belongs to (older states: the ownership's).
    var doneHandoffAccount: String? {
        guard case .done? = handoff else { return nil }
        return handoffAccount ?? ownership?.accountRecordName
    }

    struct MarkerRepair: Codable, Sendable, Equatable {
        var account: String
        /// Raised by every loss noticed: a save repairs only the loss it saw.
        var generation: Int
    }

    struct KeptTableProof: Codable, Sendable, Equatable {
        /// A legacy store's evidence records of the kept tables.
        var evidence: [OldZoneEvidenceRecord]?
        /// A hydration's captured stamps of the kept tables.
        var capture: [String: OldZoneRecordStamp]?
    }

    struct LegacyDeletesUnknown: Codable, Sendable, Equatable {
        static let metaKey = "legacy_deletes_unknown"

        enum Reason: String, Codable, Sendable {
            /// The evidence file was read whole and failed to decode, at two
            /// launches (or at a wipe's retirement, which removes it).
            case evidenceCorrupt
            /// The evidence file was confirmed gone at a wipe's retirement,
            /// with nothing to keep of it.
            case evidenceGone
            /// state.json was rebuilt (`MigrationRunner.rebuiltRecord`) with
            /// the evidence and its copies confirmed gone.
            case stateRebuilt
        }

        var reason: Reason
        var at: Date
        /// The corrupt file's size and SHA-256 (hex), for the update report.
        var fileSize: Int?
        var sha256: String?

        init(reason: Reason, at: Date = .now, fileSize: Int? = nil, sha256: String? = nil) {
            self.reason = reason
            self.at = at
            self.fileSize = fileSize
            self.sha256 = sha256
        }

        static func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        var sqlValue: SQLValue {
            // Encoding plain fields cannot fail.
            .blob((try? JSONEncoder().encode(self)) ?? Data())
        }

        static func stored(in meta: StoreMetaSnapshot) -> Self? {
            guard case .blob(let data)? = meta.values[metaKey] else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        /// Into `store_meta`, once: a flag already there stays.
        func persist(in container: ModelContainer) throws {
            try container.database.write { db in
                _ = try db.run(
                    """
                    INSERT INTO "store_meta" ("key", "value") VALUES (?, ?)
                    ON CONFLICT ("key") DO NOTHING
                    """, [.text(Self.metaKey), sqlValue])
            }
        }
    }

    struct EvidenceDecodeFailure: Codable, Sendable, Equatable {
        /// The process that saw it (`LegacyDeleteIntent.launchID`).
        var launch: UUID
        var fileSize: Int
        var sha256: String
    }

    struct LegacyDeletes: Codable, Sendable, Equatable {
        /// The account whose old zone named the deleted records.
        var account: String
        var at: Date
        /// Tombstones written (or already there).
        var tombstoned: Int
        /// A row the migration kept holds the id (a twin): nothing deleted.
        var keptTwins: Int
        /// Left to the handoff's own check: the record left the old zone,
        /// changed since, or its id could not be read.
        var deferred: Int
        /// The rows the tombstones stand for. Uploaded from every sync start
        /// until acknowledged, and acknowledged before any handoff, whatever
        /// the old zone lists by then (`MigrationHandoffEvaluator.evaluate`).
        var standing: [SyncRowKey]? = nil
    }

    struct Divergence: Codable, Sendable, Equatable {
        var total: Int
        /// Not yet resolved by the user ("Use iCloud Versions").
        var unresolved: Int
        var resolvedAt: Date?
    }

    struct EmptyStoreRecheck: Codable, Sendable, Equatable {
        enum Outcome: String, Codable, Sendable {
            /// A migrated device already wrote the handoff: its data is in the new zone.
            case handoffExists
            /// The store held rows of its own by then: never replaced.
            case userRowsPresent
            /// The old zone was empty, retired or held nothing to fill from.
            case nothingToHydrate
            /// Filled from the old zone (the update replaced the store).
            case hydrated
        }
        var outcome: Outcome
        var at: Date
    }

    /// Legacy files (the legacy store, its v15 backup) may not be retired
    /// while a divergence is unresolved: they hold the replaced versions.
    var blocksLegacyRetirement: Bool { (divergence?.unresolved ?? 0) > 0 }
}

/// What the activated migration tells sync about the store's origin.
nonisolated struct MigrationCloudFacts: Sendable, Equatable {
    enum Origin: String, Codable, Sendable {
        /// Migrated from a local legacy store (App Group or app container).
        case legacyStore
        /// Filled from the old zone before activation.
        case hydration
        /// A store this build already used (no state.json, populated store).
        case adoptedExisting
        /// Activated empty: no legacy source and nothing to hydrate.
        case freshEmpty
        /// The user chose to continue without the older trips (failure view).
        case continuedWithoutOlderTrips
        /// The user chose to continue without the iCloud data (offline probe).
        case continuedWithoutICloudData
    }

    /// Why a store activated empty (`freshEmpty`, `continuedWithoutICloudData`).
    enum EmptyReason: String, Codable, Sendable {
        /// No iCloud account when the update looked.
        case noAccount
        /// A migrated device had already written the handoff.
        case handoffExists
        /// The old zone held nothing (or does not exist).
        case oldZoneEmpty
        /// The old zone was retired (a later release).
        case oldZoneRetired
        /// The user chose to continue without the iCloud data.
        case userContinued

        init(_ ineligible: HydrationProbe.Ineligible) {
            switch ineligible {
            case .noAccount: self = .noAccount
            case .handoffExists: self = .handoffExists
            case .oldZoneEmpty: self = .oldZoneEmpty
            case .oldZoneRetired: self = .oldZoneRetired
            }
        }
    }

    var origin: Origin
    /// Set by the update for an empty activation.
    var emptyReason: EmptyReason?
    var runID: String?
    /// `Application Support/LegacyMigration/runs/<runID>/`.
    var runDirectory: URL?
    /// The legacy store's mirroring evidence (`legacyStore` only).
    var evidence: OldZoneEvidenceSummary?
    /// The account the hydration read (`hydration` only).
    var hydrationAccount: String?

    init(
        origin: Origin, emptyReason: EmptyReason? = nil, runID: String? = nil, runDirectory: URL? = nil,
        evidence: OldZoneEvidenceSummary? = nil, hydrationAccount: String? = nil
    ) {
        self.origin = origin
        self.emptyReason = emptyReason
        self.runID = runID
        self.runDirectory = runDirectory
        self.evidence = evidence
        self.hydrationAccount = hydrationAccount
    }

    var evidenceFile: URL? {
        runDirectory?.appendingPathComponent(OldZoneEvidenceRecord.fileName)
    }

    /// The capture a hydration proved its mirror against.
    var hydrationCaptureFile: URL? {
        runDirectory?.appendingPathComponent(HydrationDriver.captureFileName)
    }

    var ownershipSource: AccountOwnership.Source {
        switch origin {
        case .legacyStore:
            // No summary recorded proves nothing.
            .legacyStore(evidence ?? .unreadable(reason: "missing"), evidenceFile: evidenceFile)
        case .hydration:
            // A hydration without its account cannot say whose data it is.
            hydrationAccount.map { .hydration(account: $0) } ?? .legacyStore(.unreadable(reason: "missing"), evidenceFile: nil)
        case .adoptedExisting:
            .adoptedExisting
        case .freshEmpty, .continuedWithoutOlderTrips, .continuedWithoutICloudData:
            .empty
        }
    }

    var handoffSource: MigrationHandoff.Source {
        switch origin {
        case .legacyStore: .legacyStore(evidence ?? .unreadable(reason: "missing"))
        case .hydration: .hydration
        case .adoptedExisting, .freshEmpty, .continuedWithoutOlderTrips, .continuedWithoutICloudData: .none
        }
    }

    /// The handoff state a run starts with.
    var initialHandoff: MigrationHandoff.State {
        handoffSource == .none ? .notApplicable : .pending
    }

    /// Activated empty only because no account was signed in: the old zone
    /// was never looked at, so the first sync start with an account looks
    /// once (`MigrationStartCheck`, `.rehydrate`).
    var mayHoldUnseenICloudData: Bool { origin == .freshEmpty && emptyReason == .noAccount }
}

// MARK: - Looking up sampled names

nonisolated protocol OldZoneRecordLookup: Sendable {
    func lookup(recordNames: [String]) async -> AccountOwnership.LookupResult
}

/// Looks sampled names up in the signed-in account's old zone, metadata only.
nonisolated struct CloudKitOldZoneRecordLookup: OldZoneRecordLookup {
    let database: CKDatabase

    init(database: CKDatabase = CKContainer(identifier: CloudSyncDefaultsKeys.cloudKitContainerIdentifier)
        .privateCloudDatabase) {
        self.database = database
    }

    func lookup(recordNames: [String]) async -> AccountOwnership.LookupResult {
        let ids = recordNames.map { CKRecord.ID(recordName: $0, zoneID: LegacyCloudZone.zoneID) }
        var result = AccountOwnership.LookupResult()
        do {
            let fetched = try await database.records(for: ids, desiredKeys: [])
            for id in ids {
                switch fetched[id] {
                case .success?: result.found.insert(id.recordName)
                case .failure(let error)?: Self.record(error, for: id.recordName, into: &result)
                case nil: result.failed += 1
                }
            }
        } catch {
            for id in ids {
                let inner = (error as? CKError)?.partialErrorsByItemID?[id] ?? error
                Self.record(inner, for: id.recordName, into: &result)
            }
        }
        return result
    }

    /// A missing record or zone proves absence; any other error proves nothing.
    static func record(_ error: any Error, for name: String, into result: inout AccountOwnership.LookupResult) {
        switch (error as? CKError)?.code {
        case .unknownItem?, .zoneNotFound?, .userDeletedZone?: result.missing.insert(name)
        default: result.failed += 1
        }
    }
}
