//
//  MigrationBuildTests.swift
//  TravelLogDataTests
//
//  Stages 1-3 of the v15 build (plan 1.5) end to end on made-up manifests:
//  build -> strict import -> verify. Every case must verify with zero
//  mismatches, and the survivors, archive lines and relationship rewrites
//  are checked against the duplicate-UUID rules directly.
//

import Testing
import Foundation
@testable import TravelLog

@Suite("Migration build stages", .serialized)
struct MigrationBuildTests {
    typealias R = MigrationRows

    private func run(_ rows: [BackupEntity: [R.Row]]) async throws -> MigrationTestSupport.PipelineRun {
        let directory = try MigrationTestSupport.workDirectory()
        let post = try MigrationTestSupport.writeManifest(rows, to: directory.appendingPathComponent("manifest-post"))
        let run = try await MigrationTestSupport.runPipeline(post: post, in: directory)
        #expect(run.report.mismatches == [], "the run verifies")
        return run
    }

    private func archived(_ run: MigrationTestSupport.PipelineRun) -> Set<String> {
        Set(run.built.archive.map { "\($0.entity.rawValue)#\($0.pk) \($0.reason.rawValue)" })
    }

    private func staged(_ run: MigrationTestSupport.PipelineRun, _ entity: BackupEntity, _ columns: String, order: String = "pk")
        throws -> [[SQLValue]] {
        let db = try SQLiteConnection(path: run.stagingURL.path(percentEncoded: false), readOnly: true, mustExist: true)
        defer { try? db.close() }
        return try db.query("SELECT \(columns) FROM \"\(entity.stagingTable)\" ORDER BY \(order)")
    }

    @Test("a manifest without duplicates stages every row and archives nothing")
    func plainManifest() async throws {
        let run = try await run(R.basic())
        #expect(run.built.archive.isEmpty && run.outcome.archived.isEmpty)
        #expect(run.report.archivedByReason.isEmpty)
        for (entity, rows) in R.basic() {
            #expect(run.report.stagedCounts[entity.rawValue] == rows.count, "\(entity)")
        }
    }

