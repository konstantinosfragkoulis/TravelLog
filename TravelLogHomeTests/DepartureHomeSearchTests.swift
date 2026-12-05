//
//  DepartureHomeSearchTests.swift
//  TravelLogHomeTests
//
//  The departure-home pick's binary search (`TripClassifier.lastHomeStay`)
//  against the scan it replaces, on sorted home stays with shared start
//  times, and the sortedness guard that keeps the scan for any other order.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct DepartureHomeSearchTests {

    /// The pick before the binary search: every earlier home stay, then the
    /// largest (startTime, id string).
    private func scanPick(_ tripStart: Date, _ homeStays: [Stay]) -> Stay? {
        homeStays
            .filter { $0.startTime < tripStart }
            .max(by: { ($0.startTime, $0.id.uuidString) < ($1.startTime, $1.id.uuidString) })
    }

    private func uuid(_ rng: inout SplitMix64) -> UUID {
        let a = rng.next(), b = rng.next()
        return withUnsafeBytes(of: (a, b)) { raw in
            UUID(uuid: raw.load(as: uuid_t.self))
        }
    }

    /// Home stays at whole hours, many sharing a start, in fetch order (ascending start).
    private func homeStays(in ctx: ModelContext, count: Int, rng: inout SplitMix64) -> [Stay] {
        var starts: [Double] = (0..<count).map { _ in Double(rng.next() % 200) * 3600 }
        starts.sort()
        return starts.map { offset in
            let start = Date(timeIntervalSinceReferenceDate: 700_000_000 + offset)
            let stay = Stay(
                startTime: start, endTime: start.addingTimeInterval(3600),
                centroidLatitude: 40, centroidLongitude: 20, h3IndexRes6: "H",
                pingCount: 1, distanceFromHomeKm: 0, pingIDs: [])
            stay.id = uuid(&rng)
            stay.category = .home
            ctx.insert(stay)
            return stay
        }
    }

    @Test("the binary search picks the scan's stay for every trip start, ties and edges included")
    func searchMatchesScan() throws {
        let ctx = ModelContext(try TestSupport.makeInMemoryContainer())
        var rng = SplitMix64(state: 0x5EED_A11C)
        for count in [0, 1, 2, 3, 17, 300] {
            let stays = homeStays(in: ctx, count: count, rng: &rng)
            let starts = try #require(TripClassifier.ascendingStarts(stays))
            // Every hour from before the first stay to after the last, exact starts
            // included, plus half hours between them.
            for half in -4...410 {
                let tripStart = Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(half) * 1800)
                let fast = TripClassifier.lastHomeStay(before: tripStart, sortedHomeStays: stays, starts: starts)
                #expect(fast === scanPick(tripStart, stays), "count \(count), trip start \(half)")
            }
        }
    }

    @Test("on a full tie (same start, same id) both keep the earliest stay")
    func fullTieKeepsEarliest() throws {
        let ctx = ModelContext(try TestSupport.makeInMemoryContainer())
        var rng = SplitMix64(state: 7)
        let stays = homeStays(in: ctx, count: 4, rng: &rng)
        let shared = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let twin = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        for stay in stays { stay.startTime = shared; stay.id = twin }
        let starts = try #require(TripClassifier.ascendingStarts(stays))
        let tripStart = shared.addingTimeInterval(60)
        let fast = TripClassifier.lastHomeStay(before: tripStart, sortedHomeStays: stays, starts: starts)
        #expect(fast === stays[0])
        #expect(fast === scanPick(tripStart, stays))
    }

    @Test("unsorted home stays keep the scan, with the same anchor either way")
    func unsortedFallsBackToScan() throws {
        let ctx = ModelContext(try TestSupport.makeInMemoryContainer())
        var rng = SplitMix64(state: 11)
        let sorted = homeStays(in: ctx, count: 40, rng: &rng)
        let shuffled = sorted.reversed() as [Stay]
        #expect(TripClassifier.ascendingStarts(shuffled) == nil
            || Set(shuffled.map(\.startTime)).count == 1)
        let ring = TripClassifier.HomeRing(
            latitude: 40, longitude: 20, radiusKm: 25,
            startedAt: Date(timeIntervalSinceReferenceDate: 600_000_000), endedAt: nil)
        let starts = TripClassifier.ascendingStarts(sorted)
        for hour in stride(from: -2, through: 205, by: 3) {
            let tripStart = Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(hour) * 3600)
            let fast = TripClassifier.departureHomeAnchor(
                tripStart: tripStart, homeStays: sorted, homeRings: [ring], homeStarts: starts)
            let scan = TripClassifier.departureHomeAnchor(
                tripStart: tripStart, homeStays: shuffled, homeRings: [ring])
            #expect(fast?.latitude == scan?.latitude && fast?.longitude == scan?.longitude)
        }
    }
}
