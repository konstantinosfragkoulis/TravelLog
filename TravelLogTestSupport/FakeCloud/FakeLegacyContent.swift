//
//  FakeLegacyContent.swift
//  TravelLogTestSupport
//
//  What an old-app device holds, for the multi-device suite: trips with
//  their stays (fictional places, round coordinates), the v15 document the
//  update's builder would write for them, and the mirroring evidence the
//  legacy reader would extract. A "legacy store" here is a plain file
//  (an SQLite header, then JSON) that the scenario reader and steps below
//  understand, so the real coordinator, runner, strict importer and
//  activation run over it without Core Data.
//

import Foundation
@testable import TravelLog

// MARK: - Logical rows

nonisolated struct LegacyStay: Codable, Sendable, Hashable {
    var id: UUID
    var locality: String
    var countryCode: String
    var latitude: Double
    var longitude: Double
    var start: Date
    var end: Date
}

nonisolated struct LegacyTrip: Codable, Sendable, Hashable {
    var id: UUID
    var name: String
    var start: Date
    var end: Date
    var stays: [LegacyStay]

    /// A complete trip with one destination stay per place, a day each.
    static func make(_ name: String, places: [String], day: Int, id: UUID = UUID()) -> LegacyTrip {
        let base = Date(timeIntervalSinceReferenceDate: 786_000_000 + Double(day) * 86_400)
        var stays: [LegacyStay] = []
        for (index, place) in places.enumerated() {
            let start = base.addingTimeInterval(Double(index) * 86_400)
            stays.append(LegacyStay(
                id: UUID(), locality: place, countryCode: "TL",
                latitude: 44.0 + Double(index), longitude: 12.0 + Double(day % 5),
                start: start, end: start.addingTimeInterval(20 * 3_600)))
        }
        return LegacyTrip(
            id: id, name: name, start: base,
            end: stays.last?.end ?? base.addingTimeInterval(86_400), stays: stays)
    }
}

/// One old-zone record's content: a trip (without its stays) or a stay.
nonisolated enum LegacyRowContent: Codable, Sendable, Hashable {
    case trip(id: UUID, name: String, start: Date, end: Date)
    case stay(LegacyStay, tripID: UUID)

    var rowID: UUID {
        switch self {
        case .trip(let id, _, _, _): id
        case .stay(let stay, _): stay.id
        }
    }

    var recordType: String {
        switch self {
        case .trip: "CD_Trip"
        case .stay: "CD_Stay"
        }
    }

    static func rows(of trip: LegacyTrip) -> [LegacyRowContent] {
        [.trip(id: trip.id, name: trip.name, start: trip.start, end: trip.end)]
            + trip.stays.map { .stay($0, tripID: trip.id) }
    }

    /// Trips reassembled from rows (stays whose trip is missing are dropped:
    /// the old app's export would hold them unassigned; no scenario needs it).
    static func trips(from rows: [LegacyRowContent]) -> [LegacyTrip] {
        var trips: [UUID: LegacyTrip] = [:]
        for row in rows {
            if case .trip(let id, let name, let start, let end) = row {
                trips[id] = LegacyTrip(id: id, name: name, start: start, end: end, stays: [])
            }
        }
        for row in rows {
            if case .stay(let stay, let tripID) = row { trips[tripID]?.stays.append(stay) }
        }
        return trips.values
            .map { trip in var trip = trip; trip.stays.sort { $0.start < $1.start }; return trip }
            .sorted { $0.start < $1.start }
    }
}

// MARK: - The v15 document

