//
//  MigrationRun.swift
//  TravelLog
//
//  One migration run (plan 1.2-1.3): the phases from the closed legacy family
//  to an active, verified `TravelLog.sqlite`. Each phase is a function of the
//  previous phase's files in `LegacyMigration/runs/<runID>/`: it deletes its
//  own outputs, writes new ones durably, and only then records the next phase
//  in state.json. A crash anywhere re-runs the recorded phase; inputs that are
//  missing or no longer match what was recorded send the run back to the phase
//  that makes them. Nothing here writes, renames or opens the legacy family;
//  it is read with read(2) only. Activation never deletes a store: anything in
//  the final store's place is moved into the run's `replaced/` folder first.
//

import CryptoKit
import Foundation
import os

// MARK: - Run layout

nonisolated struct MigrationPaths: Sendable {
    /// `Application Support/LegacyMigration`.
    var root: URL
    /// `Application Support/TravelLog.sqlite` (the app container's configured URL).
    var finalStore: URL

    var runsDirectory: URL { root.appending(path: "runs", directoryHint: .isDirectory) }

    func run(_ id: UUID) -> MigrationRunFiles {
        Self.run(id, in: runsDirectory)
    }

    static func run(_ id: UUID, in runsDirectory: URL) -> MigrationRunFiles {
        MigrationRunFiles(directory: runsDirectory.appending(path: id.uuidString, directoryHint: .isDirectory))
    }
}

/// The files of one run. WP4's steps read and write these.
nonisolated struct MigrationRunFiles: Sendable {
    let directory: URL

    /// The closed copy of the legacy family, named `TravelLog.store*`
    /// whatever the source called it (never opened writable). Not
    /// `source/`: a hydration's mirror family lives there (WP6).
    var source: URL { directory.appending(path: "copy", directoryHint: .isDirectory) }
    /// WP6's hydration mirror family (`source/Mirror.store`).
    var hydrationMirror: URL { directory.appending(path: "source", directoryHint: .isDirectory) }
    var sourceStore: URL { source.appending(path: LegacyFamily.storeFileName) }
    var preManifest: URL { directory.appending(path: "manifest-pre", directoryHint: .isDirectory) }
    /// Written only for `.records` evidence (WP1).
    var mirrorEvidence: URL { directory.appending(path: "mirror-evidence.ndjson") }
    /// A second copy of `source/` that SwiftData migrates to V21.
    var migrated: URL { directory.appending(path: "migrated", directoryHint: .isDirectory) }
    var migratedStore: URL { migrated.appending(path: LegacyFamily.storeFileName) }
    var postManifest: URL { directory.appending(path: "manifest-post", directoryHint: .isDirectory) }
    /// The v15 document the builder writes (WP8's file name, so Settings can share it).
    var preUpdateBackup: URL { directory.appending(path: MigrationReceiptStore.preUpdateBackupFileName) }
    /// The builder's archive lines (duplicates, unselected titles), written
    /// by the build phase.
    var buildArchive: URL { directory.appending(path: "archive-build.ndjson") }
    /// `archive.ndjson` (WP4's `MigrationArchiveFile`): the builder's lines,
    /// then the importer's (unstorable values, WP3). Written by the import
    /// phase; the verifier reads it.
    var archive: URL { directory.appending(path: "archive.ndjson") }
    var staging: URL { directory.appending(path: "staging", directoryHint: .isDirectory) }
    var stagingStore: URL { staging.appending(path: "TravelLog.sqlite") }
    /// Stores moved out of the final store's place: never deleted here.
    var replaced: URL { directory.appending(path: "replaced", directoryHint: .isDirectory) }
}

// MARK: - Seams

/// The legacy reader (WP1's gateway), behind a protocol so tests can inject
/// faults and the removal release can drop the package.
nonisolated protocol LegacyStoreReading: Sendable {
    /// The store's schema version (14...21).
    func detectVersion(storeAt url: URL) throws(LegacyReadError) -> Int
    /// Writes the manifest directory; returns row counts per entity.
    func writeManifest(storeAt url: URL, version: Int, to directory: URL) throws(LegacyReadError) -> [String: Int]
    /// Migrates the working copy at `url` in place to V21.
    func migrateWorkingCopy(at url: URL) throws(LegacyReadError)
    /// The CloudKit mirroring evidence (the file only for `.records`).
    func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(LegacyReadError) -> OldZoneEvidenceSummary
}

nonisolated enum LegacyReadError: Error, Equatable, Sendable {
    /// Older than V14 or unknown hashes: fail closed (`unsupportedLegacyVersion`).
    case unknownSchema
    case retryable(domain: String, code: Int)
    case deterministic(domain: String, code: Int)
}

/// One entity/column a verifier found different (WP4's `MigrationMismatch`
/// without its count).
nonisolated struct MigrationReportedMismatch: Equatable, Sendable {
    var entity: String
    var column: String
}

/// What a WP4 step reports for the receipt.
nonisolated struct MigrationStepReport: Equatable, Sendable {
    var counts: [String: Int] = [:]
    var archivedByReason: [MigrationReceipt.ArchiveReason: Int] = [:]
    var duplicatesByEntity: [String: Int] = [:]
}

nonisolated enum MigrationStepError: Error, Sendable {
    case stageMismatch([MigrationReportedMismatch])
    case verifyMismatch([MigrationReportedMismatch])
    case unknownRecordType
    case deterministic(MigrationFailureCode)
    case retryable(domain: String, code: Int)
}

/// WP4's stage verifier, builder and verifier, behind one seam. Every
/// method is synchronous, runs off the main actor, and reads/writes only the
/// run's files. Outputs must be complete-or-absent and durable when the
/// method returns (the run fsyncs them again before advancing).
nonisolated protocol MigrationVerificationSteps: Sendable {
    /// Pre- vs post-manifest against the computed stage changes.
    func verifyStages(_ files: MigrationRunFiles, sourceVersion: Int) throws -> MigrationStepReport
    /// Writes `files.preUpdateBackup` (gzip v15) and `files.buildArchive`
    /// (the builder's `archive.ndjson` lines).
    func build(_ files: MigrationRunFiles, extras: BackupExtras) throws -> MigrationStepReport
    /// Verifies the closed staging store (read-only) against the expectation,
    /// both archives included.
    func verifyStaging(_ files: MigrationRunFiles) throws -> MigrationStepReport
}

/// Fails every run closed before anything is built (tests of the phases
/// up to the stage check).
nonisolated struct UnavailableVerificationSteps: MigrationVerificationSteps {
    func verifyStages(_ files: MigrationRunFiles, sourceVersion: Int) throws -> MigrationStepReport {
        throw MigrationStepError.deterministic(.pipelineUnavailable)
    }

    func build(_ files: MigrationRunFiles, extras: BackupExtras) throws -> MigrationStepReport {
        throw MigrationStepError.deterministic(.pipelineUnavailable)
    }

    func verifyStaging(_ files: MigrationRunFiles) throws -> MigrationStepReport {
        throw MigrationStepError.deterministic(.pipelineUnavailable)
    }
}

/// The last check right before activation (plan 1.10: a hydrated store
/// activates only while it is still the same account and no handoff
/// appeared). `.discard` drops the staged run; `.retry` doesn't activate yet.
nonisolated protocol ActivationGuarding: Sendable {
    func recheck(_ record: MigrationStateRecord) async -> HydrationProbe.Recheck
}

nonisolated struct AllowActivation: ActivationGuarding {
    func recheck(_ record: MigrationStateRecord) async -> HydrationProbe.Recheck { .proceed }
}

/// Production: WP6's recheck for hydrated runs; a local legacy store or an
/// empty store needs none.
nonisolated struct HydrationActivationGuard: ActivationGuarding {
    let services: any HydrationServices

    func recheck(_ record: MigrationStateRecord) async -> HydrationProbe.Recheck {
        guard record.source?.kind == .oldZoneMirror else { return .proceed }
        // A hydration without its account can't be proven: never activate it.
        guard let account = record.hydrationAccount else { return .discard(.accountChanged) }
        return await services.recheckBeforeActivation(hydratedAccount: account)
    }
}

// MARK: - Gateway adapter (removed with the package)

nonisolated struct GatewayLegacyReader: LegacyStoreReading {
    func detectVersion(storeAt url: URL) throws(LegacyReadError) -> Int {
        do {
            return try LegacyStoreGateway.detectVersion(storeAt: url).rawValue
        } catch {
            throw Self.map(error)
        }
    }

    func writeManifest(storeAt url: URL, version: Int, to directory: URL) throws(LegacyReadError) -> [String: Int] {
        guard let schema = LegacyStoreGateway.SchemaVersion(rawValue: version) else { throw .unknownSchema }
        do {
            let summary = try LegacyStoreGateway.writeManifest(storeAt: url, version: schema, to: directory)
            return Dictionary(summary.entities.map { ($0.name, $0.rowCount) }, uniquingKeysWith: +)
        } catch {
            throw Self.map(error)
        }
    }

    func migrateWorkingCopy(at url: URL) throws(LegacyReadError) {
        do {
            _ = try LegacyStoreGateway.migrateWorkingCopy(at: url)
        } catch {
            throw Self.map(error)
        }
    }

    /// The gateway's evidence decoded straight into WP6's type (same JSON).
    func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(LegacyReadError) -> OldZoneEvidenceSummary {
        let evidence: LegacyStoreGateway.MirroringEvidence
        do {
            evidence = try LegacyStoreGateway.mirroringEvidence(storeAt: url, to: fileURL)
        } catch {
            throw Self.map(error)
        }
        do {
            return try JSONDecoder().decode(OldZoneEvidenceSummary.self, from: JSONEncoder().encode(evidence))
        } catch {
            throw .deterministic(domain: "MirroringEvidence", code: 1)
        }
    }

    private static func map(_ failure: LegacyStoreGateway.Failure) -> LegacyReadError {
        if case .unknownSchema = failure { return .unknownSchema }
        let ns = failure as NSError
        return failure.isRetryable
            ? .retryable(domain: ns.domain, code: ns.code)
            : .deterministic(domain: ns.domain, code: ns.code)
    }
}

// MARK: - Budgets

