//
//  FakeHydration.swift
//  TravelLogTestSupport
//
//  The production hydration (WP6's `HydrationProbe` and `HydrationDriver`,
//  as `CloudKitHydrationServices` wires them) over the fake container, with
//  a fake Core Data mirror: each import round copies the account's old zone
//  as it is then (optionally lagging behind it) into a scenario store file
//  at `runs/<id>/source/Mirror.store`, which the strict pipeline then
//  migrates like any legacy store.
//

import Foundation
@testable import TravelLog

/// The mirror container: imports the old zone into a scenario store file.
nonisolated final class FakeHydrationMirror: HydrationMirror, @unchecked Sendable {
    let services: FakeCloudServices
    private let lock = NSLock()
    private var _lagRounds = 0
    private var _failRounds = 0
    private var _rounds = 0
    private var _afterRound: (@Sendable (Int) -> Void)?

    var rounds: Int { lock.withLock { _rounds } }

    /// Runs after each import round (1-based) has written the mirror store:
    /// what changes in iCloud while the mirror imports.
    var afterRound: (@Sendable (Int) -> Void)? {
        get { lock.withLock { _afterRound } }
        set { lock.withLock { _afterRound = newValue } }
    }

    init(services: FakeCloudServices) { self.services = services }

    /// The first `count` rounds import nothing new (the import lags).
    var lagRounds: Int {
        get { lock.withLock { _lagRounds } }
        set { lock.withLock { _lagRounds = newValue } }
    }

    /// The next `count` rounds fail (the mirror's import event failed).
    func failRounds(_ count: Int) { lock.withLock { _failRounds += count } }

    func importRound(storeAt url: URL, timeout: Duration) async throws(HydrationDriver.Failure) {
        let (round, lagging, failing) = lock.withLock { () -> (Int, Bool, Bool) in
            _rounds += 1
            let round = _rounds
            if _failRounds > 0 { _failRounds -= 1; return (round, false, true) }
            if _lagRounds > 0 { _lagRounds -= 1; return (round, true, false) }
            return (round, false, false)
        }
        defer { afterRound?(round) }
        if failing { throw .retryable(reason: "mirror.import") }
        if lagging, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return }
        guard let account = services.account.current else { throw .retryable(reason: "mirror.account") }
        let records = services.server.oldRecords(account: account).values
            .filter { LegacyCloudZone.isKnownRecordType($0.recordType) }
        let evidence = records.map { record in
            OldZoneEvidenceRecord(
                recordName: record.name, recordType: record.recordType,
                entity: String(record.recordType.dropFirst(3)), pk: record.seq, changeTag: record.tag,
                zoneName: LegacyCloudZone.zoneName, rowExists: true, needsUpload: false, needsCloudDelete: false)
        }
        let trips = LegacyRowContent.trips(from: records.map(\.content))
        do {
            let envelope = LegacyStoreEnvelope(
                summary: .records(count: evidence.count), evidence: evidence,
                document: try await LegacyDocument.make(trips), trips: trips)
            try envelope.write(to: url)
        } catch {
            throw .retryable(reason: "mirror.write")
        }
    }

    func evidence(ofStoreAt url: URL, scratch directory: URL) throws(HydrationDriver.Failure) -> [OldZoneEvidenceRecord] {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return [] }
        do { return try LegacyStoreEnvelope.read(from: url).evidence } catch { throw .retryable(reason: "evidence") }
    }
}

/// `CloudKitHydrationServices` with the fake container in place of CloudKit.
nonisolated struct FakeCloudHydrationServices: HydrationServices {
    let services: FakeCloudServices
    let mirror: FakeHydrationMirror
    var timeLimit: Duration = .seconds(30)

    init(services: FakeCloudServices) {
        self.services = services
        mirror = FakeHydrationMirror(services: services)
    }

    func probe() async -> HydrationProbe.Eligibility {
        await HydrationProbe.probe(accounts: services.account, oldZone: services, handoffs: services, retired: { false })
    }

    func hydrate(runDirectory: URL, account: String) async throws(HydrationDriver.Failure) -> HydrationDriver.Outcome {
        try await HydrationDriver.hydrate(
            runDirectory: runDirectory, account: account, accounts: services.account,
            oldZone: services, mirror: mirror, timeLimit: timeLimit)
    }

    func recheckBeforeActivation(hydratedAccount: String) async -> HydrationProbe.Recheck {
        await HydrationProbe.recheckBeforeActivation(
            hydratedAccount: hydratedAccount, accounts: services.account, handoffs: services)
    }
}