nonisolated enum LegacyDocument {
    /// The v15 export of `trips`, written by the app's own exporter.
    static func make(_ trips: [LegacyTrip]) async throws -> Data {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        for legacy in trips {
            let trip = Trip(startDate: legacy.start)
            trip.id = legacy.id
            trip.customName = legacy.name
            trip.endDate = legacy.end
            trip.isComplete = true
            context.insert(trip)
            for (index, legacyStay) in legacy.stays.enumerated() {
                let stay = Stay(
                    startTime: legacyStay.start, endTime: legacyStay.end,
                    centroidLatitude: legacyStay.latitude, centroidLongitude: legacyStay.longitude,
                    h3IndexRes6: "8a2a1072b59ffff", pingCount: 2, distanceFromHomeKm: 400, pingIDs: [])
                stay.id = legacyStay.id
                stay.category = .destination
                stay.locality = legacyStay.locality
                stay.country = "Testland"
                stay.isoCountryCode = legacyStay.countryCode
                context.insert(stay)
                stay.trip = trip
                stay.orderInTrip = index
            }
            _ = trip.recomputeSummary()
        }
        try context.save()
        return try await ExportSnapshotter(modelContainer: container).exportData(BackupExtras())
    }
}

// MARK: - The scenario legacy store file

/// The content of a scenario "legacy store" (`TravelLog.store` of an old-app
/// device, or a hydration's `Mirror.store`).
nonisolated struct LegacyStoreEnvelope: Codable, Sendable {
    var schemaVersion = 21
    /// What the legacy reader's `mirroringEvidence` reports.
    var summary: OldZoneEvidenceSummary
    var evidence: [OldZoneEvidenceRecord]
    /// The v15 document the builder writes for this store.
    var document: Data
    /// The trips the document holds (expected staging content).
    var trips: [LegacyTrip]

    private static let header = Data("SQLite format 3\0\n".utf8)

    /// Writes the store and a `-wal` sidecar (Core Data stores run in WAL
    /// mode; the run copies and hashes the sidecar with the store).
    func write(to url: URL) throws {
        var data = Self.header
        data.append(try JSONEncoder().encode(self))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try Data("scenario wal".utf8).write(to: URL(fileURLWithPath: url.path(percentEncoded: false) + "-wal"))
    }

    static func read(from url: URL) throws -> LegacyStoreEnvelope {
        let data = try Data(contentsOf: url)
        guard data.starts(with: header) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(LegacyStoreEnvelope.self, from: data.dropFirst(header.count))
    }

    /// An old-app device that mirrored `trips`: one evidence record per row,
    /// at the change tag `tags` gives (nil: the row never reached the old
    /// zone, so it has no record at all).
    static func mirrored(
        _ trips: [LegacyTrip], recordNames: [UUID: String], tags: [UUID: String?],
        extraEvidence: [OldZoneEvidenceRecord] = []
    ) async throws -> LegacyStoreEnvelope {
        var evidence: [OldZoneEvidenceRecord] = []
        var pk: Int64 = 1
        for trip in trips {
            for row in LegacyRowContent.rows(of: trip) {
                defer { pk += 1 }
                guard let name = recordNames[row.rowID], let tag = tags[row.rowID] else { continue }
                evidence.append(OldZoneEvidenceRecord(
                    recordName: name, recordType: row.recordType,
                    entity: String(row.recordType.dropFirst(3)), pk: pk, changeTag: tag,
                    zoneName: LegacyCloudZone.zoneName, rowExists: true, needsUpload: false, needsCloudDelete: false))
            }
        }
        evidence += extraEvidence
        return LegacyStoreEnvelope(
            summary: evidence.isEmpty ? .noRecordMetadata(entityRowCount: trips.isEmpty ? 0 : 1) : .records(count: evidence.count),
            evidence: evidence, document: try await LegacyDocument.make(trips), trips: trips)
    }

    /// A device that never synced: no mirroring tables at all.
    static func localOnly(_ trips: [LegacyTrip]) async throws -> LegacyStoreEnvelope {
        LegacyStoreEnvelope(summary: .noMirroringTables, evidence: [],
                            document: try await LegacyDocument.make(trips), trips: trips)
    }
}

