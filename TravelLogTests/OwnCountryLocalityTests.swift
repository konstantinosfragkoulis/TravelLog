//
//  OwnCountryLocalityTests.swift
//  TravelLogTests
//
//  A stay's locality lies in the stay's own country. Near a border the only
//  town within reach can be across it: the stay then takes no locality
//  (`GeocodeResolver.Result.foreignLocalityName` names the town it passed
//  over), and a re-resolving pass clears that town's name from rows an
//  older build stored. A town GeoNames files under another code than the
//  stays around it store still names them when its own point is in their
//  country. The geocoder backfill also puts a harbour stay just off an
//  island's outline on the island, so its trip is titled by the island.
//  Public places against the shipped bundle, invented names elsewhere.
//

import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Own-country locality", .serialized, IsolatedTitleDefaults())
struct OwnCountryLocalityTests {

    private static let start = Date(timeIntervalSinceReferenceDate: 733 * 86_400)

    // Public places, rounded. On the German side of the border near Aalten,
    // the only town within 5 km is Aalten, across it in the Netherlands.
    private static let besideAalten = (lat: 51.89, lon: 6.58)
    private static let bocholt = (lat: 51.84, lon: 6.61)
    // Laayoune: GeoNames files it EH, the country layer puts it in MA.
    private static let laayoune = (lat: 27.16, lon: -13.21)
    // Argostoli's harbour, just seaward of Cephalonia's outline, and a point inland.
    private static let argostoliHarbour = (lat: 38.1811, lon: 20.4890)
    private static let inlandCephalonia = (lat: 38.20, lon: 20.55)

    // MARK: - Resolver

