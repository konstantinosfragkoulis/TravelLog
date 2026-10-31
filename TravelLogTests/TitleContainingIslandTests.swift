import Testing
import Foundation
import SwiftData
@testable import TravelLog

@MainActor
struct TitleContainingIslandTests {
    private struct StaySpec {
        var locality: String
        var island: String?
        var metro: String?
        var hours: Double = 2
    }

    private func makeTrip(_ specs: [StaySpec]) throws -> (TripClassifier, Trip) {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let classifier = TripClassifier(modelContainer: container)
        var cursor = Date(timeIntervalSinceReferenceDate: 820_563_200)
        let trip = Trip(startDate: cursor)
        context.insert(trip)
        for (index, spec) in specs.enumerated() {
            let end = cursor.addingTimeInterval(spec.hours * 3600)
            let stay = Stay(startTime: cursor, endTime: end,
                            centroidLatitude: 44.3, centroidLongitude: 12.9,
                            h3IndexRes6: "h\(index)", pingCount: 1,
                            distanceFromHomeKm: 1_400, pingIDs: [])
            stay.locality = spec.locality
            stay.islandName = spec.island
            stay.metroName = spec.metro
            stay.country = "Spain"
            stay.isoCountryCode = "ES"
            stay.category = .destination
            stay.orderInTrip = index
            stay.trip = trip
            context.insert(stay)
            cursor = end.addingTimeInterval(3600)
        }
        try context.save()
        return (classifier, trip)
    }

    @Test("a metro that lies on an island a title also names joins the island")
    func metroOnNamedIslandJoinsIt() throws {
        let (classifier, trip) = try makeTrip([
            StaySpec(locality: "Port Velora", island: "Velora", metro: "Port Velora", hours: 40),
            StaySpec(locality: "Sorrin", island: "Velora", metro: "Port Velora"),
            StaySpec(locality: "Cala Brin", island: "Velora", metro: nil, hours: 3),
            StaySpec(locality: "Port Velora", island: "Velora", metro: "Port Velora", hours: 45),
        ])
        #expect(classifier.defaultTitle(for: trip, homePlaceNames: ["amsterdam"]) == "Velora")
        #expect(classifier.titleAlternatives(for: trip, homePlaceNames: ["amsterdam"]) == ["Velora"])
    }

    @Test("a place on the island joins it while a place elsewhere keeps its name")
    func otherPlacesKeepTheirNames() throws {
        let (classifier, trip) = try makeTrip([
            StaySpec(locality: "Port Velora", island: "Velora", metro: "Port Velora", hours: 30),
            StaySpec(locality: "Cala Brin", island: "Velora", metro: nil, hours: 3),
            StaySpec(locality: "Castel Duro", island: nil, metro: "Castel Duro", hours: 20),
        ])
        #expect(classifier.defaultTitle(for: trip, homePlaceNames: ["amsterdam"]) == "Velora & Castel Duro")
    }

    @Test("a metro that also reaches off the island, or a different island, keeps its name")
    func partialAndOtherIslandsUnchanged() throws {
        let (classifier, trip) = try makeTrip([
            StaySpec(locality: "Nordvik", island: nil, metro: "Nordvik", hours: 30),
            StaySpec(locality: "Strandby", island: "Osterholm", metro: "Nordvik", hours: 3),
            StaySpec(locality: "Lonvik", island: "Osterholm", metro: nil, hours: 5),
        ])
        #expect(classifier.defaultTitle(for: trip, homePlaceNames: ["amsterdam"]) == "Nordvik & Osterholm")
        let (islandsClassifier, islandsTrip) = try makeTrip([
            StaySpec(locality: "Marelo", island: nil, metro: "Marelo", hours: 30),
            StaySpec(locality: "Isola Fen", island: "Isola Fen", metro: nil, hours: 20),
        ])
        #expect(islandsClassifier.defaultTitle(for: islandsTrip, homePlaceNames: ["amsterdam"]) == "Marelo & Isola Fen")
    }
}
