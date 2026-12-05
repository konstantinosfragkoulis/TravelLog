//
//  LaunchResolutionTests.swift
//  TravelLogDataTests
//
//  The launch resolution table (plan 1.2) row by row, the state record's
//  format, and the real coordinator end to end over WP0's fixtures
//  (env-gated, as WP4's: `TEST_RUNNER_TRAVELLOG_LEGACY_FIXTURES=<…>/fixtures/out`;
//  never committed).
//

import Foundation
import Testing
@testable import TravelLog

@Suite("Launch resolution table")
struct LaunchResolutionTests {
    private func record(_ state: MigrationStateRecord.State,
                        failure: MigrationStateRecord.Failure? = nil,
                        retired: Bool = false) -> MigrationStateRecord {
        var record = MigrationStateRecord(state: state)
        record.runID = UUID()
        record.phase = .build
        record.failure = failure
        record.retired = retired
        return record
    }

    private func resolve(_ state: LaunchFacts.StateFact, final: LaunchFacts.FinalStoreFact = .missing,
                         legacy: MigrationStateRecord.SourceKind? = nil) -> LaunchResolution {
        LaunchResolver.resolve(LaunchFacts(state: state, finalStore: final, legacy: legacy))
    }

    @Test func aStateRecordDecidesWheneverThereIsOne() {
        // Whatever the files say, a record wins.
        for final in [LaunchFacts.FinalStoreFact.missing, .populated, .empty, .unreadable] {
            for legacy in [nil, MigrationStateRecord.SourceKind.appGroup] {
                #expect(resolve(.record(record(.active)), final: final, legacy: legacy) == .openActive)
                #expect(resolve(.record(record(.activating)), final: final, legacy: legacy) == .rollForward)
                #expect(resolve(.record(record(.pending)), final: final, legacy: legacy) == .resume)
            }
        }
        let retryable = MigrationStateRecord.Failure(kind: .retryable, code: .io, phase: .build)
        let deterministic = MigrationStateRecord.Failure(kind: .deterministic, code: .verifyMismatch, phase: .verify)
        #expect(resolve(.record(record(.failed, failure: retryable))) == .resume)
        #expect(resolve(.record(record(.failed, failure: deterministic))) == .showFailure)
        #expect(resolve(.record(record(.pending, retired: true))) == .probeCloud)
    }

    @Test func anUnreadableOrNotYetReadableStateNeverFallsThroughToTheFiles() {
        #expect(resolve(.notReady, final: .populated, legacy: .appGroup) == .waitingForFirstUnlock)
        #expect(resolve(.unreadable, final: .missing, legacy: nil) == .fail(.stateUnreadable))
        #expect(resolve(.unreadable, final: .populated, legacy: .appGroup) == .fail(.stateUnreadable))
    }

    @Test func withoutAStateRecordTheFilesDecide() {
        #expect(resolve(.missing, final: .populated, legacy: nil) == .adoptExisting(legacyIgnored: false))
        #expect(resolve(.missing, final: .populated, legacy: .appGroup) == .adoptExisting(legacyIgnored: true))
        // store_meta only: moved aside, never adopted as "the user's data".
        #expect(resolve(.missing, final: .empty, legacy: .appGroup) == .replaceEmptyFinal)
        #expect(resolve(.missing, final: .empty, legacy: nil) == .replaceEmptyFinal)
        #expect(resolve(.missing, final: .missing, legacy: .appGroup) == .migrate(.appGroup))
        #expect(resolve(.missing, final: .missing, legacy: .appContainer) == .migrate(.appContainer))
        #expect(resolve(.missing, final: .missing, legacy: nil) == .probeCloud)
        // Never judged empty or corrupt on a read that can pass.
        #expect(resolve(.missing, final: .notReady, legacy: .appGroup) == .waitingForFirstUnlock)
        #expect(resolve(.missing, final: .transientlyUnreadable, legacy: .appGroup) == .fail(.io))
        #expect(resolve(.missing, final: .unreadable, legacy: .appGroup) == .fail(.corrupt))
    }

    @Test func failureCodesKnowTheirKind() {
        for code in MigrationFailureCode.allCases {
            switch code {
            case .io, .busy, .full, .diskSpace, .checkpointBusy, .closeFailed, .interrupted, .sourceChanged,
                 .notReady, .probeNetwork:
                #expect(code.isRetryable, "\(code.rawValue)")
            default:
                #expect(!code.isRetryable, "\(code.rawValue)")
            }
        }
        #expect(MigrationFailureCode.unsupportedLegacyVersion.receiptReason == .unknownSchema)
    }

