//
//  CrossBorderMetroNamingTests.swift
//  TravelLogTests
//
//  GHS-FUA names each country's part of a cross-border urban area after the
//  area's main core, so the US part of the Ciudad Juarez area was "Ciudad
//  Juarez" and the Uruguayan part of Concordia's "Concordia". The bundled database renames
//  those parts at build time (scripts/fua-name-corrections.json) and lists the
//  names it replaced; stays that still carry one are re-resolved, and only
//  they, with their trips' generated titles and never a custom name.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Cross-border metro naming", .serialized, IsolatedTitleDefaults())
struct CrossBorderMetroNamingTests {

    private static let start = Date(timeIntervalSinceReferenceDate: 722 * 86_400)

    // Public city centres on either side of two borders, rounded.
    private static let elPaso = (lat: 31.76, lon: -106.49)
    private static let ciudadJuarez = (lat: 31.69, lon: -106.42)
    private static let salto = (lat: -31.39, lon: -57.96)
    private static let concordia = (lat: -31.39, lon: -58.02)

    @Test("each side of a border is named after its own city")
    func eachSideNamesItsOwnCity() async throws {
        let resolver = GeocodeResolver.shared
        let us = try #require(await resolver.resolve(latitude: Self.elPaso.lat, longitude: Self.elPaso.lon),
                              "bundled geocoder unavailable in this run")
        #expect(us.isoCountryCode == "US")
        #expect(us.metroName == "El Paso")
        let mx = try #require(await resolver.resolve(latitude: Self.ciudadJuarez.lat, longitude: Self.ciudadJuarez.lon))
        #expect(mx.isoCountryCode == "MX")
        #expect(mx.metroName == "Ciudad Juarez")
        let uy = try #require(await resolver.resolve(latitude: Self.salto.lat, longitude: Self.salto.lon))
        #expect(uy.isoCountryCode == "UY")
        #expect(uy.metroName == "Salto")
        let ar = try #require(await resolver.resolve(latitude: Self.concordia.lat, longitude: Self.concordia.lon))
        #expect(ar.isoCountryCode == "AR")
        #expect(ar.metroName == "Concordia")
    }

    @Test("the bundled database lists the names it replaced, by country, as stays store them")
    func supersededNamesAreListedByCountry() async throws {
        let naming = try #require(await GeocodeResolver.shared.metroNaming())
        #expect(naming.policyVersion >= GeocodeResolver.expectedMetroNamingPolicy)
        #expect(naming.supersedes(metroName: "Concordia", isoCountryCode: "UY"))
        // Stored names are Latin ASCII ("Ciudad Juárez" is stored without its accent).
        #expect(naming.supersedes(metroName: "Ciudad Juarez", isoCountryCode: "US"))
        #expect(!naming.supersedes(metroName: "Ciudad Juarez", isoCountryCode: "MX"))
        #expect(!naming.supersedes(metroName: "Concordia", isoCountryCode: "AR"))
        #expect(!naming.supersedes(metroName: "El Paso", isoCountryCode: "US"))
        #expect(!naming.supersedes(metroName: "Ciudad Juarez", isoCountryCode: nil))
    }

    @Test("a backfill whose bundle predates the naming stays owed")
    func backfillWaitsForTheNamingPolicy() async throws {
        let suite = "cross-border-naming-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let old = GeocodeResolver.MetroNaming(policyVersion: 0, superseded: [])
        await GeocodeResolver.TestHook.$metroNaming.withValue(old) {
            await AppDelegate.runOfflineGeocoderBackfillIfNeeded(modelContainer: container, defaults: defaults)
        }
        #expect(!defaults.bool(forKey: AppDelegate.offlineGeocoderBackfillCompletedKey))
        await AppDelegate.runOfflineGeocoderBackfillIfNeeded(modelContainer: container, defaults: defaults)
        #expect(defaults.bool(forKey: AppDelegate.offlineGeocoderBackfillCompletedKey))
    }

    /// One trip with one destination stay at `point` carrying `metro`.
    private func makeTrip(
        at point: (lat: Double, lon: Double), metro: String, iso: String,
        dayOffset: Double, in context: ModelContext
    ) throws -> (Trip, Stay) {
        let begin = Self.start.addingTimeInterval(dayOffset * 86_400)
        let trip = Trip(startDate: begin)
        context.insert(trip)
        let stay = Stay(
            startTime: begin, endTime: begin.addingTimeInterval(20 * 3_600),
            centroidLatitude: point.lat, centroidLongitude: point.lon,
            h3IndexRes6: "cross-border-cell", pingCount: 3,
            distanceFromHomeKm: 900, pingIDs: [])
        stay.durationMinutes = 20 * 60
        stay.category = .destination
        stay.metroName = metro
        stay.isoCountryCode = iso
        context.insert(stay)
        stay.trip = trip
        stay.orderInTrip = 0
        trip.isComplete = true
        trip.endDate = stay.endTime
        try context.save()
        _ = trip.recomputeSummary()
        _ = TripTitleStore.invalidateGeneratedTitles(for: trip, in: context)
        try context.save()
        return (trip, stay)
    }

    @Test("an imported stay with a replaced name is re-resolved; others and custom names stay as they are",
          .timeLimit(.minutes(1)))
    func importedReplacedNamesAreRepaired() async throws {
        _ = try #require(await GeocodeResolver.shared.metroNaming(), "bundled geocoder unavailable in this run")
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        // As an older build stored them.
        let (stale, staleStay) = try makeTrip(at: Self.elPaso, metro: "Ciudad Juarez", iso: "US", dayOffset: 0, in: context)
        let (named, namedStay) = try makeTrip(at: Self.salto, metro: "Concordia", iso: "UY", dayOffset: 10, in: context)
        named.customName = "Long Weekend"
        // Right as stored: the Mexican side is Ciudad Juarez.
        let (right, _) = try makeTrip(at: Self.ciudadJuarez, metro: "Ciudad Juarez", iso: "MX", dayOffset: 20, in: context)
        try context.save()
        #expect(stale.aiGeneratedTitle == "Ciudad Juarez")
        let rightTitle = right.aiGeneratedTitle
        let ids = (stale: stale.id, named: named.id, right: right.id)
        let staleRow = staleStay.persistentModelID
        let namedRow = namedStay.persistentModelID

        let repaired = await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
            await AppDelegate.repairStaleStayGeocodes(
                modelContainer: container, gate: PipelineGate(forTesting: ()))
        }
        #expect(repaired)

        let fresh = ModelContext(container)
        func trip(_ id: UUID) throws -> Trip {
            try #require(try fresh.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first)
        }
        let repairedTrip = try trip(ids.stale)
        #expect(repairedTrip.orderedStays.first?.metroName == "El Paso")
        #expect(repairedTrip.aiGeneratedTitle == "El Paso", "the generated title follows the stay")
        let namedTrip = try trip(ids.named)
        #expect(namedTrip.orderedStays.first?.metroName == "Salto")
        #expect(namedTrip.customName == "Long Weekend", "a custom name is never replaced")
        let rightTrip = try trip(ids.right)
        #expect(rightTrip.orderedStays.first?.metroName == "Ciudad Juarez")
        #expect(rightTrip.aiGeneratedTitle == rightTitle)

        // A second pass finds nothing to change and saves nothing.
        let before = try #require(AppDelegate.newestHistoryToken(in: ModelContext(container)))
        let again = await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
            await AppDelegate.repairStaleStayGeocodes(
                modelContainer: container, gate: PipelineGate(forTesting: ()))
        }
        #expect(again)
        #expect(AppDelegate.newestHistoryToken(in: ModelContext(container)) == before)

        // A pass scoped to the rows an import changed repairs only those rows.
        let imported = ModelContext(container)
        for (row, metro) in [(staleRow, "Ciudad Juarez"), (namedRow, "Concordia")] {
            let stay = try #require(try imported.fetch(FetchDescriptor<Stay>(
                predicate: #Predicate { $0.persistentModelID == row })).first)
            stay.metroName = metro
        }
        try imported.save()
        let scoped = await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
            await AppDelegate.repairStaleStayGeocodes(
                modelContainer: container, scope: .changed(trips: [], stays: [staleRow]),
                gate: PipelineGate(forTesting: ()))
        }
        #expect(scoped)
        let after = ModelContext(container)
        #expect(try after.fetch(FetchDescriptor<Stay>(
            predicate: #Predicate { $0.persistentModelID == staleRow })).first?.metroName == "El Paso")
        #expect(try after.fetch(FetchDescriptor<Stay>(
            predicate: #Predicate { $0.persistentModelID == namedRow })).first?.metroName == "Concordia",
                "a row outside the scope is left for its own pass")
    }
}
