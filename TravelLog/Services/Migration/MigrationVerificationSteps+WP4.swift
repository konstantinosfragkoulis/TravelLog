//
//  MigrationVerificationSteps+WP4.swift
//  TravelLog
//
//  The run's stage check, builder and verifier: WP4's manifests, stage
//  verifier, v15 builder and staging verifier over the run's files. Kept
//  behind `MigrationVerificationSteps` so the fault tests can stand in for it.
//

import Foundation

nonisolated struct WP4VerificationSteps: MigrationVerificationSteps {
    func verifyStages(_ files: MigrationRunFiles, sourceVersion: Int) throws -> MigrationStepReport {
        try mapped {
            let pre = try LegacyManifest(directory: files.preManifest)
            let post = try LegacyManifest(directory: files.postManifest)
            let changes: [LegacyStoreGateway.EntityChange]
            do {
                changes = try LegacyStoreGateway.stageChanges(from: pre.schemaVersion)
            } catch {
                throw MigrationCheckError(error)
            }
            let stage = try MigrationStageVerifier.verify(pre: pre, post: post, changes: changes)
            guard stage.isVerified else { throw MigrationStepError.stageMismatch(stage.mismatches.map(Self.reported)) }
            return MigrationStepReport(counts: stage.postCounts)
        }
    }

    func build(_ files: MigrationRunFiles, extras: BackupExtras) throws -> MigrationStepReport {
        try mapped {
            let post = try LegacyManifest(directory: files.postManifest)
            let built = try LegacyV15Builder.write(post: post, extras: extras, to: files.preUpdateBackup)
            // The builder's lines; the import phase appends the importer's.
            try MigrationArchiveFile.write(built.archive, importer: [], to: files.buildArchive)
            return MigrationStepReport(
                counts: Dictionary(built.entries.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: +),
                duplicatesByEntity: Dictionary(built.duplicates.map { ($0.key.rawValue, $0.value) }, uniquingKeysWith: +))
        }
    }

    func verifyStaging(_ files: MigrationRunFiles) throws -> MigrationStepReport {
        try mapped {
            let post = try LegacyManifest(directory: files.postManifest)
            let report = try MigrationVerifier.verify(stagingAt: files.stagingStore, post: post, archiveAt: files.archive)
            guard report.isVerified else { throw MigrationStepError.verifyMismatch(report.mismatches.map(Self.reported)) }
            var archived: [MigrationReceipt.ArchiveReason: Int] = [:]
            for (reason, count) in report.archivedByReason {
                // WP3's parentUnstorable counts as unstorable (WP4.md).
                archived[MigrationReceipt.ArchiveReason(rawValue: reason) ?? .unstorableValue, default: 0] += count
            }
            return MigrationStepReport(counts: report.stagedCounts, archivedByReason: archived)
        }
    }

    private static func reported(_ mismatch: MigrationMismatch) -> MigrationReportedMismatch {
        MigrationReportedMismatch(entity: mismatch.entity, column: mismatch.column)
    }

    /// WP4's errors as the run's: retryable stays retryable, the rest is
    /// a deterministic `corrupt` (mismatches pass through as they are).
    private func mapped(_ body: () throws -> MigrationStepReport) throws -> MigrationStepReport {
        do {
            return try body()
        } catch let error as MigrationStepError {
            throw error
        } catch {
            let check = (error as? MigrationCheckError) ?? MigrationCheckError(error)
            guard check.isRetryable else { throw MigrationStepError.deterministic(.corrupt) }
            let ns = Self.underlying(check) ?? (error as NSError)
            throw MigrationStepError.retryable(domain: ns.domain, code: ns.code)
        }
    }

    private static func underlying(_ check: MigrationCheckError) -> NSError? {
        switch check {
        case .io(let domain, let code): NSError(domain: domain, code: code)
        case .sqlite(let code): NSError(domain: "SQLite", code: Int(code))
        case .manifest(let failure): failure as NSError
        default: nil
        }
    }
}
