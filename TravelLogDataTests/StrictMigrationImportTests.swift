//
//  StrictMigrationImportTests.swift
//  TravelLogTests
//
//  The importer's `.migration` policy (TripDataImporter+Policy): every
//  branch a user restore normalizes is checked under both policies; strict
//  failures, the unstorable-value archive, the withheld side effects, the
//  `migrated` change origin, the skip-reason classification and a lossless
//  round trip through a strict import. Also the summary-provenance fix of
//  the user restore.
//
//  All places, names and dates are fictional fixtures.
//

import Testing
import Foundation
@testable import TravelLog

@MainActor
@Suite("Strict migration import", .serialized)
struct StrictMigrationImportTests {

    // MARK: Fixture

    /// Fictional places; `airport` sits on a bundled airport.
    private static let harbour = (lat: 44.3, lon: 12.9)
    private static let village = (lat: 44.1, lon: 13.1)
    private static let airport = (lat: 44.5354, lon: 11.2887)

    private static func cell(_ point: (lat: Double, lon: Double)) -> String {
        H3Service.cellIndex(latitude: point.lat, longitude: point.lon) ?? "861e8052fffffff"
    }

    private static func stay(
        _ id: UUID, _ point: (lat: Double, lon: Double), from start: String, to end: String,
        category: String = "destination", extra: [String: Any] = [:]
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "id": id.uuidString, "startTime": start, "endTime": end,
            "latitude": point.lat, "longitude": point.lon, "category": category,
            "h3IndexRes6": cell(point), "locality": "Mirto", "country": "Elyria", "isoCountryCode": "GR",
            "administrativeArea": "Isles",
        ]
        entry.merge(extra) { $1 }
        return entry
    }

    /// Ids of the rows the branch-table document holds.
    private struct BranchIDs {
        let editedTrip = UUID()
        let summaryTrip = UUID()
        let emptyTrip = UUID()
        let airportStay = UUID()
        let oddStay = UUID()
        let summaryStay = UUID()
        let homeStay = UUID()
        let temporaryHome = UUID()
        let englishTitle = UUID()
        let staleTitle = UUID()
        let revision = UUID()
    }

    /// One document reaching every branch of the policy table.
    private static func branchDocument(_ ids: BranchIDs) throws -> Data {
        try BackupFixture.document([
            "trips": [
                [
                    "id": ids.editedTrip.uuidString,
                    "startDate": "2025-05-01T08:00:00Z", "endDate": "2025-05-04T18:00:00Z",
                    "destinationSummary": "Mirto", "countryCodes": "GR",
                    // Kept without an edit flag: a user restore clears it.
                    "userEdited": false, "keptByTemporaryHome": true,
                    "aiGeneratedTitle": "Harbour Days", "titleSourceRevision": ids.revision.uuidString,
                    // Provenance without a summary.
                    "summarySourceRaw": SummarySource.deterministic.rawValue,
                    "summaryGeneratedAt": "2025-05-05T10:00:00Z", "summaryGenerationVersion": 3,
                    "stays": [
                        // Stored as no airport, on an airport.
                        stay(ids.airportStay, airport, from: "2025-05-01T08:00:00Z",
                             to: "2025-05-01T10:00:00Z", category: "transit"),
                        // A category this build does not know, temporary-home
                        // provenance on a stay that is not a home stay, and a
                        // cell string that is not a cell.
                        stay(ids.oddStay, harbour, from: "2025-05-01T12:00:00Z",
                             to: "2025-05-04T18:00:00Z", category: "futureKind", extra: [
                                "temporaryHomeID": ids.temporaryHome.uuidString,
                                "temporaryHomeRevision": 2, "h3IndexRes6": "not-a-cell",
                             ]),
                    ],
                    "localizedTitles": [
                        // English is never a variant, and the other names a
                        // different source title: neither is a winner.
                        ["id": ids.englishTitle.uuidString, "languageTag": "en", "title": "Harbour Days",
                         "sourceTitle": "Harbour Days", "sourceRevision": ids.revision.uuidString,
                         "generationVersion": 2, "updatedAt": "2025-05-05T10:00:00Z"],
                        ["id": ids.staleTitle.uuidString, "languageTag": "de", "title": "Hafentage",
                         "sourceTitle": "Old Title", "sourceRevision": ids.revision.uuidString,
                         "generationVersion": 2, "updatedAt": "2025-05-05T10:00:00Z"],
                    ],
                ],
                [
                    // A whole trip that left its summary to the restore.
                    "id": ids.summaryTrip.uuidString,
                    "startDate": "2025-06-01T08:00:00Z", "endDate": "2025-06-03T18:00:00Z",
                    "destinationSummary": "", "countryCodes": "GR",
                    "stays": [stay(ids.summaryStay, village, from: "2025-06-01T08:00:00Z",
                                   to: "2025-06-03T18:00:00Z")],
                ],
                [
                    // Completed, empty, and owned by nothing.
                    "id": ids.emptyTrip.uuidString,
                    "startDate": "2025-07-01T08:00:00Z", "endDate": "2025-07-02T08:00:00Z",
                ],
            ],
            "homeStays": [
                // Stamped by a revision above the declaration's.
                stay(ids.homeStay, village, from: "2025-03-01T08:00:00Z", to: "2025-03-02T08:00:00Z",
                     category: "home", extra: [
                        "temporaryHomeID": ids.temporaryHome.uuidString, "temporaryHomeRevision": 9,
                     ]),
            ],
            "temporaryHomes": [[
                "id": ids.temporaryHome.uuidString, "label": "Summer Studio",
                "latitude": village.lat, "longitude": village.lon, "radiusKm": 3.5,
                "startedAt": "2025-02-01T00:00:00Z", "endedAt": "2025-04-01T00:00:00Z",
                "coverageRevision": 3, "keptTripIDs": [ids.editedTrip.uuidString],
            ]],
        ])
    }

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("StrictMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// An importer whose device-state seams point at throwaway suites and a
    /// throwaway Removed Trips directory.
    private struct Seams {
        let reconciliationSuite = "StrictMigration-queue-\(UUID().uuidString)"
        let aliasSuite = "StrictMigration-alias-\(UUID().uuidString)"
        let queue: URL

        func importer(_ container: ModelContainer, _ policy: ImportPolicy) async -> TripDataImporter {
            let importer = TripDataImporter(modelContainer: container, policy: policy)
            await importer.setReconciliationDefaultsSuiteForTesting(reconciliationSuite)
            await importer.setHomeAliasDefaultsSuiteForTesting(aliasSuite)
            await importer.setRemovedTripsDirectoryForTesting(queue)
            return importer
        }

        func clear() {
            UserDefaults(suiteName: reconciliationSuite)?.removePersistentDomain(forName: reconciliationSuite)
            UserDefaults(suiteName: aliasSuite)?.removePersistentDomain(forName: aliasSuite)
            try? FileManager.default.removeItem(at: queue)
        }
    }

    private func stagingContainer() throws -> ModelContainer {
        let container = ModelContainer(
            detachedFor: TestSupport.schema,
            configuration: ModelConfiguration(url: TestSupport.temporaryStoreURL()))
        container.defaultChangeOrigin = StoreChangeRecord.migrated
        try container.attach(mustExist: false)
        return container
    }

    private func strictImport(_ data: Data, into container: ModelContainer, seams: Seams) async throws
        -> MigrationImportOutcome {
        let payload = try TripDataImporter.parse(data, policy: .migration)
        let importer = await seams.importer(container, .migration)
        return try await importer.importForMigration(from: payload)
    }

    private func violation(_ error: any Error) -> StrictImportError? { error as? StrictImportError }

    // MARK: Branch table

    @Test("every normalizing branch: a user restore normalizes, the strict import keeps the row as stored")
    func branchTableBothPolicies() async throws {
        let ids = BranchIDs()
        let data = try Self.branchDocument(ids)
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }

        // User restore.
        let restoreStore = try TestSupport.makeInMemoryContainer()
        let restorer = await seams.importer(restoreStore, .userRestore)
        let restored = await restorer.importTrips(from: try TripDataImporter.parse(data))
        #expect(!restored.saveFailed)
        #expect(restored.ledger[.trip].skipped[.emptyTrip] == 1)
        #expect(restored.ledger[.tripTitleVariant].skipped[.notTitleWinner] == 2)

        // Strict import.
        let staging = try stagingContainer()
        let strict = try await strictImport(data, into: staging, seams: seams)
        #expect(strict.unexplained == 0 && strict.archived.isEmpty)
        #expect(strict[.trip].imported == 3 && strict[.stay].imported == 4)
        #expect(strict[.tripTitleVariant].imported == 2)

        let user = ModelContext(restoreStore)
        let kept = ModelContext(staging)
        func stay(_ context: ModelContext, _ id: UUID) throws -> Stay {
            try #require(try context.fetch(FetchDescriptor<Stay>(predicate: #Predicate { $0.id == id })).first)
        }
        func trip(_ context: ModelContext, _ id: UUID) throws -> Trip? {
            try context.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first
        }

        // `restoredIsAirport`: recomputed vs the stored flag.
        #expect(try stay(user, ids.airportStay).isAirport == true)
        #expect(try stay(kept, ids.airportStay).isAirport == false)
        // Unknown `categoryRaw`: the default vs the raw value.
        #expect(try stay(user, ids.oddStay).categoryRaw == StayCategory.unclassified.rawValue)
        #expect(try stay(kept, ids.oddStay).categoryRaw == "futureKind")
        // A cell string that is not a cell: derived again vs as stored.
        #expect(try stay(user, ids.oddStay).h3IndexRes6 == Self.cell(Self.harbour))
        #expect(try stay(kept, ids.oddStay).h3IndexRes6 == "not-a-cell")
        // Temporary-home provenance on a non-home stay: dropped vs kept.
        #expect(try stay(user, ids.oddStay).temporaryHomeID == nil)
        #expect(try stay(kept, ids.oddStay).temporaryHomeID == ids.temporaryHome)
        #expect(try stay(kept, ids.oddStay).temporaryHomeRevision == 2)
        // The revision clamp: to the declaration's 3 vs the stored 9.
        #expect(try stay(user, ids.homeStay).temporaryHomeRevision == 3)
        #expect(try stay(kept, ids.homeStay).temporaryHomeRevision == 9)
        // `keptByTemporaryHome` without an edit: cleared vs kept.
        #expect(try trip(user, ids.editedTrip)?.keptByTemporaryHome == false)
        #expect(try trip(kept, ids.editedTrip)?.keptByTemporaryHome == true)
        // Title selection: non-winners dropped vs every variant as stored.
        #expect(try trip(user, ids.editedTrip)?.localizedTitles?.isEmpty != false)
        let keptTitles = try #require(try trip(kept, ids.editedTrip)?.localizedTitles)
        #expect(Set(keptTitles.map(\.id)) == [ids.englishTitle, ids.staleTitle])
        #expect(try trip(kept, ids.editedTrip)?.aiGeneratedTitle == "Harbour Days")
        #expect(try trip(kept, ids.editedTrip)?.titleSourceRevision == ids.revision)
        // Summary provenance without a summary: restored by both.
        for context in [user, kept] {
            let row = try #require(try trip(context, ids.editedTrip))
            #expect(row.aiGeneratedSummary == nil)
            #expect(row.summarySourceRaw == SummarySource.deterministic.rawValue)
            #expect(row.summaryGenerationVersion == 3)
            #expect(row.summaryGeneratedAt == ISO8601DateFormatter().date(from: "2025-05-05T10:00:00Z"))
        }
        // `recomputeSummary`: derived for a whole trip left empty vs as stored.
        #expect(try trip(user, ids.summaryTrip)?.destinationSummary.isEmpty == false)
        #expect(try trip(kept, ids.summaryTrip)?.destinationSummary == "")
        // Owned-empty rule: an unowned empty trip dropped vs landed.
        #expect(try trip(user, ids.emptyTrip) == nil)
        #expect(try trip(kept, ids.emptyTrip) != nil)
        // Temporary-home declaration debt: queued vs withheld.
        let queue = UserDefaults(suiteName: seams.reconciliationSuite)?
            .dictionary(forKey: CoverageReconciliationQueue.pendingKey)
        #expect(queue?.isEmpty == false)
        #expect(strict.sideEffects.withheld[.coverageReconciliation] == 1)
        #expect(try kept.fetch(FetchDescriptor<TemporaryHome>()).first?.coverageRevision == 3)
        #expect(try kept.fetch(FetchDescriptor<TemporaryHome>()).first?.keptTripIDSet == [ids.editedTrip])
    }

    @Test("`existingTripIDs`: a user restore skips a stored trip, the strict import refuses a non-empty store")
    func storedTripBothPolicies() async throws {
        let ids = BranchIDs()
        let data = try Self.branchDocument(ids)
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }

        let restoreStore = try TestSupport.makeInMemoryContainer()
        let restorer = await seams.importer(restoreStore, .userRestore)
        _ = await restorer.importTrips(from: try TripDataImporter.parse(data))
        let again = await restorer.importTrips(from: try TripDataImporter.parse(data))
        #expect(again.skippedExistingTrips == 2 && again.ledger[.trip].skipped[.alreadyStored] == 2)

        let staging = try stagingContainer()
        let context = ModelContext(staging)
        context.insert(Trip(startDate: Date(timeIntervalSinceReferenceDate: 780_000_000)))
        try context.save()
        await #expect(throws: StrictImportError.strictViolation(section: "store", index: 0, reason: .storeNotEmpty)) {
            _ = try await strictImport(data, into: staging, seams: seams)
        }
    }

    @Test("a strict importer's importTrips runs the strict import; a user restore can't run it")
    func policyEntryPoints() async throws {
        let data = try Self.branchDocument(BranchIDs())
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }

        let staging = try stagingContainer()
        let strict = await seams.importer(staging, .migration)
        let outcome = await strict.importTrips(from: try TripDataImporter.parse(data, policy: .migration))
        #expect(!outcome.saveFailed && outcome.insertedTrips == 3 && outcome.insertedStays == 4)
        #expect(await strict.pendingGeocodes().isEmpty)

        let other = try stagingContainer()
        let lenient = await seams.importer(other, .migration)
        await #expect(throws: StrictImportError.strictViolation(section: "payload", index: 0, reason: .lenientPayload)) {
            _ = try await lenient.importForMigration(from: try TripDataImporter.parse(data))
        }
        let restorer = await seams.importer(other, .userRestore)
        await #expect(throws: StrictImportError.strictViolation(section: "importer", index: 0, reason: .wrongPolicy)) {
            _ = try await restorer.importForMigration(from: try TripDataImporter.parse(data, policy: .migration))
        }
        #expect(try !other.isPopulated())
    }

    // MARK: Skip reasons

    @Test("every skip reason is classified: a user restore skips it, the strict import never does")
    func skipReasonsClassified() {
        for reason in RestoreSkipReason.allCases {
            #expect(ImportPolicy.userRestore.handling(of: reason) == .skipped)
            #expect(ImportPolicy.migration.handling(of: reason) != .skipped, "\(reason)")
        }
    }

    // MARK: Strict failures

    private static func minimalTrip(_ id: UUID = UUID(), stays: [[String: Any]] = []) -> [String: Any] {
        ["id": id.uuidString, "startDate": "2025-05-01T08:00:00Z", "endDate": "2025-05-02T08:00:00Z",
         "stays": stays]
    }

    private static let failures: [(String, [String: Any], StrictImportError)] = {
        let stayID = UUID()
        let homeID = UUID()
        let homeEntry: [String: Any] = [
            "id": homeID.uuidString, "latitude": 44.1, "longitude": 13.1,
            "startedAt": "2025-02-01T00:00:00Z",
        ]
        let aStay = stay(stayID, harbour, from: "2025-05-01T08:00:00Z", to: "2025-05-01T10:00:00Z")
        let cellIndex = cell(harbour)
        return [
            ("an undecodable trip", ["trips": [minimalTrip(), ["id": "not-a-uuid"]]],
             .strictViolation(section: "trips", index: 1, reason: .undecodable)),
            ("an undecodable stay of a trip", ["trips": [minimalTrip(stays: [aStay, ["id": UUID().uuidString]])]],
             .strictViolation(section: "trips[0].stays", index: 1, reason: .undecodable)),
            ("an undecodable title", ["trips": [{
                var trip = minimalTrip()
                trip["localizedTitles"] = [["id": UUID().uuidString, "languageTag": "de"]]
                return trip
            }()]], .strictViolation(section: "trips[0].localizedTitles", index: 0, reason: .undecodable)),
            ("an undecodable Visit", ["trips": [], "visits": [["id": UUID().uuidString]]],
             .strictViolation(section: "visits", index: 0, reason: .undecodable)),
            ("a stay id repeated across sections", ["trips": [minimalTrip(stays: [aStay])], "unassignedStays": [aStay]],
             .strictViolation(section: "unassignedStays", index: 0, reason: .skip(.duplicateInFile))),
            ("a repeated Home id", ["trips": [], "homes": [homeEntry, homeEntry]],
             .strictViolation(section: "homes", index: 1, reason: .skip(.duplicateInFile))),
            ("a removed temporary home without its date", ["trips": [], "removedTemporaryHomes": [
                ["id": UUID().uuidString, "latitude": 44.1, "longitude": 13.1, "startedAt": "2025-02-01T00:00:00Z"]]],
             .strictViolation(section: "removedTemporaryHomes", index: 0, reason: .skip(.noRemovalDate))),
            ("a live temporary home with a removal date", ["trips": [], "temporaryHomes": [
                ["id": UUID().uuidString, "latitude": 44.1, "longitude": 13.1, "startedAt": "2025-02-01T00:00:00Z",
                 "removedAt": "2025-03-01T00:00:00Z"]]],
             .strictViolation(section: "temporaryHomes", index: 0, reason: .removalOnLiveEntry)),
            ("a temporary home both live and removed", ["trips": [], "temporaryHomes": [
                ["id": homeID.uuidString, "latitude": 44.1, "longitude": 13.1, "startedAt": "2025-02-01T00:00:00Z"]],
             "removedTemporaryHomes": [
                ["id": homeID.uuidString, "latitude": 44.1, "longitude": 13.1, "startedAt": "2025-02-01T00:00:00Z",
                 "removedAt": "2025-03-01T00:00:00Z"]]],
             .strictViolation(section: "removedTemporaryHomes", index: 0, reason: .skip(.removedInFile))),
            ("a hex cell under another id", ["trips": [], "hexVisits": [
                ["id": UUID().uuidString, "h3Index": cellIndex, "firstVisited": "2025-05-01T08:00:00Z",
                 "lastVisited": "2025-05-01T08:00:00Z"]]],
             .strictViolation(section: "hexVisits", index: 0, reason: .naturalKeyMismatch)),
            ("a repeated hex cell", ["trips": [], "hexVisits": Array(repeating: [
                "id": BackupNaturalKey.id(entity: .hexVisit, key: cellIndex).uuidString, "h3Index": cellIndex,
                "firstVisited": "2025-05-01T08:00:00Z", "lastVisited": "2025-05-01T08:00:00Z"] as [String: Any],
                count: 2)],
             .strictViolation(section: "hexVisits", index: 1, reason: .skip(.duplicateInFile))),
            ("an undecodable ping", ["trips": [], "pings": [
                ["id": UUID().uuidString, "timestamp": "2025-05-01T08:00:00Z", "latitude": 44.3, "longitude": 12.9],
                ["id": UUID().uuidString]]],
             .strictViolation(section: "pings", index: 1, reason: .undecodable)),
            ("a repeated ping id", ["trips": [], "pings": Array(repeating: [
                "id": stayID.uuidString, "timestamp": "2025-05-01T08:00:00Z", "latitude": 44.3,
                "longitude": 12.9] as [String: Any], count: 2)],
             .strictViolation(section: "pings", index: 1, reason: .skip(.duplicateInFile))),
        ]
    }()

    @Test("a document the store cannot take as stored fails the strict import, naming where and why")
    func strictFailures() async throws {
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        for (name, root, expected) in Self.failures {
            let data = try BackupFixture.document(root)
            do {
                _ = try await strictImport(data, into: try stagingContainer(), seams: seams)
                Issue.record("\(name): no violation")
            } catch {
                #expect(violation(error) == expected, "\(name): \(error)")
                #expect(!"\(error)".contains("44.3"), "\(name): the error carries no value")
            }
        }
    }

    // MARK: Values

    @Test("a 3,000-byte name survives the strict import; a user restore drops the trip")
    func longNameSurvives() async throws {
        let name = String(repeating: "Lantern ", count: 375)
        #expect(name.utf8.count == 3_000)
        let tripID = UUID()
        var trip = Self.minimalTrip(tripID, stays: [
            Self.stay(UUID(), Self.harbour, from: "2025-05-01T08:00:00Z", to: "2025-05-01T10:00:00Z")])
        trip["customName"] = name
        let data = try BackupFixture.document(["trips": [trip]])
        #expect(try TripDataImporter.parse(data).malformedTrips == 1)

        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let staging = try stagingContainer()
        let outcome = try await strictImport(data, into: staging, seams: seams)
        #expect(outcome[.trip].imported == 1)
        let stored = try ModelContext(staging).fetch(FetchDescriptor<Trip>()).first
        #expect(stored?.customName == name)
    }

    @Test("NaN goes to the archive with its row and field names; Infinity lands as stored")
    func unstorableValuesArchived() async throws {
        let nanStay = UUID()
        let infiniteStay = UUID()
        let nanPing = UUID()
        let keptPing = UUID()
        let tripID = UUID()
        let data = try BackupFixture.document([
            "trips": [Self.minimalTrip(tripID, stays: [
                Self.stay(nanStay, Self.harbour, from: "2025-05-01T08:00:00Z", to: "2025-05-01T10:00:00Z",
                          extra: ["distanceFromHomeKm": "NaN", "avgTemperatureC": "NaN"]),
                Self.stay(infiniteStay, Self.village, from: "2025-05-01T12:00:00Z", to: "2025-05-02T08:00:00Z",
                          extra: ["distanceFromHomeKm": "Infinity"]),
            ])],
            "pings": [
                ["id": nanPing.uuidString, "timestamp": "2025-05-01T08:00:00Z", "latitude": 44.3,
                 "longitude": 12.9, "horizontalAccuracy": "NaN"],
                ["id": keptPing.uuidString, "timestamp": "2025-05-01T09:00:00Z", "latitude": 44.3,
                 "longitude": 12.9, "altitude": "-Infinity"],
            ],
        ])
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let staging = try stagingContainer()
        let outcome = try await strictImport(data, into: staging, seams: seams)

        #expect(outcome.unexplained == 0)
        #expect(outcome[.stay] == MigrationTally(fileEntries: 2, imported: 1, archived: 1))
        #expect(outcome[.locationPing] == MigrationTally(fileEntries: 2, imported: 1, archived: 1))
        #expect(outcome.archivedByReason == [.unstorableValue: 2])
        let archivedStay = try #require(outcome.archived.first { $0.id == nanStay })
        #expect(archivedStay.entity == .stay)
        #expect(archivedStay.fields == ["avgTemperatureC", "distanceFromHomeKm"])
        let line = try JSONSerialization.jsonObject(with: try archivedStay.jsonLine()) as? [String: Any]
        let row = try #require(line?["row"] as? [String: Any])
        #expect(row["distanceFromHomeKm"] as? String == "NaN")
        #expect(row["id"] as? String == nanStay.uuidString)
        #expect(line?["reason"] as? String == "unstorableValue")
        #expect(outcome.archived.first { $0.id == nanPing }?.fields == ["horizontalAccuracy"])

        let context = ModelContext(staging)
        let stays = try context.fetch(FetchDescriptor<Stay>())
        #expect(stays.map(\.id) == [infiniteStay])
        #expect(stays.first?.distanceFromHomeKm == .infinity)
        let pings = try context.fetch(FetchDescriptor<LocationPing>())
        #expect(pings.map(\.id) == [keptPing])
        #expect(pings.first?.altitude == -.infinity)
    }

    @Test("a trip holding NaN is archived with its stays and titles")
    func unstorableTripArchivesItsGraph() async throws {
        let tripID = UUID()
        let stayID = UUID()
        let titleID = UUID()
        var trip = Self.minimalTrip(tripID, stays: [
            Self.stay(stayID, Self.harbour, from: "2025-05-01T08:00:00Z", to: "2025-05-01T10:00:00Z")])
        trip["summaryGeneratedAt"] = "NaN"
        trip["localizedTitles"] = [["id": titleID.uuidString, "languageTag": "de", "title": "Hafentage",
                                    "sourceTitle": "Harbour Days", "generationVersion": 2,
                                    "updatedAt": "2025-05-05T10:00:00Z"]]
        let data = try BackupFixture.document(["trips": [trip]])
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let staging = try stagingContainer()
        let outcome = try await strictImport(data, into: staging, seams: seams)
        #expect(outcome.unexplained == 0)
        #expect(outcome.archived.map(\.id) == [tripID, stayID, titleID])
        #expect(outcome.archived.map(\.reason) == [.unstorableValue, .parentUnstorable, .parentUnstorable])
        #expect(outcome.archived.first?.fields == ["summaryGeneratedAt"])
        // The trip's own entry holds the trip without its stays and titles.
        let row = try JSONSerialization.jsonObject(with: try #require(outcome.archived.first).row) as? [String: Any]
        #expect((row?["stays"] as? [Any])?.isEmpty == true)
        #expect(try !staging.isPopulated())
    }

    @Test("a root member named twice fails instead of losing its first value")
    func repeatedRootMemberFails() throws {
        let home: [String: Any] = ["id": UUID().uuidString, "label": "Harbour Flat", "latitude": 44.3,
                                   "longitude": 12.9, "radiusKm": 5.0, "startedAt": 700_000_000.0]
        let normal = try BackupFixture.document(["trips": [Any](), "homes": [home]])
        // The scanner keeps the last `homes`: the full one goes first, so it is
        // the value the member map drops.
        var text = try #require(String(data: normal, encoding: .utf8))
        let homes = try #require(text.range(of: #""homes":\[.*?\],"#, options: .regularExpression))
        let first = String(text[homes])
        text.replaceSubrange(homes, with: first + #""homes":[],"#)
        #expect(throws: StrictImportError.strictViolation(section: "homes", index: 0, reason: .repeatedMember)) {
            try TripDataImporter.parse(Data(text.utf8), policy: .migration)
        }
        // The user restore keeps its lenient last-value reading.
        #expect(try TripDataImporter.parse(Data(text.utf8)).homes.isEmpty)
    }

    // MARK: Side state and origin

    @Test("the strict import changes no device state and stamps every change `migrated`")
    func noSideStateAndMigratedOrigin() async throws {
        let ids = BranchIDs()
        var root = try JSONSerialization.jsonObject(with: try Self.branchDocument(ids)) as! [String: Any]
        root["homes"] = [["id": UUID().uuidString, "label": "Harbour Flat", "latitude": 43.2, "longitude": 11.7,
                          "radiusKm": 12.5, "startedAt": 700_000_000.0]]
        root["unassignedStays"] = [Self.stay(UUID(), Self.village, from: "2025-08-01T08:00:00Z",
                                              to: "2025-08-01T10:00:00Z", extra: [
                                                "administrativeArea": NSNull(), "locality": NSNull()])]
        root["visits"] = [["id": UUID().uuidString, "arrivalDate": 770_000_000.0, "latitude": 44.3,
                           "longitude": 12.9, "horizontalAccuracy": 20.0, "receivedAt": 770_000_000.0,
                           "isProcessed": true]]
        root["favouriteTripIDs"] = [ids.editedTrip.uuidString]
        root["rememberedCountryCodes"] = ["PT"]
        root["removedTrips"] = [[
            "id": UUID().uuidString, "dissolvedAt": 780_000_000.0, "displayName": "Kalivo",
            "startDate": 779_000_000.0, "endDate": 779_100_000.0, "isComplete": true,
            "destinationSummary": "Kalivo", "countryCodes": "GR", "classifiedByAI": false,
            "sourceRaw": DataSource.liveSLC.rawValue, "userEdited": true, "keptByTemporaryHome": false,
            "stays": [[String: Any]](),
        ]]
        root["pings"] = [["id": UUID().uuidString, "timestamp": "2025-05-01T08:00:00Z", "latitude": 44.3,
                          "longitude": 12.9]]
        let data = try BackupFixture.document(root)

        // The latches and the title fingerprint live in the standard suite.
        let standard = UserDefaults.standard
        let watchedKeys = [
            AppDelegate.offlineGeocoderBackfillCompletedKey, AppDelegate.visitStayRelinkCompletedKey,
            AppDelegate.tripSummaryMetroRefreshCompletedKey, TripTitleStore.activeHomeTitleFingerprintKey,
        ]
        let saved = watchedKeys.map { standard.object(forKey: $0) }
        defer { for (key, value) in zip(watchedKeys, saved) { standard.set(value, forKey: key) } }
        for key in watchedKeys { standard.set("sentinel", forKey: key) }

        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let staging = try stagingContainer()
        let outcome = try await strictImport(data, into: staging, seams: seams)
        #expect(outcome.unexplained == 0)

        for key in watchedKeys { #expect(standard.string(forKey: key) == "sentinel", "\(key)") }
        #expect(UserDefaults(suiteName: seams.reconciliationSuite)?.dictionaryRepresentation()
            .keys.contains(CoverageReconciliationQueue.pendingKey) == false)
        #expect(UserDefaults(suiteName: seams.aliasSuite)?.object(forKey: PlacesDeduplicator.homeAliasesKey) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: seams.queue.path).isEmpty)
        #expect(outcome.sideEffects.withheld[.removedTripsQueue] == 1)
        #expect(outcome.sideEffects.withheld[.favourites] == 1)
        #expect(outcome.sideEffects.withheld[.rememberedCountries] == 1)
        #expect(outcome.sideEffects.withheld[.homeAliases] == 1)
        #expect(outcome.sideEffects.withheld[.geocodeHeal] == 1)
        #expect((outcome.sideEffects.withheld[.latchClears] ?? 0) > 0)

        // Every change the import logged is a migrated one, pings included.
        let context = ModelContext(staging)
        let changes = try context.changes(after: StoreChangeToken(store: try staging.storeID(), seq: 0))
        #expect(changes.count == outcome.tallies.values.reduce(0) { $0 + $1.imported })
        #expect(changes.allSatisfy { $0.origin == StoreChangeRecord.migrated })
        #expect(changes.contains { $0.identifier.entityName == "LocationPing" })
    }

    @Test("the strict import stamps `migrated` even when the container's default origin is local")
    func migratedOriginWithoutContainerDefault() async throws {
        let container = try ModelContainer(
            for: TestSupport.schema, configurations: ModelConfiguration(url: TestSupport.temporaryStoreURL()))
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        _ = try await strictImport(try Self.branchDocument(BranchIDs()), into: container, seams: seams)
        let changes = try ModelContext(container).changes(
            after: StoreChangeToken(store: try container.storeID(), seq: 0))
        #expect(!changes.isEmpty && changes.allSatisfy { $0.origin == StoreChangeRecord.migrated })
    }

    // MARK: Provenance fix (user restore)

    @Test("a user restore brings back summary provenance without a summary, and only known sources")
    func userRestoreProvenanceWithoutSummary() async throws {
        let known = UUID()
        let unknown = UUID()
        func trip(_ id: UUID, source: String) -> [String: Any] {
            var trip = Self.minimalTrip(id, stays: [
                Self.stay(UUID(), Self.harbour, from: "2025-05-01T08:00:00Z", to: "2025-05-01T10:00:00Z")])
            trip["summarySourceRaw"] = source
            trip["summaryGeneratedAt"] = "2025-05-03T08:00:00Z"
            trip["summaryGenerationVersion"] = 4
            return trip
        }
        let data = try BackupFixture.document([
            "trips": [trip(known, source: SummarySource.foundationModels.rawValue), trip(unknown, source: "chatbot")],
        ])
        let container = try TestSupport.makeInMemoryContainer()
        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let importer = await seams.importer(container, .userRestore)
        let outcome = await importer.importTrips(from: try TripDataImporter.parse(data))
        #expect(!outcome.saveFailed)
        let trips = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        let restored = try #require(trips.first { $0.id == known })
        #expect(restored.aiGeneratedSummary == nil)
        #expect(restored.summarySourceRaw == SummarySource.foundationModels.rawValue)
        #expect(restored.summaryGenerationVersion == 4)
        #expect(restored.summaryGeneratedAt != nil)
        #expect(trips.first { $0.id == unknown }?.summarySourceRaw == nil)
    }

    // MARK: Round trip

    /// A store with every model, every attribute away from its default.
    private func populate(_ container: ModelContainer) throws -> BackupExtras {
        let context = ModelContext(container)
        func at(_ hours: Double) -> Date {
            Date(timeIntervalSinceReferenceDate: 812_345_678.123_456_7 + hours * 3600)
        }
        let home = Home(label: "Harbour Flat", latitude: 43.2, longitude: 11.7, radiusKm: 12.5, startedAt: at(-9000))
        home.locality = "Portoleva"
        home.administrativeArea = "West Coast"
        home.country = "Elyria"
        home.isoCountryCode = "GR"
        home.endedAt = at(9000)
        context.insert(home)
        let temporary = TemporaryHome(label: "Summer Studio", latitude: Self.village.lat, longitude: Self.village.lon,
                                      startedAt: at(-400), endedAt: at(400))
        temporary.radiusKm = 3.5
        temporary.locality = "Kalivo"
        temporary.timeZoneIdentifier = "Europe/Athens"
        temporary.createdAt = at(-401.5)
        temporary.modifiedAt = at(-300.25)
        temporary.coverageRevision = 7
        context.insert(temporary)
        let removed = TemporaryHome(label: "Old Cabin", latitude: Self.harbour.lat, longitude: Self.harbour.lon,
                                    startedAt: at(-2000), endedAt: at(-1900))
        removed.removedAt = at(-1700)
        removed.coverageRevision = 3
        context.insert(removed)
        let place = RoutinePlace(label: "Studio Desk", latitude: 43.21, longitude: 11.71, radiusMeters: 240,
                                 startedAt: at(-5000))
        place.isActive = false
        place.endedAt = at(-100)
        context.insert(place)
        let correction = HomeAreaOverride(kind: .exclude, centerLatitude: 44.12, centerLongitude: 13.12,
                                          radiusKm: 4.25, homeID: home.id, sourceTripName: "Lantern Weekend")
        correction.createdAt = at(-50.5)
        context.insert(correction)

        let trip = Trip(startDate: at(0), source: .photoImport)
        trip.endDate = at(72)
        trip.isComplete = true
        trip.customName = "Lantern Isles"
        trip.destinationSummary = "Mirto, Kalivo"
        trip.countryCodes = "GR"
        trip.aiGeneratedTitle = "Lantern Isles Escape"
        trip.titleSourceRevision = UUID()
        trip.aiGeneratedSummary = "Three bright days between two harbours."
        trip.summaryGeneratedAt = at(80.75)
        trip.summaryGenerationVersion = 4
        trip.summarySourceRaw = "foundationModels"
        trip.classifiedByAI = true
        trip.userEdited = true
        trip.keptByTemporaryHome = true
        context.insert(trip)
        temporary.keptTripIDs = trip.id.uuidString
        context.insert(TripTitleVariant(
            languageTag: "de", title: "Lanterninseln Auszeit", sourceTitle: "Lantern Isles Escape",
            sourceRevision: trip.titleSourceRevision, generationVersion: 3, updatedAt: at(81.5), trip: trip))

        let ping = LocationPing(timestamp: at(1), latitude: Self.harbour.lat, longitude: Self.harbour.lon,
                                horizontalAccuracy: 8.5, h3IndexRes6: Self.cell(Self.harbour), altitude: 12.25,
                                verticalAccuracy: 3.5, source: .photoImport)
        ping.locality = "Mirto"
        ping.subLocality = "Old Port"
        ping.isGeocoded = true
        ping.isProcessed = true
        context.insert(ping)

        func stay(_ point: (lat: Double, lon: Double), from start: Double, to end: Double,
                  category: StayCategory) -> Stay {
            let row = Stay(startTime: at(start), endTime: at(end), centroidLatitude: point.lat,
                           centroidLongitude: point.lon, h3IndexRes6: Self.cell(point), pingCount: 23,
                           distanceFromHomeKm: 345.75, pingIDs: [ping.id], source: .photoImport,
                           timeZoneIdentifier: "Europe/Athens")
            row.durationMinutes = Int((end - start) * 60)
            row.locality = "Mirto"
            row.administrativeArea = "Isles"
            row.country = "Elyria"
            row.isoCountryCode = "GR"
            row.subLocality = "Old Port"
            row.metroName = "Mirto Bay"
            row.islandName = "Lantern"
            row.weatherData = Data([1, 2, 3, 4, 250])
            row.avgTemperatureC = 24.5
            row.weatherConditionRaw = "clear"
            row.precipitationMm = 0.75
            row.dayKey = at(start - 1)
            row.transitFromPreviousRaw = TransitMode.flight.rawValue
            row.distanceFromPreviousKm = 210.5
            row.stepsWalked = 8123
            row.category = category
            row.userOverridden = true
            row.continuesPreviousTrip = true
            return row
        }
        let first = stay(Self.harbour, from: 1, to: 20, category: .destination)
        first.trip = trip
        first.orderInTrip = 0
        context.insert(first)
        let second = stay(Self.airport, from: 30, to: 32, category: .transit)
        second.isAirport = true
        second.trip = trip
        second.orderInTrip = 1
        context.insert(second)
        let tripless = stay(Self.village, from: 200, to: 210, category: .destination)
        tripless.orderInTrip = 4
        context.insert(tripless)
        let homeStay = stay(Self.village, from: -380, to: -360, category: .home)
        homeStay.setTemporaryHomeProvenance(temporary.id, revision: 6)
        context.insert(homeStay)

        let hex = HexVisit(h3Index: Self.cell(Self.harbour), firstVisited: at(1),
                           centerLatitude: Self.harbour.lat, centerLongitude: Self.harbour.lon)
        hex.lastVisited = at(20)
        hex.visitCount = 5
        hex.locality = "Mirto"
        context.insert(hex)
        context.insert(Visit(arrivalDate: at(1.25), departureDate: at(19.5), latitude: Self.harbour.lat,
                             longitude: Self.harbour.lon, horizontalAccuracy: 35.5, receivedAt: at(1.3),
                             stayID: first.id, isProcessed: true))
        let hidden = HiddenPhoto(localIdentifier: "LOCAL-H/L0/001", tripID: trip.id)
        hidden.cloudIdentifier = "CLOUD-H"
        hidden.hiddenAt = at(90.5)
        context.insert(hidden)
        let pinned = PinnedPhoto(localIdentifier: "LOCAL-P/L0/001", tripID: trip.id)
        pinned.pinnedAt = at(91.5)
        context.insert(pinned)
        let wrapped = YearWrapped(year: 2026)
        wrapped.generatedAt = at(100.5)
        wrapped.viewedAt = at(101.5)
        wrapped.statsData = Data([9, 8, 7, 6])
        wrapped.yearNarrative = "A year of harbours."
        wrapped.yearNarrativeSourceRaw = "deterministic"
        wrapped.weatherCoverage = 0.75
        wrapped.transitCoverage = 0.5
        context.insert(wrapped)
        let planned = PlannedTrip(eventExternalIdentifier: "EXT-1", eventLocalIdentifier: "LOC-1",
                                  title: "Lantern Return", startDate: at(500), endDate: at(560),
                                  isAllDay: true, locationText: "Mirto")
        planned.resolvedLatitude = Self.harbour.lat
        planned.resolvedLongitude = Self.harbour.lon
        planned.distanceFromHomeKm = 345.5
        planned.confidenceRaw = "high"
        planned.statusRaw = "matched"
        planned.matchedTripID = trip.id
        planned.forecastWeatherData = Data([5, 5, 5])
        planned.createdAt = at(400.5)
        planned.lastSeenAt = at(450.5)
        context.insert(planned)
        let importState = PhotoImportState(originDeviceID: "device-fixture")
        importState.startedAt = at(-20.5)
        importState.completedAt = at(-10.5)
        importState.statusRaw = "completed"
        importState.totalAssetCount = 120
        importState.lastError = "fixture warning"
        importState.lastUpdated = at(-10.25)
        importState.cancelRequested = true
        context.insert(importState)
        try context.save()

        var extras = BackupExtras()
        extras.favouriteTripIDs = [trip.id]
        extras.rememberedCountryCodes = ["GR"]
        extras.appVersion = "fixture"
        return extras
    }

    /// Each section's records by id; `exportDate` is when, not what.
    private func sections(_ data: Data) throws -> [String: Any] {
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var result: [String: Any] = [:]
        for (key, value) in root where key != "exportDate" {
            if let entries = value as? [[String: Any]], entries.allSatisfy({ $0["id"] != nil }) {
                result[key] = Dictionary(entries.map { ("\($0["id"]!)", $0) }, uniquingKeysWith: { $1 })
            } else {
                result[key] = value
            }
        }
        return result
    }

    @Test("every model and attribute survives export, strict import into staging and export again")
    func strictRoundTripIsLossless() async throws {
        let source = try TestSupport.makeInMemoryContainer()
        let extras = try populate(source)
        let original = try await ExportSnapshotter(modelContainer: source).exportData(extras)

        let seams = Seams(queue: try scratchDirectory())
        defer { seams.clear() }
        let staging = try stagingContainer()
        let outcome = try await strictImport(original, into: staging, seams: seams)
        #expect(outcome.unexplained == 0 && outcome.archived.isEmpty)
        for entity in BackupEntity.allCases {
            #expect(outcome[entity].imported > 0, "\(entity.rawValue)")
        }

        let again = try await ExportSnapshotter(modelContainer: staging).exportData(extras)
        let lhs = try sections(original) as NSDictionary
        let rhs = try sections(again) as NSDictionary
        #expect(lhs.isEqual(rhs))
    }
}
