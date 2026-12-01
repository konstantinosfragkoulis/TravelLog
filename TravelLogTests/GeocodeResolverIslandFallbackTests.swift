//
//  GeocodeResolverIslandFallbackTests.swift
//  TravelLogTests
//
//  `GeocodeResolver.resolve` names an island by the centroid's own polygon,
//  else the nearest GeoNames town's, else an outline just off the centroid
//  with other land clearly farther (`offshoreIslandReachKm`). A harbour
//  centroid can drift seaward of every island polygon, and the stay would then
//  read as a second destination beside its own island. Real coordinates
//  against the shipped bundle; mainland ports beside islands are the controls.
//

import Testing
import Foundation
@testable import TravelLog

struct GeocodeResolverIslandFallbackTests {

    @Test("a centroid offshore of Patitírion is still an Alonissos stay")
    func offshoreHarbourAdoptsTheTownsIsland() async throws {
        // An offshore centroid misses the island polygon directly.
        // The nearest GeoNames town supplies its island.
        let result = try #require(await GeocodeResolver.shared.resolve(
            latitude: 39.1426, longitude: 23.8271))
        #expect(result.islandName == "Alonissos")
        #expect(result.localityName == "Patitirion")
        #expect(result.metroName == nil)
    }

    @Test("Mykonos old port resolves to Mykonos")
    func mykonosPortIsMykonos() async throws {
        let result = try #require(await GeocodeResolver.shared.resolve(
            latitude: 37.4443, longitude: 25.3151))
        #expect(result.islandName == "Mykonos")
    }

    @Test("mainland ports beside islands stay mainland")
    func mainlandPortsDoNotAdoptNeighbouringIslands() async throws {
        // Perama: Salamina is 2 km across the strait. Galatas: Poros lies
        // across the water. Agia Kyriakií Spáton: a coastal point in east
        // Attica, inside the Athens metro.
        let perama = try #require(await GeocodeResolver.shared.resolve(
            latitude: 37.9640, longitude: 23.5720))
        #expect(perama.islandName == nil)
        let galatas = try #require(await GeocodeResolver.shared.resolve(
            latitude: 37.4902, longitude: 23.4528))
        #expect(galatas.islandName == nil)
        let agiaKyriaki = try #require(await GeocodeResolver.shared.resolve(
            latitude: 37.9982, longitude: 23.9810))
        #expect(agiaKyriaki.islandName == nil)
        #expect(agiaKyriaki.metroName == "Athens")
    }

    @Test("an island town across the water from the mainland keeps its island")
    func islandTownAcrossFromMainlandKeepsIsland() async throws {
        let poros = try #require(await GeocodeResolver.shared.resolve(
            latitude: 37.4990, longitude: 23.4560))
        #expect(poros.islandName == "Poros")
    }

    @Test("a harbour town whose point lies just off its island's outline is on the island")
    func harbourJustOffTheOutlineIsOnTheIsland() async throws {
        // GeoNames puts Argostoli and Ketchikan 80 and 190 m seaward
        // of the outlines of their islands. Each town is its own nearest
        // town, so the town step finds no island for them.
        let harbours: [(lat: Double, lon: Double, island: String)] = [
            (38.1811, 20.4890, "Cephalonia"),
            (55.3418, -131.6476, "Revillagigedo Island"),
        ]
        for harbour in harbours {
            #expect(await GeocodeResolver.shared.islandHits(latitude: harbour.lat, longitude: harbour.lon).isEmpty,
                    "the point must lie off every outline for this test to mean anything")
            let result = try #require(await GeocodeResolver.shared.resolve(
                latitude: harbour.lat, longitude: harbour.lon))
            #expect(result.islandName == harbour.island)
            #expect(result.demotedIslandName == nil)
        }
    }

    @Test("water nearer other land than an islet, and a city beside a river island, stay off the island")
    func otherLandKeepsNearbyPointsOffTheIsland() async throws {
        // In Queen Charlotte Sound, 130 m from Blumine Island and not three
        // times as far from other land. No town is near.
        let channel = try #require(await GeocodeResolver.shared.resolve(latitude: -41.1913, longitude: 174.2200))
        #expect(channel.islandName == nil)
        #expect(channel.isoCountryCode == "NZ")
        // Metz's centre, about 240 m from the Île du Saulcy in the Moselle.
        let metz = try #require(await GeocodeResolver.shared.resolve(latitude: 49.1191, longitude: 6.1727))
        #expect(metz.islandName == nil)
        #expect(metz.localityName == "Metz")
    }
}