    @Test("a point whose only nearby town is across the border takes no locality")
    func townAcrossTheBorderIsNoLocality() async throws {
        let result = try #require(
            await GeocodeResolver.shared.resolve(latitude: Self.besideAalten.lat, longitude: Self.besideAalten.lon),
            "bundled geocoder unavailable in this run")
        #expect(result.isoCountryCode == "DE")
        #expect(result.localityName == nil)
        #expect(result.foreignLocalityName == "Aalten")
        #expect(result.localityForStorage != "Aalten")
    }

    @Test("a town filed under another code still names a point in the country its own point is in")
    func townFiledUnderAnotherCodeStillNames() async throws {
        let result = try #require(
            await GeocodeResolver.shared.resolve(latitude: Self.laayoune.lat, longitude: Self.laayoune.lon),
            "bundled geocoder unavailable in this run")
        #expect(result.isoCountryCode == "MA")
        #expect(result.localityName == "Laayoune")
        #expect(result.foreignLocalityName == nil)
    }

    // MARK: - Stored fields

    private static func result(
        iso: String = "AA", metro: String? = nil, locality: String? = nil, island: String? = nil,
        foreign: String? = nil
    ) -> GeocodeResolver.Result {
        GeocodeResolver.Result(
            country: "Aaland", isoCountryCode: iso, administrativeArea: nil, metroName: metro,
            localityName: locality, subLocalityName: nil, islandName: island,
            foreignLocalityName: foreign)
    }

    @Test("only the passed-over town's name is cleared, and only when the result names nothing")
    func staleForeignLocality() {
        let foreign = Self.result(foreign: "Rivermouth")
        #expect(foreign.isStaleLocality("Rivermouth"))
        #expect(!foreign.isStaleLocality("Hilltop"), "a name the resolver did not pass over stays")
        #expect(!foreign.isStaleLocality(nil))
        #expect(!Self.result(metro: "Bigcity", foreign: "Rivermouth").isStaleLocality("Rivermouth"),
                "a result with a name of its own replaces the locality instead")
    }

    @Test("a stay and a ping drop a locality taken from across the border and keep any other")
    func reResolvingClearsTheForeignTown() throws {
        let stay = Stay(
            startTime: Self.start, endTime: Self.start.addingTimeInterval(3_600),
            centroidLatitude: 44.3, centroidLongitude: 12.9,
            h3IndexRes6: "own-country-cell", pingCount: 2, distanceFromHomeKm: 300, pingIDs: [])
        stay.locality = "Rivermouth"
        stay.country = "Aaland"
        stay.isoCountryCode = "AA"
        let fields = StayPlaceFields(stay)
        #expect(fields.resolved(by: Self.result(foreign: "Rivermouth")).locality == nil)
        #expect(fields.resolved(by: Self.result(foreign: "Elsewhere")).locality == "Rivermouth")
        #expect(fields.resolved(by: Self.result(island: "Gull Island", foreign: "Rivermouth")).locality
                == "Gull Island")

        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let ping = LocationPing(
            timestamp: Self.start, latitude: 44.3, longitude: 12.9, horizontalAccuracy: 10,
            h3IndexRes6: "own-country-cell")
        context.insert(ping)
        ping.locality = "Rivermouth"
        ping.country = "Aaland"
        ping.isoCountryCode = "AA"
        ping.isGeocoded = true
        #expect(ping.applyResolverResult(Self.result(foreign: "Rivermouth")))
        #expect(ping.locality == nil)
        #expect(ping.country == "Aaland")
        #expect(ping.isGeocoded)
    }

    // MARK: - Backfill

    /// One destination stay of `trip` at `point`, stored as an older build filed it.
    @discardableResult
    private func addStay(
        to trip: Trip, at point: (lat: Double, lon: Double), order: Int, iso: String, country: String,
        locality: String?, island: String? = nil, in context: ModelContext
    ) -> Stay {
        let begin = Self.start.addingTimeInterval(Double(order) * 86_400)
        let stay = Stay(
            startTime: begin, endTime: begin.addingTimeInterval(20 * 3_600),
            centroidLatitude: point.lat, centroidLongitude: point.lon,
            h3IndexRes6: "own-country-cell-\(order)", pingCount: 3,
            distanceFromHomeKm: 900, pingIDs: [])
        stay.durationMinutes = 20 * 60
        stay.category = .destination
        stay.isoCountryCode = iso
        stay.country = country
        stay.locality = locality
        stay.islandName = island
        context.insert(stay)
        stay.trip = trip
        stay.orderInTrip = order
        return stay
    }

    private func makeTrip(dayOffset: Double, in context: ModelContext) -> Trip {
        let trip = Trip(startDate: Self.start.addingTimeInterval(dayOffset * 86_400))
        context.insert(trip)
        trip.isComplete = true
        return trip
    }

    private func finish(_ trip: Trip, in context: ModelContext) throws {
        trip.endDate = trip.orderedStays.last?.endTime
        try context.save()
        _ = trip.recomputeSummary()
        _ = TripTitleStore.invalidateGeneratedTitles(for: trip, in: context)
        try context.save()
    }

    @Test("the backfill retitles a trip named after a town across the border and a port beside its island",
          .timeLimit(.minutes(1)))
    func backfillRetitlesBorderAndHarbourTrips() async throws {
        _ = try #require(await GeocodeResolver.shared.metroNaming(), "bundled geocoder unavailable in this run")
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)

        // As an older build filed them: the border stay named after the Dutch town,
        // the harbour stay with its town's name and no island.
        let border = makeTrip(dayOffset: 0, in: context)
        addStay(to: border, at: Self.bocholt, order: 0, iso: "DE", country: "Germany", locality: "Bocholt",
                in: context)
        addStay(to: border, at: Self.besideAalten, order: 1, iso: "DE", country: "Germany", locality: "Aalten",
                in: context)
        try finish(border, in: context)
        let island = makeTrip(dayOffset: 10, in: context)
        addStay(to: island, at: Self.inlandCephalonia, order: 0, iso: "GR", country: "Greece",
                locality: nil, island: "Cephalonia", in: context)
        addStay(to: island, at: Self.argostoliHarbour, order: 1, iso: "GR", country: "Greece",
                locality: "Argostolion", in: context)
        try finish(island, in: context)
        #expect(border.aiGeneratedTitle?.contains("Aalten") == true)
        #expect(island.aiGeneratedTitle?.contains("Argostolion") == true)
        let ids = (border: border.id, island: island.id)

        // MapKit is never asked: a stay it could name keeps the offline answer.
        let outcome = await MapKitLocalityCache.TestHook.$enrich.withValue({ offline, _, _, _ in offline }) {
            await TripTitleStore.$storeMayBeHydratingOverride.withValue(false) {
                await AppDelegate.backfillOfflineGeocoder(
                    modelContainer: container, gate: PipelineGate(forTesting: ()))
            }
        }
        #expect(outcome.saved)

        let fresh = ModelContext(container)
        func trip(_ id: UUID) throws -> Trip {
            try #require(try fresh.fetch(FetchDescriptor<Trip>(predicate: #Predicate { $0.id == id })).first)
        }
        let borderTrip = try trip(ids.border)
        let borderStay = try #require(borderTrip.orderedStays.last)
        #expect(borderStay.isoCountryCode == "DE")
        #expect(borderStay.locality != "Aalten")
        #expect(borderTrip.aiGeneratedTitle == "Bocholt")
        let islandTrip = try trip(ids.island)
        let harbourStay = try #require(islandTrip.orderedStays.last)
        #expect(harbourStay.islandName == "Cephalonia")
        #expect(islandTrip.aiGeneratedTitle == "Cephalonia")
    }
}