/// Conservative per-phase time estimates from the family size (plan 1.2).
/// A phase starts only when the remaining background time covers it; the
/// foreground has no limit. Rates are several times the measured debug
/// throughput (WP1: ~52k rows, a few seconds per manifest).
nonisolated enum MigrationPhaseBudget {
    static func estimate(_ phase: MigrationStateRecord.Phase, familyBytes: Int64) -> TimeInterval {
        let megabytes = Double(max(familyBytes, 0)) / 1_000_000
        let secondsPerMegabyte: Double = switch phase {
        case .preflight: 0.05
        case .copy: 0.2
        case .preManifest: 1.5
        case .migrateCopy: 1.0
        case .postManifest: 1.5
        case .build: 1.5
        case .import: 2.0
        case .verify: 2.0
        case .activate: 0.2
        }
        let base: TimeInterval = phase == .preflight ? 3 : 8
        return base + secondsPerMegabyte * megabytes
    }
}

// MARK: - Outcomes

nonisolated enum MigrationRunOutcome: Equatable, Sendable {
    /// state.json says active with this store; the app container is not yet
    /// attached (`MigrationRunner.openActive`).
    case activated(storeID: UUID)
    case failed(MigrationStateRecord.Failure)
    /// The next phase did not fit the remaining background time.
    case paused(MigrationStateRecord.Phase)
    /// Cancelled between phases (background expiration).
    case interrupted(MigrationStateRecord.Phase)
    /// WP6's guard refused activation: the run was discarded.
    case discarded
    /// DEBUG: a simulated crash stopped the run.
    case crashed(MigrationFaultPoint)
    /// Activation failed after `activating` was recorded (or the state could
    /// not be reread): state.json is left as it is, and the next attempt
    /// resolves afresh, rolling forward (never a new run).
    case activationPending(MigrationStateRecord.Failure)
}

/// A run failure with what the receipt and state.json record.
nonisolated struct MigrationRunFailure: Error {
    var code: MigrationFailureCode
    var info: MigrationStateRecord.ErrorInfo?
    var mismatches: [MigrationReportedMismatch] = []
    /// Send the run back to this phase (inputs gone or changed) instead of failing.
    var restartAt: MigrationStateRecord.Phase?

    init(_ code: MigrationFailureCode, info: MigrationStateRecord.ErrorInfo? = nil,
         mismatches: [MigrationReportedMismatch] = [], restartAt: MigrationStateRecord.Phase? = nil) {
        self.code = code
        self.info = info
        self.mismatches = mismatches
        self.restartAt = restartAt
    }
}

// MARK: - Runner

/// Everything a run touches. Production values come from the coordinator.
nonisolated struct MigrationEnvironment: Sendable {
    var paths: MigrationPaths
    var locator: LegacySourceLocator
    var stateStore: MigrationStateStore
    var receipts: MigrationReceiptStore
    var legacy: any LegacyStoreReading
    var steps: any MigrationVerificationSteps
    var activationGuard: any ActivationGuarding
    var faults: MigrationFaults
    var deviceClass: MigrationReceipt.DeviceClass
    /// Bytes available for the run directory's volume.
    var freeSpace: @Sendable (URL) -> Int64?
    /// Preflight samples the family twice this far apart.
    var stabilityInterval: Duration
    /// What the pre-update backup carries besides the store (favourites,
    /// remembered countries, the Removed Trips queue, preferences), read as
    /// the Settings export reads them.
    var extras: @Sendable () async throws -> BackupExtras
    /// Tests point the strict importer's device state (reconciliation and
    /// alias defaults, the Removed Trips folder) at scratch locations.
    var prepareImporter: @Sendable (TripDataImporter) async -> Void
    /// Bytes writable right now, for telling a full device apart from other
    /// open failures at launch.
    var immediateFreeSpace: @Sendable (URL) -> Int64? = { MigrationEnvironment.immediateFreeSpace(at: $0) }

    static func freeSpace(at url: URL) -> Int64? {
        (try? existingFolder(containing: url).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// The nearest folder on the path that exists, so a volume reading works
    /// before the run directory is created.
    private static func existingFolder(containing url: URL) -> URL {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path(percentEncoded: false)), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        return probe
    }

    /// Bytes writable right now. The important-usage figure counts purgeable
    /// space the system could free on request, which SQLite's own writes
    /// never trigger, so a full device can still report gigabytes there.
    static func immediateFreeSpace(at url: URL) -> Int64? {
        guard let values = try? existingFolder(containing: url).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) else {
            return nil
        }
        let readings = [values.volumeAvailableCapacity.map(Int64.init), values.volumeAvailableCapacityForImportantUsage]
        return readings.compactMap { $0 }.min()
    }
}

/// The receipt the store itself carries (`store_meta.migration_receipt`):
/// which run produced it and that it was verified.
nonisolated struct MigrationStoreReceipt: Codable, Equatable, Sendable {
    static let metaKey = "migration_receipt"

    var runID: UUID
    var verified: Bool
    /// `migrated`, `empty` (fresh install / Continue Without Older Trips) or `mirror`.
    var kind: String

    init(runID: UUID, verified: Bool, kind: String) {
        self.runID = runID
        self.verified = verified
        self.kind = kind
    }

    init?(meta: StoreMetaSnapshot) {
        let data: Data
        switch meta.values[Self.metaKey] {
        case .text(let text)?: data = Data(text.utf8)
        case .blob(let blob)?: data = blob
        default: return nil
        }
        guard let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = decoded
    }

    var sqlValue: SQLValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return .text(String(decoding: data, as: UTF8.self))
    }
}

nonisolated struct StoreIdentityMismatch: Error {}