    @Test("stage 1: one row per id in every entity, by its rule")
    func oneRowPerID() async throws {
        var rows = R.basic()
        let trip = (pk: Int64(1), id: R.id(1))
        rows[.stay]!.append(R.stay(4, R.id(11), trip: trip, from: 0.1, locality: "Elsewhere", order: 0))
        rows[.tripTitleVariant]!.append(R.variant(2, R.id(21), trip: trip, language: "fr", title: "Journées au port", updated: 6))
        rows[.home]!.append(R.home(2, R.id(31), label: "Flat copy"))
        rows[.temporaryHome]!.append(R.temporaryHome(2, R.id(41), label: "Seaside base (moved)", modified: -1,
                                                     kept: " \(R.id(2).uuidString),not-an-id,\(R.id(1).uuidString)"))
        rows[.routinePlace]!.append(R.routinePlace(2, R.id(51), label: "Pool copy"))
        rows[.homeAreaOverride]!.append(R.homeAreaOverride(2, R.id(61), created: -1, trip: "Newer"))
        rows[.homeAreaOverride]!.append(R.homeAreaOverride(3, R.id(61), created: -9, trip: "Older"))
        rows[.visit]!.append(R.visit(2, R.id(71), arrival: 0.4))
        rows[.hiddenPhoto]!.append(R.hiddenPhoto(2, R.id(81), asset: "MADEUP-ASSET-9/L0/001", trip: R.id(1)))
        rows[.pinnedPhoto]!.append(R.pinnedPhoto(2, R.id(91), asset: "MADEUP-ASSET-8/L0/001", trip: R.id(1)))
        rows[.plannedTrip]!.insert(R.plannedTrip(2, R.id(101), title: "Ridge walk (newer)", created: 12), at: 0)
        rows[.photoImportState]!.append(R.photoImportState(2, R.id(111), device: "MADEUP-DEVICE-2"))
        rows[.locationPing]!.append(R.ping(3, R.id(141), at: 9_000))
        let run = try await run(rows)

        #expect(archived(run) == [
            "Stay#4 duplicateUUID", "TripTitleVariant#1 duplicateUUID", "Home#2 duplicateUUID",
            "TemporaryHome#1 duplicateUUID", "RoutinePlace#2 duplicateUUID", "HomeAreaOverride#1 duplicateUUID",
            "HomeAreaOverride#3 duplicateUUID", "Visit#2 duplicateUUID", "HiddenPhoto#2 duplicateUUID",
            "PinnedPhoto#2 duplicateUUID", "PlannedTrip#1 duplicateUUID", "PhotoImportState#2 duplicateUUID",
            "LocationPing#3 duplicateUUID",
        ])
        #expect(run.outcome.archived.isEmpty)
        #expect(try staged(run, .home, "label") == [[.text("Flat")]])
        #expect(try staged(run, .routinePlace, "label") == [[.text("Pool")]])
        #expect(try staged(run, .homeAreaOverride, "source_trip_name") == [[.text("Newer")]])
        #expect(try staged(run, .plannedTrip, "title") == [[.text("Ridge walk (newer)")]])
        #expect(try staged(run, .tripTitleVariant, "title, trip_id") == [[.text("Journées au port"), R.id(1).sqlValue]])
        #expect(try staged(run, .photoImportState, "origin_device_id") == [[.text("MADEUP-DEVICE-1")]])
        #expect(try staged(run, .visit, "COUNT(*)") == [[.integer(1)]])
        // TemporaryHome: the newer edit wins; kept trips are the canonical union.
        let kept = [R.id(1).uuidString, R.id(2).uuidString].sorted().joined(separator: ",")
        #expect(try staged(run, .temporaryHome, "label, kept_trip_ids") == [[.text("Seaside base (moved)"), .text(kept)]])
        #expect(try staged(run, .stay, "id", order: "start_time").map { $0[0] } == [R.id(13), R.id(11), R.id(12)].map(\.sqlValue))
        #expect(try staged(run, .stay, "locality", order: "start_time").map { $0[0] } == [.text("Valdoro"), .text("Mirto"), .text("Porto Lume")])
        #expect(try staged(run, .locationPing, "COUNT(*)") == [[.integer(2)]])
    }

    @Test("stage 1: a removed TemporaryHome row outranks a newer live one")
    func removalWins() async throws {
        var rows = R.basic()
        rows[.temporaryHome] = [
            R.temporaryHome(1, R.id(41), label: "Live", modified: -1),
            R.temporaryHome(2, R.id(41), label: "Removed", modified: -3, removed: -3),
        ]
        let run = try await run(rows)
        #expect(archived(run) == ["TemporaryHome#1 duplicateUUID"])
        #expect(try staged(run, .temporaryHome, "label") == [[.text("Removed")]])
    }

    // MARK: Title variants sharing a UUID

    @Test("title variants with one UUID in two languages of one trip: the newer survives")
    func titleTwinsAcrossLanguages() async throws {
        var rows = R.basic()
        let trip = (pk: Int64(1), id: R.id(1))
        rows[.tripTitleVariant] = [
            R.variant(1, R.id(21), trip: trip, language: "fr", title: "Jours au port", updated: 4),
            R.variant(2, R.id(21), trip: trip, language: "de", title: "Hafentage", updated: 5),
        ]
        let run = try await run(rows)
        #expect(archived(run) == ["TripTitleVariant#1 duplicateUUID"])
        #expect(try staged(run, .tripTitleVariant, "id, language_tag, title, trip_id")
                == [[R.id(21).sqlValue, .text("de"), .text("Hafentage"), R.id(1).sqlValue]])
    }

    @Test("title variants with one UUID in two trips: the newer survives on its own trip")
    func titleTwinsAcrossTrips() async throws {
        var rows = R.basic()
        let first = (pk: Int64(1), id: R.id(1))
        let second = (pk: Int64(2), id: R.id(2))
        rows[.trip]!.append(R.trip(2, second.id, from: 10, to: 12))
        rows[.stay]!.append(R.stay(4, R.id(14), trip: second, from: 10, at: R.ridge, locality: "Crestal", order: 0))
        rows[.tripTitleVariant] = [
            R.variant(1, R.id(21), trip: first, language: "fr", title: "Jours au port", updated: 4),
            R.variant(2, R.id(21), trip: second, language: "fr", title: "Jours sur la crête", updated: 6),
        ]
        let run = try await run(rows)
        #expect(archived(run) == ["TripTitleVariant#1 duplicateUUID"])
        #expect(try staged(run, .tripTitleVariant, "title, trip_id") == [[.text("Jours sur la crête"), second.id.sqlValue]])
        #expect(try staged(run, .trip, "COUNT(*)") == [[.integer(2)]])
    }

    @Test("identical title variants with one UUID: the lowest row survives, the rest are archived")
    func identicalTitleTwins() async throws {
        var rows = R.basic()
        let trip = (pk: Int64(1), id: R.id(1))
        rows[.tripTitleVariant] = (1...3).map {
            R.variant(Int64($0), R.id(21), trip: trip, language: "fr", title: "Jours au port", updated: 4)
        }
        let run = try await run(rows)
        #expect(archived(run) == ["TripTitleVariant#2 duplicateUUID", "TripTitleVariant#3 duplicateUUID"])
        #expect(try staged(run, .tripTitleVariant, "title, trip_id") == [[.text("Jours au port"), trip.id.sqlValue]])
    }

    // MARK: Trip twins

    @Test("trip twins with a whole twin: it keeps its stays and prose; the other's titles move to it")
    func wholeTripTwin() async throws {
        var rows = R.basic()
        let twin = (pk: Int64(2), id: R.id(1))
        rows[.trip]!.append(R.trip(2, R.id(1), from: 0, to: 3, name: "Named twin", userEdited: true))
        rows[.stay]!.append(R.stay(4, R.id(11), trip: twin, from: 0, order: 0))
        rows[.tripTitleVariant] = [R.variant(1, R.id(21), trip: twin, language: "fr", title: "Jours au port", updated: 4)]
        let run = try await run(rows)
        #expect(archived(run) == ["Trip#2 duplicateUUID", "Stay#4 duplicateUUID"])
        #expect(try staged(run, .trip, "custom_name, user_edited, kept_by_temporary_home, ai_generated_title")
                == [[.text("Named twin"), .integer(1), .integer(0), .text("Harbour Days")]])
        #expect(try staged(run, .tripTitleVariant, "trip_id") == [[R.id(1).sqlValue]])
        #expect(try staged(run, .stay, "trip_id, order_in_trip", order: "start_time")
                == [[.null, .null], [R.id(1).sqlValue, .integer(0)], [R.id(1).sqlValue, .integer(1)]])
    }

    @Test("trip twins without a whole twin merge their stays; titles and prose are dropped")
    func mergedTripTwins() async throws {
        var rows = R.basic()
        let first = (pk: Int64(1), id: R.id(1))
        let second = (pk: Int64(2), id: R.id(1))
        rows[.trip] = [R.trip(1, R.id(1), from: 0, to: 1), R.trip(2, R.id(1), from: 5, to: 7)]
        rows[.stay] = [
            R.stay(1, R.id(11), trip: first, from: 0, order: 0),
            R.stay(2, R.id(12), trip: second, from: 5, at: R.village, locality: "Porto Lume", order: 0),
        ]
        rows[.tripTitleVariant] = [R.variant(1, R.id(21), trip: first, language: "fr", title: "Jours au port", updated: 4)]
        let run = try await run(rows)
        // Equal stay counts: export order (the newer start) ranks first.
        #expect(archived(run) == ["Trip#1 duplicateUUID", "TripTitleVariant#1 unselectedTitleVariant"])
        let trip = try staged(run, .trip, "start_date, end_date, ai_generated_title, ai_generated_summary, destination_summary")
        #expect(trip.count == 1)
        #expect(trip.first?[0] == .real(R.origin))
        #expect(trip.first?[1] == .real(R.origin + 7 * R.day))
        #expect(trip.first?[2] == .null && trip.first?[3] == .null)
        #expect(trip.first?[4] != .text("Mirto"), "the summary is derived from the merged stays")
        #expect(try staged(run, .stay, "trip_id, order_in_trip", order: "start_time")
                == [[R.id(1).sqlValue, .integer(0)], [R.id(1).sqlValue, .integer(1)]])
        #expect(try staged(run, .tripTitleVariant, "COUNT(*)") == [[.integer(0)]])
    }

    // MARK: Stage 2

    @Test("stage 2: one HexVisit per cell and one YearWrapped per year, under natural-key ids")
    func naturalKeys() async throws {
        var rows = R.basic()
        rows[.hexVisit] = [
            R.hexVisit(1, R.id(121), at: R.harbour, first: 0, last: 1, count: 2, locality: nil),
            R.hexVisit(2, R.id(122), at: R.harbour, first: -3, last: 0.5, count: 5),
            R.hexVisit(3, R.id(122), at: R.village, first: 1.5, last: 2, count: 1),
        ]
        rows[.yearWrapped] = [
            R.yearWrapped(1, R.id(131), year: 2024, generated: -30, viewed: nil, narrative: "A made-up year."),
            R.yearWrapped(2, R.id(132), year: 2024, generated: -10, viewed: -20),
            R.yearWrapped(3, R.id(133), year: 2023, generated: -300, viewed: -290),
        ]
        let run = try await run(rows)
        #expect(archived(run) == [
            "HexVisit#1 naturalKeyMerge", "HexVisit#2 naturalKeyMerge",
            "YearWrapped#1 naturalKeyMerge", "YearWrapped#2 naturalKeyMerge",
        ])
        let harbour = R.cell(R.harbour)
        let hex = try staged(run, .hexVisit, "h3_index, id, first_visited, last_visited, visit_count, locality", order: "h3_index")
        let merged = try #require(hex.first { $0[0] == .text(harbour) })
        #expect(merged[1] == BackupNaturalKey.id(entity: .hexVisit, key: harbour).sqlValue)
        #expect(merged[2] == .real(R.origin - 3 * R.day) && merged[3] == .real(R.origin + R.day))
        #expect(merged[4] == .integer(5) && merged[5] == .text("Mirto"))
        #expect(hex.count == 2)
        let years = try staged(run, .yearWrapped, "year, id, generated_at, viewed_at", order: "year")
        #expect(years.map { $0[1] } == [2023, 2024].map { BackupNaturalKey.id(entity: .yearWrapped, key: String($0)).sqlValue })
        #expect(years.last?[2] == .real(R.origin - 10 * R.day) && years.last?[3] == .real(R.origin - 20 * R.day))
    }

    // MARK: Quarantine

    @Test("a NaN the store cannot hold archives the row; a trip's stays and titles go with it")
    func unstorableValues() async throws {
        var rows = R.basic()
        rows[.trip]![0]["summaryGeneratedAt"] = .date(Double.nan.bitPattern)
        rows[.home]![0]["latitude"] = .double(Double.nan.bitPattern)
        let run = try await run(rows)
        let lines = Set(run.outcome.archived.map { "\($0.entity.rawValue) \($0.reason.rawValue)" })
        #expect(lines == ["Trip unstorableValue", "Stay parentUnstorable", "TripTitleVariant parentUnstorable", "Home unstorableValue"])
        #expect(run.report.archivedByReason["parentUnstorable"] == 3)
        #expect(try staged(run, .trip, "COUNT(*)") == [[.integer(0)]])
        #expect(try staged(run, .stay, "COUNT(*)") == [[.integer(1)]])
    }
}
