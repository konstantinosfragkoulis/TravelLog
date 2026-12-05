//
//  HydrationDriver.swift
//  TravelLog
//
//  Fills a fresh install from the old app's CloudKit zone, before its store
//  activates. A stable metadata capture of the zone is taken first; a Core
//  Data mirror of the zone (LegacyStoreKit's hydration mirror, read only on
//  the CloudKit side) then imports into `runs/<id>/source/Mirror.store`
//  until its mirrored records equal the capture, record by record and
//  change tag by change tag, and a fetch since the capture's token is quiet.
//  The mirror store is then the migration's source, run through the same
//  strict pipeline as a local legacy store, and the capture is kept as the
//  proof behind this device's own handoff. Removed with the legacy reader.
//

import Foundation
import os

/// One import round of the mirror: open the store, let Core Data import
/// from the old zone, release the store; then read its mirroring evidence.
nonisolated protocol HydrationMirror: Sendable {
    func importRound(storeAt url: URL, timeout: Duration) async throws(HydrationDriver.Failure)
    func evidence(ofStoreAt url: URL, scratch directory: URL) throws(HydrationDriver.Failure) -> [OldZoneEvidenceRecord]
}

nonisolated enum HydrationDriver {

    static let captureFileName = "hydration-capture.json"
    static let mirrorStoreName = "Mirror.store"

    /// Plan 1.10: give up for now after this, and try again later.
    static let timeLimit: Duration = .seconds(600)

    enum Failure: Error, Sendable, Equatable {
        /// The old zone holds a record type the released app never wrote.
        case unknownRecordType
        /// The signed-in account changed: discard and probe again.
        case accountChanged
        /// The old zone has nothing (any more): probe again.
        case oldZoneEmpty
        /// Not proven within the time limit, the network, a mirror failure:
        /// try again later.
        case retryable(reason: String)
    }

    struct Outcome: Sendable, Equatable {
        var storeURL: URL
        var capture: OldZoneSnapshot
        var rounds: Int
    }

    static func mirrorStoreURL(in runDirectory: URL) -> URL {
        runDirectory.appendingPathComponent("source", isDirectory: true).appendingPathComponent(mirrorStoreName)
    }

    static func captureURL(in runDirectory: URL) -> URL {
        runDirectory.appendingPathComponent(captureFileName)
    }

    /// Hydrates `runDirectory`'s mirror store from `account`'s old zone and
    /// writes the proven capture beside it.
    static func hydrate(
        runDirectory: URL, account: String,
        accounts: some CloudAccountReading, oldZone: some OldZoneChangeSource, mirror: some HydrationMirror,
        timeLimit: Duration = timeLimit, clock: some Clock<Duration> = ContinuousClock()
    ) async throws(Failure) -> Outcome {
        let deadline = clock.now.advanced(by: timeLimit)
        var capture: OldZoneSnapshot
        do {
            capture = try await OldZoneCapture.capture(account: account, source: oldZone)
        } catch {
            throw .retryable(reason: "capture.\(error)")
        }
        let storeURL = mirrorStoreURL(in: runDirectory)
        do {
            try FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw .retryable(reason: "directory")
        }
        var rounds = 0
        while true {
            if capture.isEmpty { throw .oldZoneEmpty }
            if capture.records.values.contains(where: { !LegacyCloudZone.isKnownRecordType($0.recordType) }) {
                throw .unknownRecordType
            }
            try await requireAccount(account, accounts)
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw .retryable(reason: "timeLimit") }
            rounds += 1
            try await mirror.importRound(storeAt: storeURL, timeout: remaining)
            let evidence = try mirror.evidence(ofStoreAt: storeURL, scratch: runDirectory)
            let check = OldZoneCoverage.mirrorCheck(capture: capture, mirror: evidence)
            let delta: OldZoneDelta
            do {
                delta = try await OldZoneCapture.fold(into: &capture, source: oldZone)
            } catch .tokenExpired {
                do {
                    capture = try await OldZoneCapture.capture(account: account, source: oldZone)
                } catch {
                    throw .retryable(reason: "capture.\(error)")
                }
                continue
            } catch {
                throw .retryable(reason: "delta.\(error)")
            }
            // Proven: the mirror holds exactly the captured versions, and the
            // zone still is that capture.
            if check.isProven && delta.isEmpty {
                try await requireAccount(account, accounts)
                try writeCapture(capture, to: captureURL(in: runDirectory))
                return Outcome(storeURL: storeURL, capture: capture, rounds: rounds)
            }
        }
    }

    private static func requireAccount(_ account: String, _ accounts: some CloudAccountReading) async throws(Failure) {
        let current: String?
        do {
            current = try await accounts.currentUserRecordName()
        } catch {
            throw .retryable(reason: "account")
        }
        guard current == account else { throw .accountChanged }
    }

    static func writeCapture(_ capture: OldZoneSnapshot, to url: URL) throws(Failure) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(capture).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw .retryable(reason: "writeCapture")
        }
    }

    /// The capture a hydrated run proved; nil when absent or unreadable.
    static func readCapture(at url: URL) -> OldZoneSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OldZoneSnapshot.self, from: data)
    }
}

/// The real mirror: LegacyStoreKit's Core Data mirror through the gateway.
nonisolated struct LegacyStoreHydrationMirror: HydrationMirror {
    var containerIdentifier = CloudSyncDefaultsKeys.cloudKitContainerIdentifier

    func importRound(storeAt url: URL, timeout: Duration) async throws(HydrationDriver.Failure) {
        do {
            try await LegacyStoreGateway.importMirror(
                storeAt: url, containerIdentifier: containerIdentifier, timeout: timeout)
        } catch {
            throw .retryable(reason: "mirror.\(error.code)")
        }
    }

    func evidence(ofStoreAt url: URL, scratch directory: URL) throws(HydrationDriver.Failure) -> [OldZoneEvidenceRecord] {
        let file = directory.appendingPathComponent(".mirror-evidence-\(UUID().uuidString).ndjson")
        defer { try? FileManager.default.removeItem(at: file) }
        let summary: LegacyStoreGateway.MirroringEvidence
        do {
            summary = try LegacyStoreGateway.mirroringEvidence(storeAt: url, to: file)
        } catch {
            throw .retryable(reason: "evidence")
        }
        switch summary {
        case .records:
            do {
                return try OldZoneEvidenceRecord.read(from: file)
            } catch {
                throw .retryable(reason: "evidence.read")
            }
        case .noMirroringTables, .noRecordMetadata:
            // Nothing imported yet: the round proves nothing.
            return []
        case .unreadable(let reason):
            throw .retryable(reason: "evidence.\(reason)")
        }
    }
}