    @Test func theStateRecordRoundTripsAndRefusesAFutureVersion() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "StateRecord-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MigrationStateStore(directory: directory, finalStoreURL: directory.appending(path: "TravelLog.sqlite"))
        #expect(try store.load() == nil)
        var record = MigrationStateRecord(state: .pending)
        record.runID = UUID()
        record.phase = .postManifest
        record.source = .init(kind: .appGroup, files: [
            .init(name: "TravelLog.store", size: 10, modifiedNanoseconds: 1, sha256: "ab"),
        ], schemaVersion: 18)
        record.mirroringEvidence = .records(count: 3)
        record.hydrationAccount = "_account"
        record.cloud = MigrationCloudState()
        try store.save(record)
        #expect(try store.load() == record)

        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        json["version"] = MigrationStateRecord.currentVersion + 1
        try JSONSerialization.data(withJSONObject: json).write(to: store.fileURL)
        #expect(throws: MigrationStateStore.LoadError.unreadable) { try store.load() }
    }
}

/// The production coordinator, legacy reader, WP4 steps and strict import
/// over WP0's fixtures: 1.3 and later (and the long-lived upgraded chain)
/// end verified and active; 1.0-1.2 are refused with every file untouched.
@MainActor
@Suite("Migration on legacy fixtures", .serialized)
struct MigrationFixtureRunTests {
    nonisolated static func fixtures(_ prefixes: [String]) -> [String] {
        ((try? MigrationTestSupport.fixtures()) ?? []).map(\.fixture)
            .filter { name in prefixes.contains { name.hasPrefix($0) } }
    }

    nonisolated static let enabled = MigrationTestSupport.fixturesDirectory != nil

    /// Unzips the fixture and puts its family where the app would find it.
    private func install(_ name: String, on device: MigrationDevice) throws -> MigrationStateRecord.SourceKind {
        let root = try #require(MigrationTestSupport.fixturesDirectory)
        let unzipped = device.root.appending(path: "fixture", directoryHint: .isDirectory)
        try Zip.extract(root.appending(path: "\(name)/\(name).zip"), to: unzipped)
        return try device.installFixture(unzipped)
    }

    private func environment(_ device: MigrationDevice) -> MigrationEnvironment {
        device.environment(legacyReader: GatewayLegacyReader(), steps: WP4VerificationSteps())
    }

    @Test(.enabled(if: enabled), arguments: fixtures(["r1.0", "r1.1", "r1.2"]))
    func aPre14FixtureIsRefusedUntouched(_ name: String) async throws {
        let device = try MigrationDevice(document: Data())
        defer { device.cleanUp() }
        let kind = try install(name, on: device)
        let before = try device.familyHashes(kind)
        let coordinator = await device.launch(environment: environment(device))
        #expect(coordinator.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(!coordinator.canContinueWithoutOlderTrips)
        #expect(!device.finalStoreExists)
        #expect(try device.familyHashes(kind) == before)
        // The same after a relaunch: nothing ever starts empty.
        let next = await device.launch(environment: environment(device))
        #expect(next.state == .failed(.deterministic, .unsupportedLegacyVersion))
        #expect(!device.finalStoreExists)
    }

    @Test(.enabled(if: enabled), arguments: fixtures(["r1.3", "r1.4", "r1.5", "r1.6", "r1.7", "r1.8", "r1.9", "v21-", "chain-"]))
    func aSupportedFixtureEndsVerifiedAndActive(_ name: String) async throws {
        let device = try MigrationDevice(document: Data())
        defer { device.cleanUp() }
        let kind = try install(name, on: device)
        let before = try device.familyHashes(kind)
        let coordinator = await device.launch(environment: environment(device))
        #expect(coordinator.state == .active, "\(name): \(String(describing: coordinator.state)), receipt \(String(describing: device.receipts.load()?.mismatchedColumns))")
        let record = try #require(try device.state())
        #expect([14, 15, 18, 21].contains(record.source?.schemaVersion ?? 0), "\(name): \(String(describing: record.source?.schemaVersion))")
        #expect(record.mirroringEvidence != nil)
        let receipt = try #require(device.receipts.load())
        #expect(receipt.verified && receipt.outcome == .active)
        let meta = try MigrationRunner.inspectMeta(device.finalStore)
        #expect(MigrationStoreReceipt(meta: meta)?.verified == true)
        #expect(MigrationStoreReceipt(meta: meta)?.runID == record.runID)
        #expect(try device.tripCount(coordinator.runner.container) > 0)
        // The pre-update backup is where Settings looks for it.
        #expect(device.receipts.artifacts()?.preUpdateBackupURL != nil)
        #expect(try device.familyHashes(kind) == before)
        // And the next launch opens it by identity.
        let next = await device.launch(environment: environment(device))
        #expect(next.state == .active)
    }
}