/// The legacy reader over scenario store files: version, manifests and
/// migration are recorded in plain files; the evidence is the envelope's.
nonisolated final class ScenarioLegacyReader: LegacyStoreReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _evidenceFailure: LegacyReadError?
    private(set) var migrations = 0

    init() {}

    /// Thrown by the next `mirroringEvidence` calls (an unreadable evidence read).
    var evidenceFailure: LegacyReadError? {
        get { lock.withLock { _evidenceFailure } }
        set { lock.withLock { _evidenceFailure = newValue } }
    }

    private func envelope(_ url: URL) throws(LegacyReadError) -> LegacyStoreEnvelope {
        do { return try LegacyStoreEnvelope.read(from: url) } catch {
            throw .deterministic(domain: NSCocoaErrorDomain, code: CocoaError.fileReadCorruptFile.rawValue)
        }
    }

    func detectVersion(storeAt url: URL) throws(LegacyReadError) -> Int {
        try envelope(url).schemaVersion
    }

    func writeManifest(storeAt url: URL, version: Int, to directory: URL) throws(LegacyReadError) -> [String: Int] {
        let envelope = try envelope(url)
        let counts = ["Trip": envelope.trips.count, "Stay": envelope.trips.reduce(0) { $0 + $1.stays.count }]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(counts).write(to: directory.appending(path: "manifest.json"))
        } catch {
            throw .retryable(domain: NSCocoaErrorDomain, code: (error as NSError).code)
        }
        return counts
    }

    func migrateWorkingCopy(at url: URL) throws(LegacyReadError) {
        _ = try envelope(url)
        lock.withLock { migrations += 1 }
    }

    func mirroringEvidence(storeAt url: URL, to fileURL: URL) throws(LegacyReadError) -> OldZoneEvidenceSummary {
        if let failure = evidenceFailure { throw failure }
        let envelope = try envelope(url)
        guard !envelope.evidence.isEmpty else { return envelope.summary }
        do {
            var data = Data()
            let encoder = JSONEncoder()
            for record in envelope.evidence {
                data.append(try encoder.encode(record))
                data.append(0x0A)
            }
            try data.write(to: fileURL)
        } catch {
            throw .retryable(domain: NSCocoaErrorDomain, code: (error as NSError).code)
        }
        return envelope.summary
    }
}

/// WP4's steps over scenario store files: the builder writes the envelope's
/// v15 document; the verifier checks staging holds every trip and stay of
/// it by id, with the trip names.
nonisolated struct ScenarioVerificationSteps: MigrationVerificationSteps {
    func verifyStages(_ files: MigrationRunFiles, sourceVersion: Int) throws -> MigrationStepReport {
        let envelope = try LegacyStoreEnvelope.read(from: files.migratedStore)
        return MigrationStepReport(counts: ["Trip": envelope.trips.count])
    }

    func build(_ files: MigrationRunFiles, extras: BackupExtras) throws -> MigrationStepReport {
        let envelope = try LegacyStoreEnvelope.read(from: files.migratedStore)
        try envelope.document.write(to: files.preUpdateBackup)
        try Data().write(to: files.buildArchive)
        return MigrationStepReport(counts: ["Trip": envelope.trips.count])
    }

    func verifyStaging(_ files: MigrationRunFiles) throws -> MigrationStepReport {
        let envelope = try LegacyStoreEnvelope.read(from: files.migratedStore)
        let staging = ModelContainer(
            detachedFor: Schema(StoreModelTypes.all), configuration: ModelConfiguration(url: files.stagingStore))
        try staging.attach(mustExist: true)
        defer { try? staging.closeForActivation() }
        let adapter = StoreSyncAdapter(container: staging)
        let trips = try adapter.rows(of: "trip", after: nil, limit: 10_000)
        let stays = try adapter.rows(of: "stay", after: nil, limit: 10_000)
        let expectedTrips = Dictionary(uniqueKeysWithValues: envelope.trips.map { ($0.id, $0.name) })
        let expectedStays = Set(envelope.trips.flatMap { $0.stays.map(\.id) })
        let stagedTrips = Dictionary(uniqueKeysWithValues: trips.map { ($0.id, $0.columns["custom_name"]) })
        guard Set(stagedTrips.keys) == Set(expectedTrips.keys), Set(stays.map(\.id)) == expectedStays,
              expectedTrips.allSatisfy({ stagedTrips[$0.key] == .text($0.value) }) else {
            throw MigrationStepError.verifyMismatch([.init(entity: "Trip", column: "_rows")])
        }
        return MigrationStepReport(counts: ["Trip": trips.count])
    }
}
