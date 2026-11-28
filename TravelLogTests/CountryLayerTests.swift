//
//  CountryLayerTests.swift
//  TravelLogTests
//
//  A stay's country comes from the bundled country layer (OpenStreetMap
//  boundaries, simplified with shared borders kept exact), before the coarse
//  admin-1 polygons and the nearest city. Rows an older build filed across a
//  border are re-resolved: by the geocoder backfill, by the completed-import
//  repair and, for homes, by their own pass. A row that changes country drops
//  the old country's province, metro, locality and neighbourhood.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Country layer", .serialized, IsolatedTitleDefaults())
struct CountryLayerTests {

    private static let start = Date(timeIntervalSinceReferenceDate: 731 * 86_400)

    // Public city centres on either side of borders, rounded. The admin-1
    // layer alone put El Paso's and Brownsville's centres in Mexico.
    private static let elPaso = (lat: 31.76, lon: -106.49)
    private static let ciudadJuarez = (lat: 31.69, lon: -106.42)
    private static let saultSteMarie = (lat: 46.52, lon: -84.33)
    private static let laredo = (lat: 27.51, lon: -99.51)
    private static let brownsville = (lat: 25.90, lon: -97.50)

    @Test("each border city is filed in its own country, with its own metro")
    func borderCitiesTakeTheirOwnCountry() async throws {
        let resolver = GeocodeResolver.shared
        let cases: [((lat: Double, lon: Double), String, String)] = [
            (Self.elPaso, "US", "El Paso"),
            (Self.ciudadJuarez, "MX", "Ciudad Juarez"),
            (Self.saultSteMarie, "CA", "Sault Ste. Marie"),
            (Self.laredo, "US", "Laredo"),
            (Self.brownsville, "US", "Brownsville"),
        ]
        for (point, iso, metro) in cases {
            let result = try #require(await resolver.resolve(latitude: point.lat, longitude: point.lon),
                                      "bundled geocoder unavailable in this run")
            #expect(result.isoCountryCode == iso, "\(point)")
            #expect(result.metroName == metro, "\(point)")
            #expect(await resolver.countryCode(latitude: point.lat, longitude: point.lon) == iso)
        }
    }

    @Test("the bundled database carries the country layer the app expects")
    func bundleCarriesTheCountryLayer() async throws {
        let naming = try #require(await GeocodeResolver.shared.metroNaming(),
                                  "bundled geocoder unavailable in this run")
        #expect(naming.countryLayerPolicyVersion >= GeocodeResolver.expectedCountryLayerPolicy)
        #expect(naming.meetsExpectedPolicies)
    }

    @Test("a backfill whose bundle predates the country layer stays owed")
    func backfillWaitsForTheCountryLayer() async throws {
        let suite = "country-layer-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let old = GeocodeResolver.MetroNaming(
            policyVersion: GeocodeResolver.expectedMetroNamingPolicy, superseded: [],
            countryLayerPolicyVersion: 0)
        #expect(!old.meetsExpectedPolicies)
        await GeocodeResolver.TestHook.$metroNaming.withValue(old) {
            await AppDelegate.runOfflineGeocoderBackfillIfNeeded(modelContainer: container, defaults: defaults)
        }
        #expect(!defaults.bool(forKey: AppDelegate.offlineGeocoderBackfillCompletedKey))
    }

    // MARK: - Stored fields

    private static func result(
        iso: String?, country: String? = nil, admin: String? = nil, metro: String? = nil,
        locality: String? = nil, subLocality: String? = nil, metroConfirmedAbsent: Bool = false
    ) -> GeocodeResolver.Result {
        GeocodeResolver.Result(
            country: country, isoCountryCode: iso, administrativeArea: admin, metroName: metro,
            localityName: locality, subLocalityName: subLocality, islandName: nil,
            metroConfirmedAbsent: metroConfirmedAbsent)
    }

    /// A stay in invented country AA with every place field set.
    private static func storedStay() -> Stay {
        let stay = Stay(
            startTime: start, endTime: start.addingTimeInterval(8 * 3_600),
            centroidLatitude: 44.3, centroidLongitude: 12.9,
            h3IndexRes6: "country-layer-cell", pingCount: 2,
            distanceFromHomeKm: 300, pingIDs: [])
        stay.locality = "Oldtown"
        stay.administrativeArea = "North Province"
        stay.country = "Aaland"
        stay.isoCountryCode = "AA"
        stay.subLocality = "Harbour"
        stay.metroName = "Oldtown"
        return stay
    }

    @Test("a missed lookup keeps a stored value; a confirmed absence or another country clears it")
    func metroForStorageTellsAbsenceFromNoAnswer() {
        let none = Self.result(iso: "AA")
        #expect(none.metroForStorage(replacing: "Oldtown", storedIsoCountryCode: "AA") == "Oldtown")
        #expect(!none.movesCountry(from: "AA"))
        #expect(!none.movesCountry(from: nil), "an unknown stored country is not a move")
        #expect(!Self.result(iso: nil).movesCountry(from: "AA"), "no answer is not a move")
        let absent = Self.result(iso: "AA", metroConfirmedAbsent: true)
        #expect(absent.metroForStorage(replacing: "Oldtown", storedIsoCountryCode: "AA") == nil)
        let moved = Self.result(iso: "BB")
        #expect(moved.movesCountry(from: "AA"))
        #expect(moved.metroForStorage(replacing: "Oldtown", storedIsoCountryCode: "AA") == nil)
        let named = Self.result(iso: "BB", metro: "Newtown")
        #expect(named.metroForStorage(replacing: "Oldtown", storedIsoCountryCode: "AA") == "Newtown")
    }

    @Test("a stay that changes country drops the old country's province, metro, locality and neighbourhood")
    func movingCountryReplacesThePlaceFields() {
        let stored = StayPlaceFields(Self.storedStay())

        let moved = stored.resolved(by: Self.result(iso: "BB", country: "Beeland"))
        #expect(moved.isoCountryCode == "BB")
        #expect(moved.country == "Beeland")
        #expect(moved.administrativeArea == nil)
        #expect(moved.metroName == nil)
        #expect(moved.locality == nil)
        #expect(moved.subLocality == nil)

        let renamed = stored.resolved(by: Self.result(
            iso: "BB", country: "Beeland", admin: "East Province", metro: "Newtown", locality: "Newtown"))
        #expect(renamed.administrativeArea == "East Province")
        #expect(renamed.metroName == "Newtown")
        #expect(renamed.locality == "Newtown")

        // The same country with nothing new keeps everything; a confirmed absent metro clears only it.
        #expect(stored.resolved(by: Self.result(iso: "AA")) == stored)
        let absent = stored.resolved(by: Self.result(iso: "AA", metroConfirmedAbsent: true))
        #expect(absent.metroName == nil)
        #expect(absent.administrativeArea == "North Province")
        #expect(absent.locality == "Oldtown")
    }

    // MARK: - Repairs of rows an older build filed

    /// One trip with one destination stay at `point`, stored as an older build filed it.
    private func makeTrip(
        at point: (lat: Double, lon: Double), iso: String, country: String, admin: String?,
        metro: String?, locality: String?, dayOffset: Double, in context: ModelContext
    ) throws -> (Trip, Stay) {
        let begin = Self.start.addingTimeInterval(dayOffset * 86_400)
        let trip = Trip(startDate: begin)
        context.insert(trip)
        let stay = Stay(
            startTime: begin, endTime: begin.addingTimeInterval(20 * 3_600),
            centroidLatitude: point.lat, centroidLongitude: point.lon,
            h3IndexRes6: "country-layer-cell", pingCount: 3,
            distanceFromHomeKm: 900, pingIDs: [])
        stay.durationMinutes = 20 * 60
        stay.category = .destination
        stay.isoCountryCode = iso
        stay.country = country
        stay.administrativeArea = admin
        stay.metroName = metro
        stay.locality = locality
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

    @Test("an imported stay filed across a border is re-resolved with its trip's title; right rows stay as they are",
          .timeLimit(.minutes(1)))
    func importedStaysAcrossABorderAreRepaired() async throws {
        _ = try #require(await GeocodeResolver.shared.metroNaming(), "bundled geocoder unavailable in this run")
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        // As the admin-1 layer filed it: El Paso's centre in Chihuahua.
        let (stale, _) = try makeTrip(
            at: Self.elPaso, iso: "MX", country: "Mexico", admin: "Chihuahua",
            metro: "Ciudad Juarez", locality: "Ciudad Juarez", dayOffset: 0, in: context)
        let (custom, _) = try makeTrip(
            at: Self.elPaso, iso: "MX", country: "Mexico", admin: "Chihuahua",
            metro: "Ciudad Juarez", locality: "Ciudad Juarez", dayOffset: 10, in: context)
        custom.customName = "Long Weekend"
        let (right, _) = try makeTrip(
            at: Self.ciudadJuarez, iso: "MX", country: "Mexico", admin: "Chihuahua",
            metro: "Ciudad Juarez", locality: "Ciudad Juarez", dayOffset: 20, in: context)
        try context.save()
        #expect(stale.aiGeneratedTitle == "Ciudad Juarez")
        let rightTitle = right.aiGeneratedTitle
        let ids = (stale: stale.id, custom: custom.id, right: right.id)

        let repaired = await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
            await AppDelegate.repairStaleStayGeocodes(
                modelContainer: container, gate: PipelineGate(forTesting: ()))
        }
        #expect(repaired)

        let fresh = ModelContext(container)
        func trip(_ id: UUID) throws -> Trip {
            try #require(try fresh.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first)
        }
        let repairedStay = try #require(try trip(ids.stale).orderedStays.first)
        #expect(repairedStay.isoCountryCode == "US")
        #expect(repairedStay.metroName == "El Paso")
        #expect(repairedStay.administrativeArea != "Chihuahua", "the old country's province is dropped")
        #expect(try trip(ids.stale).aiGeneratedTitle == "El Paso", "the generated title follows the stay")
        let customTrip = try trip(ids.custom)
        #expect(customTrip.orderedStays.first?.isoCountryCode == "US")
        #expect(customTrip.customName == "Long Weekend", "a custom name is never replaced")
        let rightTrip = try trip(ids.right)
        #expect(rightTrip.orderedStays.first?.isoCountryCode == "MX")
        #expect(rightTrip.aiGeneratedTitle == rightTitle)

        // A second pass finds nothing to change and saves nothing.
        let before = try #require(AppDelegate.newestHistoryToken(in: ModelContext(container)))
        let again = await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
            await AppDelegate.repairStaleStayGeocodes(
                modelContainer: container, gate: PipelineGate(forTesting: ()))
        }
        #expect(again)
        #expect(AppDelegate.newestHistoryToken(in: ModelContext(container)) == before)
    }

    @Test("a home filed across a border takes its own country and keeps its locality")
    func homesAcrossABorderAreRefiled() async throws {
        _ = try #require(await GeocodeResolver.shared.metroNaming(), "bundled geocoder unavailable in this run")
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let home = Home(label: "Home", latitude: Self.elPaso.lat, longitude: Self.elPaso.lon)
        home.isoCountryCode = "MX"
        home.country = "Mexico"
        home.administrativeArea = "Chihuahua"
        home.locality = "Westside"
        context.insert(home)
        let base = TemporaryHome(
            label: "Base", latitude: Self.ciudadJuarez.lat, longitude: Self.ciudadJuarez.lon,
            startedAt: Self.start)
        base.isoCountryCode = "MX"
        base.country = "Mexico"
        base.administrativeArea = "Chihuahua"
        context.insert(base)
        try context.save()

        let outcome = await AppDelegate.backfillHomeCountries(
            modelContainer: container, gate: PipelineGate(forTesting: ()))
        #expect(outcome.ok)
        #expect(outcome.updated == 1)
        let fresh = ModelContext(container)
        let homes = try fresh.fetch(FetchDescriptor<Home>())
        #expect(homes.first?.isoCountryCode == "US")
        #expect(homes.first?.administrativeArea != "Chihuahua")
        #expect(homes.first?.locality == "Westside", "a locality the user may have typed stays")
        let bases = try fresh.fetch(FetchDescriptor<TemporaryHome>())
        #expect(bases.first?.isoCountryCode == "MX")
        #expect(bases.first?.administrativeArea == "Chihuahua")

        let again = await AppDelegate.backfillHomeCountries(
            modelContainer: container, gate: PipelineGate(forTesting: ()))
        #expect(again.ok && again.updated == 0)
    }
}