nonisolated final class MigrationRunner: Sendable {
    typealias Phase = MigrationStateRecord.Phase
    typealias Budget = @Sendable (Phase, Int64) async -> Bool

    let environment: MigrationEnvironment
    /// The app's store (detached until activation).
    let container: ModelContainer
    private let logger = Logger(subsystem: "com.travellog.app", category: "Migration")

    init(environment: MigrationEnvironment, container: ModelContainer) {
        self.environment = environment
        self.container = container
    }

    private var stateStore: MigrationStateStore { environment.stateStore }
    private var faults: MigrationFaults { environment.faults }
    private var fm: FileManager { .default }

    // MARK: Starting runs

    /// Records a new run (state.json first, then the receipt) and returns it.
    /// `kind == .none` makes an empty store (fresh install, Continue Without
    /// Older Trips): it starts at `import`.
    @discardableResult
    func startNewRun(kind: MigrationStateRecord.SourceKind, runID: UUID = UUID(),
                     continuedWithoutOlderTrips: Bool = false,
                     deferredProbe: Bool = false,
                     hydrationAccount: String? = nil,
                     emptyReason: MigrationCloudFacts.EmptyReason? = nil) throws -> MigrationStateRecord {
        // An unreadable state is never taken for "no state".
        let previous = try stateStore.load()
        if let previous, previous.state == .activating || previous.state == .active {
            // Never a new run over a store that is (or may be) published.
            throw MigrationRunFailure(.storeMissingOrMismatched)
        }
        var record = MigrationStateRecord(state: .pending)
        record.runID = runID
        record.phase = kind == .none ? .import : .preflight
        record.attempts = (previous?.attempts ?? 0) + 1
        record.source = MigrationStateRecord.Source(kind: kind, files: [], schemaVersion: nil)
        record.continuedWithoutOlderTrips = continuedWithoutOlderTrips
        record.deferredProbe = deferredProbe
        record.hydrationAccount = hydrationAccount
        record.emptyReason = emptyReason
        // Wipe retirement history outlives runs.
        record.retiredWipeID = previous?.retiredWipeID
        try stateStore.save(record)
        var receipt = MigrationReceipt(runID: runID, deviceClass: environment.deviceClass)
        receipt.attempts = record.attempts
        receipt.source = MigrationReceipt.Source(
            kind: kind.receiptKind, schemaVersion: nil, size: .under1MB,
            freeSpace: MigrationReceipt.SizeBucket(bytes: environment.freeSpace(environment.paths.root) ?? 0))
        try? environment.receipts.save(receipt)
        logger.info("Migration run started (source \(kind.rawValue, privacy: .public), attempt \(record.attempts, privacy: .public)).")
        return record
    }

    // MARK: Executing

    /// Runs the recorded run from its phase until it activates, fails,
    /// pauses for the budget or is cancelled. Writes the outcome to
    /// state.json (and the receipt) before returning.
    func execute(budget: Budget, progress: @Sendable (Phase) async -> Void,
                 stopBefore: Phase? = nil) async -> MigrationRunOutcome {
        guard var record = try? stateStore.load(), let runID = record.runID else {
            return .failed(.init(kind: .deterministic, code: .stateUnreadable, phase: nil))
        }
        if record.state == .active, let storeID = record.activatedStoreID {
            convergeReceipt(record)
            return .activated(storeID: storeID)
        }
        let files = environment.paths.run(runID)
        // The previous process died part way through a phase: count it.
        if let died = recordDeathInRunningPhase(runID: runID) {
            logger.notice("The migration process ended during \(died.rawValue, privacy: .public); resuming.")
        }
        // In-process, every way out clears the phase marker except a
        // simulated crash, which stands for the process dying.
        var processDied = false
        defer { if !processDied { endRunningPhase(runID: runID) } }
        var phase: Phase
        if record.state == .activating {
            phase = .activate
        } else {
            phase = validatedResumePhase(record, files: files)
            if record.state != .pending || record.phase != phase || record.failure != nil {
                record.state = .pending
                record.phase = phase
                record.failure = nil
                do { try stateStore.save(record) } catch {
                    return .failed(.init(kind: .retryable, code: .io, phase: phase))
                }
            }
        }

        /// Restarts asked for in this attempt, per phase restarted at.
        var restarts: [Phase: Int] = [:]
        while true {
            if Task.isCancelled {
                // The coordinator recorded the expiration when it cancelled.
                return .interrupted(phase)
            }
            // A rehydration's run stops verified before activation: the
            // coordinator swaps it in itself (`swapInRehydration`).
            if phase == stopBefore { return .paused(phase) }
            guard await budget(phase, record.source?.totalBytes ?? 0) else {
                return .paused(phase)
            }
            await progress(phase)
            let started = ContinuousClock.now
            // An expiry that came after the check above has been recorded:
            // stop rather than mark a phase it would count again.
            guard beginRunningPhase(phase, runID: runID) else { return .interrupted(phase) }
            do {
                if record.state == .activating {
                    let storeID = try await rollForward(record, files: files)
                    recordPhaseTime(phase, since: started, runID: runID)
                    if let activated = try? stateStore.load() { convergeReceipt(activated) }
                    logger.info("Migration run activated (rolled forward).")
                    return .activated(storeID: storeID)
                }
                record = try await run(phase, record: record, files: files)
                recordPhaseTime(phase, since: started, runID: runID)
                if record.state == .active, let storeID = record.activatedStoreID {
                    _ = try? environment.receipts.update { $0.outcome = .active; $0.verified = true; $0.clearError() }
                    logger.info("Migration run activated.")
                    return .activated(storeID: storeID)
                }
                guard let next = record.phase else { return .failed(.init(kind: .deterministic, code: .stateUnreadable)) }
                phase = next
            } catch let crash as MigrationSimulatedCrash {
                processDied = true
                return .crashed(crash.point)
            } catch let discard as ActivationDiscarded {
                _ = discard
                return .discarded
            } catch {
                var failure = classify(error, phase: phase)
                if let restart = failure.restartAt {
                    restarts[restart, default: 0] += 1
                }
                if let restart = failure.restartAt, restarts[restart, default: 0] > 1 {
                    // The same restart twice in one attempt: what makes the
                    // input fails the same way again. Stop and report it.
                    logger.error("Restarted at \(restart.rawValue, privacy: .public) twice in one attempt; failing.")
                    // A migrated copy that never reads back is deterministic;
                    // the rest keep their kind (the coordinator backs off).
                    failure = MigrationRunFailure(restart == .migrateCopy ? .corrupt : failure.code, info: failure.info)
                }
                if let restart = failure.restartAt {
                    // Inputs gone or changed: back to the phase that makes them.
                    logger.notice("Run inputs changed before \(phase.rawValue, privacy: .public); restarting at \(restart.rawValue, privacy: .public).")
                    record.phase = restart
                    record.state = .pending
                    // Only ever asked for before staging is published.
                    record.activatedStoreID = nil
                    record.receiptRunID = nil
                    // The reset is durable before anything is removed: an
                    // `activating` record must never outlive its staging.
                    do { try stateStore.save(record) } catch {
                        return fail(MigrationRunFailure(.io), phase: phase, record: record, error: error)
                    }
                    if restart == .preflight { clearRun(files) }
                    phase = restart
                    if failure.code.isRetryable, restart == .preflight {
                        // A changed source counts as a failed attempt: report it, then go on.
                        recordError(failure, phase: phase, runID: runID, error: error)
                    }
                    continue
                }
                return fail(failure, phase: phase, record: record, error: error)
            }
        }
    }

    private struct ActivationDiscarded: Error {}

    private func fail(_ failure: MigrationRunFailure, phase: Phase, record: MigrationStateRecord, error: Error)
        -> MigrationRunOutcome {
        let kind: MigrationStateRecord.FailureKind = failure.code.isRetryable ? .retryable : .deterministic
        let recorded = MigrationStateRecord.Failure(kind: kind, code: failure.code, phase: phase)
        // Once `activating` (or `active`) is durable, that record is the only
        // way back to the store: never overwrite it with a failure. The next
        // attempt rolls forward from it.
        // A state that cannot be read now is left as it is, too.
        let disk: MigrationStateRecord?
        do {
            disk = try stateStore.load()
        } catch {
            recordError(failure, phase: phase, runID: record.runID, error: error)
            logger.error("Could not reread the state after \(failure.code.rawValue, privacy: .public); left it untouched.")
            return .activationPending(recorded)
        }
        if let disk, disk.state == .activating || disk.state == .active {
            recordError(failure, phase: phase, runID: record.runID, error: error)
            logger.error("Activation stopped (\(failure.code.rawValue, privacy: .public)); kept the activating record.")
            return .activationPending(recorded)
        }
        var updated = record
        updated.state = .failed
        updated.phase = phase
        updated.failure = recorded
        updated.lastError = failure.info ?? Self.errorInfo(error, phase: phase)
        do {
            try stateStore.save(updated)
        } catch {
            logger.error("Could not record the run failure; the next launch resumes the phase.")
        }
        recordError(failure, phase: phase, runID: record.runID, error: error)
        logger.error("Migration run failed in \(phase.rawValue, privacy: .public): \(failure.code.rawValue, privacy: .public).")
        return .failed(recorded)
    }

    /// The phase to resume at: the recorded one, unless an input it needs is
    /// missing or no longer matches, in which case the earliest phase that
    /// makes it.
    func validatedResumePhase(_ record: MigrationStateRecord, files: MigrationRunFiles) -> Phase {
        let recorded = record.phase ?? .preflight
        guard record.source?.kind != MigrationStateRecord.SourceKind.none else {
            if recorded == .activate, !exists(files.stagingStore) { return .import }
            return recorded < .import ? .import : recorded
        }
        if recorded > .copy {
            guard let source = record.source, sourceCopyMatches(source, files: files) else { return .preflight }
        }
        if recorded > .preManifest, !exists(files.preManifest) { return .preManifest }
        if recorded > .migrateCopy, recorded <= .postManifest, !exists(files.migratedStore) { return .migrateCopy }
        if recorded > .postManifest, !exists(files.postManifest) { return .migrateCopy }
        if recorded > .build, !exists(files.preUpdateBackup) || !exists(files.buildArchive) { return .build }
        if recorded > .import, !exists(files.stagingStore) || !exists(files.archive) { return .import }
        return recorded
    }

    private func exists(_ url: URL) -> Bool {
        fm.fileExists(atPath: url.path(percentEncoded: false))
    }

    /// The copy in `source/` still holds the bytes copied (the `-shm` is
    /// not data and read-only opens may rewrite it).
    private func sourceCopyMatches(_ source: MigrationStateRecord.Source, files: MigrationRunFiles) -> Bool {
        guard !source.files.isEmpty else { return false }
        for file in source.files where !file.name.hasSuffix("-shm") {
            guard let expected = file.sha256 else { return false }
            let copy = files.source.appending(path: LegacyFamily.copyName(file.name, kind: source.kind))
            guard let actual = try? Self.hash(copy), actual.size == file.size, actual.sha256 == expected else {
                return false
            }
        }
        return true
    }

    private func clearRun(_ files: MigrationRunFiles) {
        guard let entries = try? fm.contentsOfDirectory(at: files.directory, includingPropertiesForKeys: nil) else {
            return
        }
        // Kept: stores moved out of the final place, and a hydration's
        // mirror family and capture (WP6 keeps them until retirement).
        // A rehydration run also keeps its own state.json and receipt.json.
        let kept: Set<String> = ["replaced", "source", HydrationDriver.captureFileName, "state.json", "receipt.json"]
        for entry in entries where !kept.contains(entry.lastPathComponent) {
            try? fm.removeItem(at: entry)
        }
    }

    // MARK: Phases

    private func run(_ phase: Phase, record: MigrationStateRecord, files: MigrationRunFiles) async throws
        -> MigrationStateRecord {
        try fm.createDirectory(
            at: files.directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        Self.excludeFromBackup(environment.paths.runsDirectory)
        var record = record
        switch phase {
        case .preflight: try await preflight(&record, files: files)
        case .copy: try copy(&record, files: files)
        case .preManifest: try preManifest(&record, files: files)
        case .migrateCopy: try migrateCopy(&record, files: files)
        case .postManifest: try postManifest(&record, files: files)
        case .build: try await build(&record, files: files)
        case .import: try await importStaging(&record, files: files)
        case .verify: try verify(&record, files: files)
        case .activate: try await activate(&record, files: files)
        }
        return record
    }

    private func advance(_ record: inout MigrationStateRecord, from phase: Phase) throws {
        let next: Phase? = record.source?.kind == MigrationStateRecord.SourceKind.none && phase == .import
            ? .activate : phase.next
        record.phase = next
        record.state = .pending
        try stateStore.save(record)
    }

    private func family(for record: MigrationStateRecord, files: MigrationRunFiles) throws -> LegacyFamily {
        guard let kind = record.source?.kind else { throw MigrationRunFailure(.stateUnreadable) }
        let family: LegacyFamily? = kind == .oldZoneMirror
            ? LegacyFamily(kind: .oldZoneMirror, directory: files.hydrationMirror, mainName: HydrationDriver.mirrorStoreName)
            : environment.locator.family(kind)
        guard let family, exists(family.mainURL) else { throw MigrationRunFailure(.sourceMissing) }
        return family
    }

    private func preflight(_ record: inout MigrationStateRecord, files: MigrationRunFiles) async throws {
        let family = try family(for: record, files: files)
        // First-unlock probe: the source's first page must be readable.
        try Self.probeReadable(family.mainURL)
        let first = try Self.stats(of: family)
        try faults.hit(.preflightAfterStats)
        try? await Task.sleep(for: environment.stabilityInterval)
        let second = try Self.stats(of: family)
        guard first == second else {
            throw MigrationRunFailure(.sourceChanged)
        }
        let total = first.reduce(0) { $0 + $1.size }
        let needed = 4 * total + 50_000_000
        if let available = environment.freeSpace(environment.paths.root), available < needed {
            throw MigrationRunFailure(.diskSpace)
        }
        record.source = MigrationStateRecord.Source(kind: family.kind, files: first, schemaVersion: nil)
        _ = try? environment.receipts.update {
            $0.source = MigrationReceipt.Source(
                kind: family.kind.receiptKind, schemaVersion: nil,
                size: MigrationReceipt.SizeBucket(bytes: total),
                freeSpace: MigrationReceipt.SizeBucket(bytes: self.environment.freeSpace(self.environment.paths.root) ?? 0))
        }
        try advance(&record, from: .preflight)
    }

    private func copy(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        let family = try family(for: record, files: files)
        guard let recorded = record.source?.files, !recorded.isEmpty else { throw MigrationRunFailure(.sourceChanged, restartAt: .preflight) }
        let partial = files.directory.appending(path: "copy.partial", directoryHint: .isDirectory)
        try? fm.removeItem(at: partial)
        try? fm.removeItem(at: files.source)
        try fm.createDirectory(
            at: partial, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // Sidecars before the main file (the released app's order), then
        // external storage.
        var copied: [MigrationStateRecord.SourceFile] = []
        for file in recorded {
            // The copy is `TravelLog.store*` whatever the family's name.
            let destination = partial.appending(path: family.copyName(file.name))
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let result = try Self.copyDurably(from: family.directory.appending(path: file.name), to: destination)
            var entry = file
            entry.sha256 = result.sha256
            entry.size = result.size
            copied.append(entry)
            if file.name == family.mainName + "-wal" { try faults.hit(.copyAfterWAL) }
        }
        try Self.syncTree(partial)
        try faults.hit(.copyBeforeHashCheck)
        // The originals must still be what preflight saw and what was copied.
        let now = try Self.stats(of: family)
        guard now.map(\.name) == recorded.map(\.name) else { throw MigrationRunFailure(.sourceChanged, restartAt: .preflight) }
        for (original, copy) in zip(now, copied) {
            guard original.size == copy.size, original.modifiedNanoseconds == copy.modifiedNanoseconds else {
                throw MigrationRunFailure(.sourceChanged, restartAt: .preflight)
            }
            if !original.name.hasSuffix("-shm") {
                let rehash = try Self.hash(family.directory.appending(path: original.name))
                guard rehash.sha256 == copy.sha256 else { throw MigrationRunFailure(.sourceChanged, restartAt: .preflight) }
            }
        }
        try faults.hit(.copyBeforeRename)
        try Self.renameDurably(partial, to: files.source)
        record.source?.files = copied
        try advance(&record, from: .copy)
    }

    private func preManifest(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        try? fm.removeItem(at: files.preManifest)
        try? fm.removeItem(at: files.mirrorEvidence)
        let version: Int
        do {
            version = try environment.legacy.detectVersion(storeAt: files.sourceStore)
        } catch {
            throw Self.legacyFailure(error, phase: .preManifest)
        }
        guard (14...21).contains(version) else { throw MigrationRunFailure(.unsupportedLegacyVersion) }
        record.source?.schemaVersion = version
        let evidence: OldZoneEvidenceSummary
        do {
            evidence = try environment.legacy.mirroringEvidence(storeAt: files.sourceStore, to: files.mirrorEvidence)
        } catch {
            throw Self.legacyFailure(error, phase: .preManifest)
        }
        try faults.hit(.preManifestAfterEvidence)
        let counts: [String: Int]
        do {
            counts = try environment.legacy.writeManifest(storeAt: files.sourceStore, version: version, to: files.preManifest)
        } catch {
            throw Self.legacyFailure(error, phase: .preManifest)
        }
        try Self.syncTree(files.preManifest)
        if exists(files.mirrorEvidence) { try Self.syncFile(files.mirrorEvidence) }
        try faults.hit(.preManifestAfterManifest)
        record.mirroringEvidence = evidence
        _ = try? environment.receipts.update {
            $0.source?.schemaVersion = version
            $0.recordCounts(counts, at: .preManifest)
        }
        try advance(&record, from: .preManifest)
    }

    private func migrateCopy(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        let partial = files.directory.appending(path: "migrated.partial", directoryHint: .isDirectory)
        try? fm.removeItem(at: partial)
        try? fm.removeItem(at: files.migrated)
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        for name in try Self.relativeFiles(in: files.source) {
            let destination = partial.appending(path: name)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try Self.copyDurably(from: files.source.appending(path: name), to: destination)
        }
        try Self.syncTree(partial)
        try Self.renameDurably(partial, to: files.migrated)
        try faults.hit(.migrateCopyAfterCopy)
        do {
            try environment.legacy.migrateWorkingCopy(at: files.migratedStore)
        } catch {
            throw Self.legacyFailure(error, phase: .migrateCopy)
        }
        // Core Data's WAL commits are not fsynced (synchronous NORMAL): make
        // the migrated copy durable before recording it.
        try Self.syncTree(files.migrated)
        try faults.hit(.migrateCopyAfterMigration)
        try advance(&record, from: .migrateCopy)
    }

    private func postManifest(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        try? fm.removeItem(at: files.postManifest)
        let counts: [String: Int]
        do {
            counts = try environment.legacy.writeManifest(storeAt: files.migratedStore, version: 21, to: files.postManifest)
        } catch LegacyReadError.deterministic(let domain, let code) {
            // A migrated copy that is not at V21 (lost to a crash) is made
            // again, once per attempt (`execute` bounds restarts).
            throw MigrationRunFailure(.io, info: .init(domain: domain, code: code, phase: .postManifest), restartAt: .migrateCopy)
        } catch {
            throw Self.legacyFailure(error, phase: .postManifest)
        }
        try Self.syncTree(files.postManifest)
        try faults.hit(.postManifestAfterManifest)
        let report = try step { try environment.steps.verifyStages(files, sourceVersion: record.source?.schemaVersion ?? 0) }
        _ = try? environment.receipts.update {
            $0.recordCounts(counts, at: .postManifest)
            Self.apply(report, to: &$0)
        }
        try advance(&record, from: .postManifest)
    }

    private func build(_ record: inout MigrationStateRecord, files: MigrationRunFiles) async throws {
        try? fm.removeItem(at: files.preUpdateBackup)
        try? fm.removeItem(at: files.buildArchive)
        let extras = try await environment.extras()
        let report = try step { try environment.steps.build(files, extras: extras) }
        guard exists(files.preUpdateBackup), exists(files.buildArchive) else {
            throw MigrationRunFailure(.verifyMismatch)
        }
        try Self.syncFile(files.preUpdateBackup)
        try Self.syncFile(files.buildArchive)
        try Self.syncDirectory(files.directory)
        try faults.hit(.buildAfterBuild)
        _ = try? environment.receipts.update {
            $0.recordCounts(report.counts, at: .built)
            Self.apply(report, to: &$0)
        }
        try advance(&record, from: .build)
    }

    /// Strict import of the v15 file into a fresh private staging store
    /// (WP3), or an empty staging store for `kind == .none`. Closed with a
    /// checked checkpoint before the phase is recorded.
    private func importStaging(_ record: inout MigrationStateRecord, files: MigrationRunFiles) async throws {
        try? fm.removeItem(at: files.staging)
        try? fm.removeItem(at: files.archive)
        try fm.createDirectory(
            at: files.staging, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let staging: ModelContainer
        do {
            staging = try ModelContainer(
                for: Schema(StoreModelTypes.all), configurations: [ModelConfiguration(url: files.stagingStore)])
        } catch {
            throw Self.storeFailure(error, phase: .import)
        }
        staging.defaultChangeOrigin = StoreChangeRecord.migrated
        // A failed phase leaves no open connection behind (the phase
        // deletes the folder when it runs again).
        var closed = false
        defer { if !closed { try? staging.closeForActivation() } }
        // The builder's lines first, then the importer's (WP4's layout).
        var archiveData = Data()
        if record.source?.kind != MigrationStateRecord.SourceKind.none {
            archiveData = try Data(contentsOf: files.buildArchive)
            if let last = archiveData.last, last != 0x0A { archiveData.append(0x0A) }
            let payload: ImportPayload
            do {
                payload = try TripDataImporter.parse(try Self.readDocument(files.preUpdateBackup), policy: .migration)
            } catch let error as StrictImportError {
                throw MigrationRunFailure(.strictViolation, info: Self.errorInfo(error, phase: .import))
            } catch let error as TripDataImportError {
                throw MigrationRunFailure(.corrupt, info: Self.errorInfo(error, phase: .import))
            }
            let importer = TripDataImporter(modelContainer: staging, policy: .migration)
            await environment.prepareImporter(importer)
            let outcome: MigrationImportOutcome
            do {
                outcome = try await importer.importForMigration(from: payload)
            } catch let error as StrictImportError {
                throw MigrationRunFailure(.strictViolation, info: Self.errorInfo(error, phase: .import))
            } catch {
                throw Self.storeFailure(error, phase: .import)
            }
            for entry in outcome.archived {
                archiveData.append(try entry.jsonLine())
                archiveData.append(0x0A)
            }
            var staged: [String: Int] = [:]
            for (entity, tally) in outcome.tallies { staged[entity.rawValue] = tally.imported }
            // Archived counts come from the verifier, which reads the whole file.
            _ = try? environment.receipts.update { $0.recordCounts(staged, at: .staged) }
        }
        try DurableFile.write(archiveData, to: files.archive)
        try faults.hit(.importAfterImport)
        do {
            // A new store's change_log is history no peer needs (plan 1.3).
            let token = try ModelContext(staging).newestChangeToken()
            try staging.pruneChanges(through: token)
            try faults.hit(.importBeforeClose)
            try staging.closeForActivation()
            closed = true
        } catch let crash as MigrationSimulatedCrash {
            throw crash
        } catch {
            throw Self.storeFailure(error, phase: .import, closing: true)
        }
        try Self.syncDirectory(files.staging)
        try advance(&record, from: .import)
    }

    private func verify(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        let report = try step { try environment.steps.verifyStaging(files) }
        try faults.hit(.verifyAfterVerify)
        _ = try? environment.receipts.update {
            $0.verified = true
            Self.apply(report, to: &$0)
        }
        try advance(&record, from: .verify)
    }

    /// Plan 1.3 activation. Every step is safe to repeat; the state written
    /// before the rename (`activating`) lets a crash roll forward.
    private func activate(_ record: inout MigrationStateRecord, files: MigrationRunFiles) async throws {
        guard let runID = record.runID, let kind = record.source?.kind else { throw MigrationRunFailure(.stateUnreadable) }
        try await checkBeforePublishing(record, files: files)
        guard exists(files.stagingStore) else { throw MigrationRunFailure(.io, restartAt: .import) }
        let storeID = try sealStaging(runID: runID, kind: kind, files: files)
        try faults.hit(.activateAfterClose)
        // 3. activating(runID, storeID).
        record.state = .activating
        record.activatedStoreID = storeID
        record.receiptRunID = runID
        try stateStore.save(record)
        try faults.hit(.activateAfterActivatingState)
        try finishActivation(&record, files: files)
    }

    /// Activation steps 1-2: the verified receipt into staging's store_meta,
    /// then its identity, then a checked checkpoint and close.
    private func sealStaging(runID: UUID, kind: MigrationStateRecord.SourceKind, files: MigrationRunFiles) throws -> UUID {
        // 1. The receipt into store_meta, then its identity.
        let storeID: UUID
        let staging = ModelContainer(
            detachedFor: Schema(StoreModelTypes.all), configuration: ModelConfiguration(url: files.stagingStore))
        var closed = false
        defer { if !closed, staging.isAttached { try? staging.closeForActivation() } }
        do {
            try staging.attach(mustExist: true)
            let context = ModelContext(staging)
            let receiptKind = kind == .none ? "empty" : (kind == .oldZoneMirror ? "mirror" : "migrated")
            context.stageMetaWrite(
                key: MigrationStoreReceipt.metaKey,
                value: MigrationStoreReceipt(runID: runID, verified: true, kind: receiptKind).sqlValue)
            try context.save()
            storeID = try staging.storeID()
            try faults.hit(.activateAfterReceipt)
            // 2. Checked checkpoint and close.
            try staging.closeForActivation()
            closed = true
        } catch let crash as MigrationSimulatedCrash {
            throw crash
        } catch {
            throw Self.storeFailure(error, phase: .activate, closing: true)
        }
        return storeID
    }

    /// Right before staging is published (first activation and a roll
    /// forward that hasn't renamed yet): the legacy family must still be what
    /// was copied (an old build ran in between: start over from it), and a
    /// hydration must still be the same account with no handoff (WP6).
    private func checkBeforePublishing(_ record: MigrationStateRecord, files: MigrationRunFiles) async throws {
        let kind = record.source?.kind
        if kind == .appGroup || kind == .appContainer {
            let family = try family(for: record, files: files)
            let now = try Self.stats(of: family)
            let recorded = record.source?.files ?? []
            guard now.map(\.name) == recorded.map(\.name) else { throw MigrationRunFailure(.sourceChanged, restartAt: .preflight) }
            for (original, copy) in zip(now, recorded) where !original.name.hasSuffix("-shm") {
                guard original.size == copy.size, original.modifiedNanoseconds == copy.modifiedNanoseconds,
                      try Self.hash(family.directory.appending(path: original.name)).sha256 == copy.sha256 else {
                    throw MigrationRunFailure(.sourceChanged, restartAt: .preflight)
                }
            }
        }
        switch await environment.activationGuard.recheck(record) {
        case .proceed:
            break
        case .discard:
            // Discard the staged run; with no state the next resolution
            // probes again (plan 1.10). state.json goes first, durably (a
            // record left `activating` would otherwise outlive its staging);
            // if it cannot, the run stays as it is and rechecks next time.
            do {
                if fm.fileExists(atPath: stateStore.fileURL.path(percentEncoded: false)) {
                    try fm.removeItem(at: stateStore.fileURL)
                }
                try Self.syncDirectory(stateStore.fileURL.deletingLastPathComponent())
            } catch {
                throw MigrationRunFailure(.io, info: Self.errorInfo(error, phase: .activate))
            }
            // The run folder keeps `replaced/` (and the hydration's source).
            clearRun(files)
            throw ActivationDiscarded()
        case .retry(let code):
            // Not activated yet: the run retries from here.
            throw MigrationRunFailure(.probeNetwork, info: .init(domain: "CKError", code: code, phase: .activate))
        }
    }

    /// Steps 4-6: whatever sits in the final store's place moves into
    /// `replaced/`, staging is renamed into place, the directory synced, and
    /// state becomes active.
    private func finishActivation(_ record: inout MigrationStateRecord, files: MigrationRunFiles) throws {
        let final = environment.paths.finalStore
        try moveFinalFamilyAside(into: files.replaced)
        try faults.hit(.activateAfterAside)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: files.stagingStore.path(percentEncoded: false) + suffix)
            // closeForActivation left the -wal empty; neither holds data.
            try? fm.removeItem(at: sidecar)
        }
        try fm.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard rename(files.stagingStore.path(percentEncoded: false), final.path(percentEncoded: false)) == 0 else {
            throw POSIXError.current
        }
        try Self.syncDirectory(final.deletingLastPathComponent())
        try Self.syncDirectory(files.staging)
        try faults.hit(.activateAfterRename)
        record.state = .active
        record.phase = nil
        record.failure = nil
        try stateStore.save(record)
        try faults.hit(.activateAfterActiveState)
    }

    /// Roll forward from `activating` (plan 1.3).
    private func rollForward(_ record: MigrationStateRecord, files: MigrationRunFiles) async throws -> UUID {
        guard let storeID = record.activatedStoreID else { throw MigrationRunFailure(.storeMissingOrMismatched) }
        var record = record
        if record.superseded?.first != nil, exists(files.stagingStore) {
            // A rehydration that had not published yet: the empty store comes
            // back (never published at launch, never on the network). The
            // look in iCloud is made again at the next sync start.
            try restoreSuperseded(record, files: files)
            throw ActivationDiscarded()
        }
        let identity = Self.identityCheck(storeID: storeID, receiptRunID: record.receiptRunID)
        if exists(files.stagingStore) {
            do {
                try identity(try Self.inspectMeta(files.stagingStore))
            } catch is StoreIdentityMismatch {
                throw MigrationRunFailure(.storeMissingOrMismatched)
            } catch {
                throw Self.storeFailure(error, phase: .activate)
            }
            // Not published yet: the same checks as a first activation.
            try await checkBeforePublishing(record, files: files)
            try finishActivation(&record, files: files)
            return storeID
        }
        guard exists(environment.paths.finalStore) else { throw MigrationRunFailure(.storeMissingOrMismatched) }
        do {
            try identity(try Self.inspectMeta(environment.paths.finalStore))
        } catch is StoreIdentityMismatch {
            throw MigrationRunFailure(.storeMissingOrMismatched)
        } catch {
            throw Self.storeFailure(error, phase: .activate)
        }
        record.state = .active
        record.phase = nil
        try stateStore.save(record)
        return storeID
    }

    // MARK: Receipt

    /// The update receipt of the run that activated `record` says so: a
    /// roll forward, or a crash right after `active` was written, never
    /// reaches the line that records it. Only that run's receipt, only when
    /// it lags; the continued-without outcomes are the coordinator's. A
    /// phase still marked running is a process that died after `active` was
    /// written (no run of it is in flight once the record is active): it is
    /// counted once and cleared.
    func convergeReceipt(_ record: MigrationStateRecord) {
        guard record.state == .active, let runID = record.runID, record.receiptRunID == runID,
              let receipt = environment.receipts.load(), receipt.runID == runID else { return }
        let ownsOutcome = !record.adoptedExisting && !record.continuedWithoutOlderTrips && !record.deferredProbe
        func lags(_ receipt: MigrationReceipt) -> Bool {
            ownsOutcome && (receipt.outcome != .active || !receipt.verified || receipt.lastError != nil)
        }
        guard lags(receipt) || receipt.runningPhase != nil else { return }
        var died: MigrationReceipt.Phase?
        var converged = false
        _ = try? environment.receipts.update { receipt in
            guard receipt.runID == runID else { return }
            died = receipt.recordDeathInRunningPhase()
            guard lags(receipt) else { return }
            receipt.outcome = .active
            receipt.verified = true
            receipt.clearError()
            converged = true
        }
        if let died { logger.notice("The migration process ended during \(died.rawValue, privacy: .public) after activation.") }
        if converged { logger.notice("The update receipt now says active (it lagged the state).") }
    }

    // MARK: Rehydrating an empty store (WP6 D4)

    nonisolated enum RehydrationSwap: Equatable, Sendable {
        /// The hydrated store is active; the record is the new state.
        case swapped(MigrationStateRecord)
        /// The active store gained user rows: nothing changed.
        case userRowsPresent
    }

    /// The runner for a rehydration's own run: its state and receipt live in
    /// the run folder, so the active store's state.json and the update's
    /// receipt stay as they are until the swap.
    func rehydrationRunner(for files: MigrationRunFiles) -> MigrationRunner {
        var environment = environment
        environment.stateStore = MigrationStateStore(directory: files.directory, finalStoreURL: environment.paths.finalStore)
        environment.receipts = MigrationReceiptStore(directory: files.directory)
        let unused = ModelContainer(
            detachedFor: Schema(StoreModelTypes.all), configuration: ModelConfiguration(url: files.stagingStore))
        return MigrationRunner(environment: environment, container: unused)
    }

    /// Puts a verified rehydration run (stopped before `activate`) in place
    /// of the active empty store. Call it with every writer held (one
    /// `PipelineGate` unit, the location inbox capturing). On `.swapped` the
    /// container is detached: the caller opens the new store (`openActive`).
    ///
    /// Order: the staging is sealed; the app's container is closed; the
    /// closed store is checked for user rows; state.json becomes the run's
    /// `activating` record carrying the replaced record (`superseded`); then
    /// the ordinary publish (aside, rename, `active`) and the reattach.
    /// Until the rename, any failure (or a relaunch) puts the empty store
    /// and its record back (`restoreSuperseded`).
    func swapInRehydration(_ run: MigrationStateRecord, files: MigrationRunFiles,
                           replacing previous: MigrationStateRecord) throws -> RehydrationSwap {
        guard let runID = run.runID, run.source?.kind == .oldZoneMirror, previous.state == .active,
              previous.activatedStoreID != nil else { throw MigrationRunFailure(.stateUnreadable) }
        guard exists(files.stagingStore) else { throw MigrationRunFailure(.io) }
        let storeID = try sealStaging(runID: runID, kind: .oldZoneMirror, files: files)
        // Writers are held; whatever wrote last is in the file once closed.
        do {
            try container.closeForActivation()
        } catch {
            reattach(previous)
            throw Self.storeFailure(error, phase: .activate, closing: true)
        }
        try faults.hit(.rehydrateAfterClose)
        let holdsRows: Bool
        do {
            holdsRows = try Self.holdsUserRows(storeAt: environment.paths.finalStore)
        } catch {
            reattach(previous)
            throw Self.storeFailure(error, phase: .activate)
        }
        if holdsRows {
            reattach(previous)
            return .userRowsPresent
        }
        var record = run
        record.state = .activating
        record.phase = .activate
        record.failure = nil
        record.activatedStoreID = storeID
        record.receiptRunID = runID
        record.superseded = [previous]
        record.cloud = previous.cloud
        record.retiredWipeID = previous.retiredWipeID
        record.attempts = previous.attempts
        do {
            try stateStore.save(record)
        } catch {
            reattach(previous)
            throw Self.storeFailure(error, phase: .activate)
        }
        try faults.hit(.rehydrateAfterActivatingState)
        do {
            try finishActivation(&record, files: files)
        } catch let crash as MigrationSimulatedCrash {
            throw crash
        } catch {
            if exists(files.stagingStore) {
                // Not published: the empty store and its record come back.
                do { try restoreSuperseded(record, files: files) } catch {
                    logger.error("Could not put the empty store back; the next launch does.")
                    throw Self.storeFailure(error, phase: .activate)
                }
                reattach(previous)
                throw Self.storeFailure(error, phase: .activate)
            }
            // Published: only `active` is missing; the next launch rolls
            // forward. The new store is used meanwhile.
            logger.error("Rehydrated store published, but its state was not saved; the next launch finishes.")
            record.state = .active
            record.phase = nil
        }
        // The caller attaches the container to it (`openActive`).
        return .swapped(record)
    }

    /// Puts the replaced empty store and its record back after a rehydration
    /// that did not publish (staging still exists). Idempotent: files first
    /// (sidecars before the main file), then state.json, then staging goes.
    func restoreSuperseded(_ record: MigrationStateRecord, files: MigrationRunFiles) throws {
        guard let previous = record.superseded?.first else { throw MigrationRunFailure(.stateUnreadable) }
        let final = environment.paths.finalStore
        if !exists(final) {
            // Moved aside, not replaced: the run folder's `replaced/` was
            // empty before, so the family sits under its own names.
            for suffix in ["-wal", "-shm", ""] {
                let name = final.lastPathComponent + suffix
                let aside = files.replaced.appending(path: name)
                guard exists(aside) else { continue }
                guard rename(aside.path(percentEncoded: false), final.path(percentEncoded: false) + suffix) == 0 else {
                    throw POSIXError.current
                }
            }
            try Self.syncDirectory(final.deletingLastPathComponent())
            try Self.syncDirectory(files.replaced)
        }
        try faults.hit(.rehydrateRestoreState)
        try stateStore.save(previous)
        try? fm.removeItem(at: files.staging)
        logger.notice("Put the empty store back; the rehydration did not publish.")
    }

    private func reattach(_ previous: MigrationStateRecord) {
        guard !container.isAttached else { return }
        if case .failure = openActive(previous) {
            logger.error("Could not reattach the empty store; the next launch opens it.")
        }
    }

    /// Whether a closed store holds a synced user row (WP6's
    /// `MigrationStartCheck.holdsUserRows`: the photo-import singleton does
    /// not count). Opened through its own container, closed again.
    static func holdsUserRows(storeAt url: URL) throws -> Bool {
        let probe = ModelContainer(detachedFor: Schema(StoreModelTypes.all), configuration: ModelConfiguration(url: url))
        try probe.attach(mustExist: true)
        var closed = false
        defer { if !closed { try? probe.closeForActivation() } }
        // A deletion counts too: a store with a tombstone has history a
        // hydrated store would bring back (the swap does not carry it).
        let holds = try MigrationStartCheck.holdsUserRows(StoreSyncAdapter(container: probe))
            || probe.database.read { try $0.scalarInt("SELECT COUNT(*) FROM \"sync_tombstone\"") } > 0
        try probe.closeForActivation()
        closed = true
        return holds
    }

    /// Run folders no state names, from a hydration or rehydration that was
    /// abandoned (process death, a discard). Removed at bootstrap, before
    /// any run starts, only when the state reads; never a folder a state
    /// names (its run or a superseded one), one that holds a pre-update
    /// backup or a moved-aside store, or one that is not a hydration's.
    /// The temp files killed writes left in the folders the migration owns:
    /// state.json's and the receipt's beside them, and those at the top of
    /// every run folder (backup, manifests, evidence, archives, capture).
    /// Only the temporary-name patterns (`MigrationFiles.isTemporaryName`);
    /// never inside a run's subfolders (the copied family, staging, the
    /// replaced store) or the location inbox. At launch, before any run.
    func removeTemporaryFiles() {
        var clear = stateStore.removeTemporaryFiles()
        clear = environment.receipts.removeTemporaryFiles() && clear
        let runs = environment.paths.runsDirectory
        let entries = (try? fm.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            clear = PrivateFileCleanup.removeEntries(in: entry, where: MigrationFiles.isTemporaryName) && clear
        }
        if !clear { logger.error("A temporary migration file could not be removed; retried at the next launch.") }
    }

    func removeOrphanRuns() {
        let state: MigrationStateRecord?
        do { state = try stateStore.load() } catch { return }
        var referenced = Set<UUID>()
        var pending = state.map { [$0] } ?? []
        while let next = pending.popLast() {
            if let runID = next.runID { referenced.insert(runID) }
            pending += next.superseded ?? []
        }
        let runs = environment.paths.runsDirectory
        guard let entries = try? fm.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            guard let runID = UUID(uuidString: entry.lastPathComponent), !referenced.contains(runID) else { continue }
            let files = environment.paths.run(runID)
            let isHydration = exists(files.hydrationMirror)
                || exists(files.directory.appending(path: HydrationDriver.captureFileName))
            guard isHydration, !exists(files.preUpdateBackup) else { continue }
            if let aside = try? fm.contentsOfDirectory(atPath: files.replaced.path(percentEncoded: false)), !aside.isEmpty {
                continue
            }
            do {
                try fm.removeItem(at: files.directory)
                logger.notice("Removed an abandoned hydration run folder.")
            } catch {
                logger.error("Could not remove an abandoned hydration run folder.")
            }
        }
    }

    // MARK: Launch operations (no run)

    nonisolated enum OpenFailure: Error, Equatable {
        case retryable(MigrationFailureCode)
        case deterministic(MigrationFailureCode)
        case notReady
    }

    /// Must-exist open of the active store with the identity check, then
    /// attach. Never writes state.json and never creates a file: a failure
    /// is reported to the caller only, so the store keeps its activated
    /// identity and is opened again on retry (never migrated over).
    func openActive(_ record: MigrationStateRecord) -> Result<Void, OpenFailure> {
        guard !container.isAttached else { return .success(()) }
        guard let storeID = record.activatedStoreID else { return .failure(.deterministic(.storeMissingOrMismatched)) }
        do {
            try container.attach(
                mustExist: true,
                verify: Self.identityCheck(storeID: storeID, receiptRunID: record.receiptRunID))
            return .success(())
        } catch {
            return .failure(Self.openFailure(error))
        }
    }

    static func openFailure(_ error: Error) -> OpenFailure {
        if error is StoreIdentityMismatch { return .deterministic(.storeMissingOrMismatched) }
        if let store = error as? StoreError, store == .storeMissing { return .deterministic(.storeMissingOrMismatched) }
        if MigrationErrorClassifier.isProtectionDenied(error) { return .notReady }
        if let sqlite = error as? SQLiteError {
            if sqlite.code & 0xFF == 23 /* SQLITE_AUTH */ || sqlite.code & 0xFF == 3 /* SQLITE_PERM */ { return .notReady }
            return sqlite.isRetryable ? .retryable(retryableCode(sqlite)) : .deterministic(.corrupt)
        }
        if let store = error as? StoreError, store.isRetryable { return .retryable(.io) }
        return .deterministic(.corrupt)
    }

    /// Keeps a populated SQLite store that predates any state record
    /// (plan 1.2 `adoptedExisting`): attach it as it is, then record it.
    /// Returns the record it saved (the caller needs no reload that could
    /// fail and leave sync without its facts).
    func adoptExisting(legacyIgnored: Bool) -> Result<MigrationStateRecord, OpenFailure> {
        do {
            if !container.isAttached { try container.attach(mustExist: true) }
            try faults.hit(.adoptAfterAttach)
            let storeID = try container.storeID()
            let previous = try? stateStore.load()
            var record = MigrationStateRecord(state: .active)
            record.activatedStoreID = storeID
            record.adoptedExisting = true
            record.retiredWipeID = previous?.retiredWipeID
            record.attempts = previous?.attempts ?? 0
            try stateStore.save(record)
            var receipt = MigrationReceipt(runID: UUID(), deviceClass: environment.deviceClass)
            receipt.outcome = .active
            receipt.adoptedExisting = true
            receipt.legacyIgnored = legacyIgnored
            receipt.sync.ownership = .unchanged
            try? environment.receipts.save(receipt)
            return .success(record)
        } catch let crash as MigrationSimulatedCrash {
            _ = crash
            return .failure(.retryable(.interrupted))
        } catch {
            return .failure(Self.openFailure(error))
        }
    }

    nonisolated enum UnreadableStateRecovery: Equatable, Sendable {
        /// The final store was kept under its run's rebuilt record.
        case adopted(MigrationStateRecord)
        /// Protected data is not readable yet.
        case notReady
        /// Nothing changed: state.json is where it was.
        case failed(MigrationStateRecord.FailureKind, MigrationFailureCode)
    }

    /// state.json can't be read (damaged, or a later build's version). When
    /// the final store is one a verified run published (its `store_meta`
    /// receipt says so), that run's record can be rebuilt
    /// (`rebuiltRecord`) and the store opens under that identity, it is
    /// kept: the old bytes are kept aside and the rebuilt record replaces
    /// state.json (`replaceUnreadable`). A later build's state.json is never
    /// replaced, and without all of that nothing is: the launch fails closed
    /// (the failure screen offers the update report). Never starts empty.
    func recoverUnreadableState() -> UnreadableStateRecovery {
        let unreadable = UnreadableStateRecovery.failed(.deterministic, .stateUnreadable)
        guard !stateStore.writtenByNewerBuild() else {
            logger.error("state.json was written by a later build; it is kept as it is.")
            return unreadable
        }
        let final = environment.paths.finalStore
        guard exists(final) else { return unreadable }
        let meta: StoreMetaSnapshot
        do {
            meta = try Self.inspectMeta(final)
        } catch {
            switch Self.openFailure(error) {
            case .notReady: return .notReady
            case .retryable(let code): return .failed(.retryable, code)
            case .deterministic: return unreadable
            }
        }
        guard let storeID = meta.storeID, let published = MigrationStoreReceipt(meta: meta), published.verified else {
            logger.error("state.json is unreadable and the store carries no verified migration receipt; nothing changes.")
            return unreadable
        }
        guard let record = rebuiltRecord(
            published: published, storeID: storeID, wipe: WipeReceipt.committed(in: meta),
            legacyDeletesUnknown: MigrationCloudState.LegacyDeletesUnknown.stored(in: meta)) else {
            logger.error("state.json is unreadable and the store's run can't be told; nothing changes.")
            return unreadable
        }
        do {
            if !container.isAttached {
                try container.attach(mustExist: true,
                                     verify: Self.identityCheck(storeID: storeID, receiptRunID: published.runID))
            }
        } catch {
            switch Self.openFailure(error) {
            case .notReady: return .notReady
            case .retryable(let code): return .failed(.retryable, code)
            case .deterministic: return unreadable
            }
        }
        // Opened under its identity: only now is the old record replaced
        // (its bytes kept aside first; state.json is never missing). An
        // unknowable-deletes flag goes into store_meta first.
        do {
            try record.cloud?.legacyDeletesUnknown?.persist(in: container)
            try stateStore.replaceUnreadable(with: record)
        } catch {
            try? container.closeForActivation()
            logger.error("Could not keep the unreadable state.json aside or record the kept store.")
            return .failed(.retryable, .io)
        }
        logger.notice("state.json was unreadable; kept the verified store under its run's provenance.")
        return .adopted(record)
    }

    /// The active record of the run that published the store, rebuilt from
    /// what outlives state.json: the store's receipt (run, kind), the update
    /// receipt (the legacy family) and the run folder (the mirroring
    /// evidence, the hydration's account). The cloud part is left empty, so
    /// sync checks the account and tracks first-contact divergences again
    /// instead of assuming the handoff was done; evidence or an account that
    /// can't be read stays unknown, which sync treats as unproven. Nil when
    /// a migrated store's family can't be told.
    ///
    /// After a Delete All Data (`wipe`, committed in the store's
    /// `store_meta`) whose retirement removed the update receipt, a migrated
    /// store's family can't be told and needn't be: retirement removes both
    /// families whichever it was. The record says retired by that wipe only
    /// when every file the retirement removes is confirmed gone; otherwise
    /// the retirement stays owed and runs again at launch. The evidence and
    /// the copies the retirement kept in state.json (`keptTableProof`,
    /// `ownershipSample`) are gone with the old file, so ownership stays
    /// unproven (sync asks) and the open handoff waits for a proof it can't
    /// read.
    ///
    /// The legacy deletes of a migrated store: `legacyDeletesUnknown` from
    /// `store_meta` stays recorded (it outlives state.json). With the
    /// evidence confirmed gone, and its copies with the old state.json, they
    /// are recorded unknowable (`stateRebuilt`) and sync goes on without them.
    /// Either way the evidence counts as records, so each sync start (and a
    /// retirement) reads it again: one recovered later is used, one still
    /// there that can't be read waits (`LegacyDeleteIntent`: passing errors
    /// wait, a corrupt file twice is unknowable).
    func rebuiltRecord(
        published: MigrationStoreReceipt, storeID: UUID, wipe: WipeReceipt? = nil,
        legacyDeletesUnknown: MigrationCloudState.LegacyDeletesUnknown? = nil
    ) -> MigrationStateRecord? {
        let files = environment.paths.run(published.runID)
        var record = MigrationStateRecord(state: .active)
        record.runID = published.runID
        record.receiptRunID = published.runID
        record.activatedStoreID = storeID
        let receipt = environment.receipts.load().flatMap { $0.runID == published.runID ? $0 : nil }
        switch published.kind {
        case "migrated":
            if let source = receipt?.source {
                let kind: MigrationStateRecord.SourceKind
                switch source.kind {
                case .appGroup: kind = .appGroup
                case .appContainer: kind = .appContainer
                case .oldZoneMirror, .none: return nil
                }
                // No file list: nothing to tell a later change of the family by.
                record.source = MigrationStateRecord.Source(kind: kind, files: [], schemaVersion: source.schemaVersion)
            } else if wipe != nil {
                // Which family is unknown; retirement removes both. Only the
                // origin (a legacy store) matters from here, and no file list.
                record.source = MigrationStateRecord.Source(kind: .appGroup, files: [], schemaVersion: nil)
            } else {
                return nil
            }
            record.mirroringEvidence = Self.evidenceSummary(files.mirrorEvidence)
            if record.mirroringEvidence == nil {
                if Self.confirmedAbsent(files.mirrorEvidence) {
                    record.cloud = MigrationCloudState(
                        legacyDeletesUnknown: legacyDeletesUnknown ?? .init(reason: .stateRebuilt))
                }
                // Read again at each start (and by a retirement): evidence
                // recovered later is still used.
                record.mirroringEvidence = .records(count: 0)
            }
            if let legacyDeletesUnknown, record.cloud?.legacyDeletesUnknown == nil {
                record.cloud = MigrationCloudState(legacyDeletesUnknown: legacyDeletesUnknown)
            }
        case "mirror":
            record.source = MigrationStateRecord.Source(kind: .oldZoneMirror, files: [], schemaVersion: nil)
            let capture = files.directory.appending(path: HydrationDriver.captureFileName)
            record.hydrationAccount = (try? Data(contentsOf: capture))
                .flatMap { try? JSONDecoder().decode(OldZoneSnapshot.self, from: $0) }?.accountRecordName
        case "empty":
            record.source = MigrationStateRecord.Source(kind: .none, files: [], schemaVersion: nil)
            // The empty activation's disposition, from that run's receipt: a
            // user's "continue without" stays; a finished look needs none
            // again; otherwise the one look (`mayHoldUnseenICloudData`),
            // which replaces only a store with no user rows, never after a
            // wipe, and only when the old zone holds data with no handoff.
            switch receipt?.outcome {
            case .continuedWithoutOlderTrips?:
                record.continuedWithoutOlderTrips = true
            case .deferredFailed?:
                record.deferredProbe = true
                record.emptyReason = .userContinued
            default:
                if let looked = receipt?.sync.emptyStoreRecheck, looked != .looking {
                    record.emptyReason = nil
                } else {
                    record.emptyReason = .noAccount
                }
            }
        default:
            return nil
        }
        // Retired by that wipe only when nothing its retirement removes is
        // left (a removal that failed keeps it owed, so it runs again).
        if let wipe, retirementLeftNothing() {
            record.retired = true
            record.retiredWipeID = wipe.id.uuidString
        }
        return record
    }

    /// Every file a Delete All Data retirement removes is confirmed gone (the
    /// same list `WipeRetirement.retire` works through): both legacy families
    /// with their sidecars, support folder and photo checkpoint, the run
    /// folders and the update receipt.
    func retirementLeftNothing() -> Bool {
        var urls = [environment.paths.runsDirectory, environment.receipts.receiptURL]
        for kind in [MigrationStateRecord.SourceKind.appGroup, .appContainer] {
            guard let family = environment.locator.family(kind) else { continue }
            let main = family.mainName
            let names = LegacyFamily.sidecarSuffixes.map { main + $0 }
                + [main, family.supportName, main + WipeRetirement.photoCheckpointSuffix]
            urls += names.map { family.directory.appending(path: $0) }
        }
        return urls.allSatisfy(Self.confirmedAbsent)
    }

    /// Nothing is at `url`: its directory says so (ENOENT). A path that
    /// can't be looked at (a folder that can't be searched, an I/O error) is
    /// not known to be gone.
    static func confirmedAbsent(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) != 0 else { return false }
        return errno == ENOENT
    }

    /// `.records(count:)` of a readable evidence file with records; nil
    /// otherwise (sync then treats the evidence as unreadable).
    static func evidenceSummary(_ url: URL) -> OldZoneEvidenceSummary? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        var count = 0
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard (try? decoder.decode(OldZoneEvidenceRecord.self, from: Data(line))) != nil else { return nil }
            count += 1
        }
        return count > 0 ? .records(count: count) : nil
    }

    /// Moves an empty (or store_meta-only) final store out of the way into
    /// `runs/<new id>/replaced/` (never deleted).
    func replaceEmptyFinal() throws {
        let files = environment.paths.run(UUID())
        try fm.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try moveFinalFamilyAside(into: files.replaced)
        try faults.hit(.replaceAfterMove)
    }

    /// Moves the final store's main file and sidecars (whichever exist) into
    /// `directory`, keeping their names; a name already taken there gets a
    /// numbered suffix. Nothing is deleted.
    func moveFinalFamilyAside(into directory: URL) throws {
        let final = environment.paths.finalStore
        let members = ["", "-wal", "-shm"].map { URL(fileURLWithPath: final.path(percentEncoded: false) + $0) }
            .filter { exists($0) }
        guard !members.isEmpty else { return }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var batch = 0
        func target(_ name: String) -> URL {
            directory.appending(path: batch == 0 ? name : "\(batch)-\(name)")
        }
        while members.contains(where: { exists(target($0.lastPathComponent)) }) { batch += 1 }
        // Main first: a sidecar left without its main never reads as a store.
        for member in members {
            guard rename(member.path(percentEncoded: false), target(member.lastPathComponent).path(percentEncoded: false)) == 0 else {
                throw POSIXError.current
            }
        }
        try Self.syncDirectory(directory)
        try Self.syncDirectory(final.deletingLastPathComponent())
        logger.notice("Moved \(members.count, privacy: .public) file(s) out of the store's place (kept in the run folder).")
    }

    // MARK: Receipt

    private func recordPhaseTime(_ phase: Phase, since start: ContinuousClock.Instant, runID: UUID) {
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        // The phase is over: a process death from here on is not in it.
        _ = try? environment.receipts.update {
            $0.recordPhase(phase.receiptPhase, seconds: seconds)
            if $0.runID == runID { $0.endPhase() }
        }
    }

    func recordInterruption(_ phase: Phase) {
        _ = try? environment.receipts.update { $0.recordInterruption(at: phase.receiptPhase) }
    }

    /// False when the run was cancelled: the coordinator cancels before it
    /// records an expiry, and both write under the receipt's lock, so a
    /// marker set here is either cleared by that record or never set.
    private func beginRunningPhase(_ phase: Phase, runID: UUID) -> Bool {
        var cancelled = false
        _ = try? environment.receipts.update { receipt in
            guard !Task.isCancelled else { cancelled = true; return }
            guard receipt.runID == runID else { return }
            receipt.beginPhase(phase.receiptPhase)
        }
        return !cancelled && !Task.isCancelled
    }

    private func endRunningPhase(runID: UUID) {
        guard let receipt = environment.receipts.load(), receipt.runID == runID, receipt.runningPhase != nil else { return }
        _ = try? environment.receipts.update { receipt in
            guard receipt.runID == runID else { return }
            receipt.endPhase()
        }
    }

    private func recordDeathInRunningPhase(runID: UUID) -> MigrationReceipt.Phase? {
        guard let receipt = environment.receipts.load(), receipt.runID == runID, receipt.runningPhase != nil else { return nil }
        var died: MigrationReceipt.Phase?
        _ = try? environment.receipts.update { receipt in
            guard receipt.runID == runID else { return }
            died = receipt.recordDeathInRunningPhase()
        }
        return died
    }

    private func recordError(_ failure: MigrationRunFailure, phase: Phase, runID: UUID?, error: Error) {
        _ = try? environment.receipts.update {
            $0.outcome = failure.code.isRetryable ? .inProgress : .failed
            $0.recordError(
                failure.info.map { NSError(domain: $0.domain, code: $0.code) } ?? error,
                phase: phase.receiptPhase,
                kind: failure.code.isRetryable ? .retryable : .deterministic,
                reason: failure.code.receiptReason)
            for mismatch in failure.mismatches {
                $0.recordMismatch(entity: mismatch.entity, column: mismatch.column)
            }
        }
    }

    private static func apply(_ report: MigrationStepReport, to receipt: inout MigrationReceipt) {
        for (reason, count) in report.archivedByReason where count > 0 { receipt.recordArchived(count, reason: reason) }
        for (entity, count) in report.duplicatesByEntity where count > 0 { receipt.recordDuplicates(count, entity: entity) }
    }

    // MARK: Error mapping

    private func step(_ body: () throws -> MigrationStepReport) throws -> MigrationStepReport {
        do {
            return try body()
        } catch let error as MigrationStepError {
            switch error {
            case .stageMismatch(let mismatches): throw MigrationRunFailure(.stageMismatch, mismatches: mismatches)
            case .verifyMismatch(let mismatches): throw MigrationRunFailure(.verifyMismatch, mismatches: mismatches)
            case .unknownRecordType: throw MigrationRunFailure(.unknownRecordType)
            case .deterministic(let code): throw MigrationRunFailure(code)
            case .retryable(let domain, let code):
                throw MigrationRunFailure(.io, info: .init(domain: domain, code: code, phase: nil))
            }
        }
    }

    private func classify(_ error: Error, phase: Phase) -> MigrationRunFailure {
        if let failure = error as? MigrationRunFailure { return failure }
        if MigrationErrorClassifier.isProtectionDenied(error) { return MigrationRunFailure(.notReady) }
        if MigrationErrorClassifier.isOutOfSpace(error) { return MigrationRunFailure(.full) }
        if let failure = error as? MigrationStateStore.LoadError {
            return MigrationRunFailure(failure == .notReady ? .notReady : .stateUnreadable)
        }
        if error is POSIXError || (error as NSError).domain == NSCocoaErrorDomain {
            return MigrationRunFailure(.io)
        }
        return Self.storeFailure(error, phase: phase)
    }

    private static func legacyFailure(_ error: LegacyReadError, phase: Phase) -> MigrationRunFailure {
        switch error {
        case .unknownSchema:
            return MigrationRunFailure(.unsupportedLegacyVersion)
        case .retryable(let domain, let code):
            let ns = NSError(domain: domain, code: code)
            if MigrationErrorClassifier.isProtectionDenied(ns) { return MigrationRunFailure(.notReady) }
            if MigrationErrorClassifier.isOutOfSpace(ns) { return MigrationRunFailure(.full) }
            return MigrationRunFailure(.io, info: .init(domain: domain, code: code, phase: phase))
        case .deterministic(let domain, let code):
            return MigrationRunFailure(.corrupt, info: .init(domain: domain, code: code, phase: phase))
        }
    }

    private static func storeFailure(_ error: Error, phase: Phase, closing: Bool = false) -> MigrationRunFailure {
        if let failure = error as? MigrationRunFailure { return failure }
        if MigrationErrorClassifier.isProtectionDenied(error) { return MigrationRunFailure(.notReady) }
        if let sqlite = error as? SQLiteError {
            if sqlite.isRetryable {
                return MigrationRunFailure(closing && sqlite.code & 0xFF == 5 ? .checkpointBusy : retryableCode(sqlite),
                                           info: errorInfo(error, phase: phase))
            }
            return MigrationRunFailure(.corrupt, info: errorInfo(error, phase: phase))
        }
        if let store = error as? StoreError {
            if store.isRetryable {
                return MigrationRunFailure(closing ? .closeFailed : .io, info: errorInfo(error, phase: phase))
            }
            return MigrationRunFailure(.corrupt, info: errorInfo(error, phase: phase))
        }
        if MigrationErrorClassifier.isOutOfSpace(error) { return MigrationRunFailure(.full) }
        return MigrationRunFailure(.io, info: errorInfo(error, phase: phase))
    }

    private static func retryableCode(_ sqlite: SQLiteError) -> MigrationFailureCode {
        switch sqlite.code & 0xFF {
        case 5, 6: .busy        // SQLITE_BUSY, SQLITE_LOCKED
        case 13: .full          // SQLITE_FULL
        default: .io
        }
    }

    static func errorInfo(_ error: Error, phase: Phase?) -> MigrationStateRecord.ErrorInfo {
        if let sqlite = error as? SQLiteError {
            return .init(domain: "SQLite", code: Int(sqlite.code), phase: phase)
        }
        let ns = error as NSError
        return .init(domain: ns.domain, code: ns.code, phase: phase)
    }

    // MARK: Identity

    static func identityCheck(storeID: UUID, receiptRunID: UUID?) -> (StoreMetaSnapshot) throws -> Void {
        { meta in
            guard meta.storeID == storeID else { throw StoreIdentityMismatch() }
            if let receiptRunID {
                guard let receipt = MigrationStoreReceipt(meta: meta), receipt.runID == receiptRunID,
                      receipt.verified else {
                    throw StoreIdentityMismatch()
                }
            }
        }
    }

    /// `store_meta` of a closed store, read without writing it.
    static func inspectMeta(_ url: URL) throws -> StoreMetaSnapshot {
        let db = try StoreDatabase.openForInspection(url.path(percentEncoded: false))
        let meta: StoreMetaSnapshot
        do {
            meta = try StoreMetaSnapshot(reading: db)
        } catch {
            try? db.close()
            throw error
        }
        try db.close()
        return meta
    }

    // MARK: Files

    /// Family members with size and mtime (no hashes), in copy order.
    static func stats(of family: LegacyFamily) throws -> [MigrationStateRecord.SourceFile] {
        try family.existingMembers().map { name in
            var info = stat()
            guard stat(family.directory.appending(path: name).path(percentEncoded: false), &info) == 0 else {
                throw POSIXError.current
            }
            let nanoseconds = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            return MigrationStateRecord.SourceFile(
                name: name, size: Int64(info.st_size), modifiedNanoseconds: nanoseconds, sha256: nil)
        }
    }

    /// Reads the first page: EPERM/EACCES before the first unlock.
    static func probeReadable(_ url: URL) throws {
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        guard read(fd, &buffer, buffer.count) >= 0 else { throw POSIXError.current }
    }

    /// Copies with read(2)/write(2), hashing what is written, then
    /// `F_FULLFSYNC`s the copy. The source is opened read-only and never
    /// by SQLite or Core Data.
    static func copyDurably(from source: URL, to destination: URL) throws -> (size: Int64, sha256: String) {
        let input = open(source.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw POSIXError.current }
        defer { close(input) }
        let destinationPath = destination.path(percentEncoded: false)
        guard FileManager.default.createFile(
            atPath: destinationPath, contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw POSIXError.current
        }
        let output = open(destinationPath, O_WRONLY | O_TRUNC | O_CLOEXEC)
        guard output >= 0 else { throw POSIXError.current }
        var closed = false
        defer { if !closed { close(output) } }
        var hasher = SHA256()
        var size: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError.current
            }
            if count == 0 { break }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                while offset < count {
                    let written = write(output, bytes.baseAddress! + offset, count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError.current
                    }
                    offset += written
                }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[0..<count]))
            }
            size += Int64(count)
        }
        guard fcntl(output, F_FULLFSYNC) == 0 || fsync(output) == 0 else { throw POSIXError.current }
        closed = true
        guard close(output) == 0 else { throw POSIXError.current }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func hash(_ url: URL) throws -> (size: Int64, sha256: String) {
        let input = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw POSIXError.current }
        defer { close(input) }
        var hasher = SHA256()
        var size: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError.current
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { bytes in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[0..<count]))
            }
            size += Int64(count)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// Regular files under `directory`, relative, sorted.
    static func relativeFiles(in directory: URL) throws -> [String] {
        let fm = FileManager.default
        let root = directory.path(percentEncoded: false)
        return try fm.subpathsOfDirectory(atPath: root).filter { sub in
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: (root as NSString).appendingPathComponent(sub), isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }.sorted()
    }

    static func syncFile(_ url: URL) throws {
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw POSIXError.current }
    }

    static func syncDirectory(_ url: URL) throws {
        try DurableFile.syncDirectory(url)
    }

    /// Every file and directory under `directory` made durable.
    static func syncTree(_ directory: URL) throws {
        let root = directory.path(percentEncoded: false)
        let fm = FileManager.default
        for sub in try fm.subpathsOfDirectory(atPath: root) {
            let path = (root as NSString).appendingPathComponent(sub)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                try DurableFile.syncDirectory(URL(fileURLWithPath: path))
            } else {
                try syncFile(URL(fileURLWithPath: path))
            }
        }
        try DurableFile.syncDirectory(directory)
    }

    /// Renames a finished directory into place and syncs its parent.
    static func renameDurably(_ source: URL, to destination: URL) throws {
        guard rename(source.path(percentEncoded: false), destination.path(percentEncoded: false)) == 0 else {
            throw POSIXError.current
        }
        try DurableFile.syncDirectory(destination.deletingLastPathComponent())
    }

    /// The v15 document as JSON bytes (a gzip file is inflated). The run
    /// wrote it itself: no admission limits (a large or very repetitive
    /// history is not a decompression bomb), the same stream errors.
    static func readDocument(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        let prefix = try handle.read(upToCount: 2) ?? Data()
        try handle.close()
        if prefix.starts(with: [0x1f, 0x8b]) {
            return try BackupFile.stagedContents(of: url, admissionLimits: false)
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    static func excludeFromBackup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}
