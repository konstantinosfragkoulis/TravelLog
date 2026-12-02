//
//  LiveFixJumpTests.swift
//  TravelLogTests
//
//  A live fix without a valid altitude (a Wi-Fi or cell position) that lies
//  farther from the previous accepted fix than any transport could have
//  gone since is dropped before it makes a ping, a map cell or a stay. A
//  flight's first fix on landing, a fix with a valid altitude and ordinary
//  Wi-Fi fixes all land.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import TravelLog

@MainActor
@Suite("Live fix impossible jumps")
struct LiveFixJumpTests {
    private static let base = Date(timeIntervalSince1970: 1_760_000_000)
    private static let lat = 40.0
    private static let lon = -30.0

    /// A point `km` due east of the base point.
    private static func east(_ km: Double) -> Double {
        lon + km * 1_000 / (111_320 * cos(lat * .pi / 180))
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let km: Double
        let seconds: TimeInterval
        let accuracy: Double
        let verticalAccuracy: Double
        let rejected: Bool
        var testDescription: String { name }
    }

    nonisolated static let cases: [Case] = [
        Case(name: "a precise fix without altitude 43 km off after 6 minutes is rejected",
             km: 43, seconds: 337, accuracy: 10, verticalAccuracy: -1, rejected: true),
        Case(name: "the same jump with a valid altitude is not judged",
             km: 43, seconds: 337, accuracy: 10, verticalAccuracy: 5, rejected: false),
        Case(name: "a flight's first fix on landing, 2,000 km after three hours, lands",
             km: 2_000, seconds: 3 * 3_600, accuracy: 1_414, verticalAccuracy: -1, rejected: false),
        Case(name: "a fast flight with a tail wind lands",
             km: 3_500, seconds: 3 * 3_600, accuracy: 40, verticalAccuracy: -1, rejected: false),
        Case(name: "a Wi-Fi fix a kilometre on after five minutes lands",
             km: 1, seconds: 300, accuracy: 40, verticalAccuracy: -1, rejected: false),
        Case(name: "a high-speed train's 30 km in ten minutes lands",
             km: 30, seconds: 600, accuracy: 65, verticalAccuracy: -1, rejected: false),
        Case(name: "a cell fix whose accuracy covers the jump lands",
             km: 10, seconds: 60, accuracy: 5_000, verticalAccuracy: -1, rejected: false),
        Case(name: "10,000 km in two hours is rejected",
             km: 10_000, seconds: 2 * 3_600, accuracy: 1_414, verticalAccuracy: -1, rejected: true),
    ]

    @Test(arguments: cases)
    func rule(_ item: Case) {
        let judged = PingRecorder.impliesImpossibleJump(
            fromTime: Self.base, latitude: Self.lat, longitude: Self.lon, accuracy: 10,
            toTime: Self.base.addingTimeInterval(item.seconds), latitude: Self.lat,
            longitude: Self.east(item.km), accuracy: item.accuracy,
            verticalAccuracy: item.verticalAccuracy)
        #expect(judged == item.rejected)
    }

    private func candidate(km: Double, at seconds: TimeInterval, accuracy: Double = 10,
                           verticalAccuracy: Double) -> LiveLocationCandidate {
        LiveLocationCandidate(
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: Self.lat, longitude: Self.east(km)),
                altitude: verticalAccuracy < 0 ? 0 : 5, horizontalAccuracy: accuracy,
                verticalAccuracy: verticalAccuracy, course: -1, speed: -1,
                timestamp: Self.base.addingTimeInterval(seconds)),
            source: .liveSLC)
    }

    /// The ghost is dropped whether it arrives alone or in a batch with the
    /// fixes around it, and the fix after it is judged against the last
    /// accepted one.
    @Test(arguments: [false, true])
    func ghostFixMakesNoPing(oneBatch: Bool) async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let recorder = PingRecorder(modelContainer: container)
        let fixes = [
            candidate(km: 0, at: 0, verticalAccuracy: 4),
            candidate(km: 43, at: 337, verticalAccuracy: -1),
            candidate(km: 0.2, at: 638, accuracy: 5, verticalAccuracy: -1),
        ]
        if oneBatch {
            await recorder.processLocations(fixes, defaults: TestSupport.liveFloorFreeDefaults)
        } else {
            for fix in fixes {
                await recorder.processLocations([fix], defaults: TestSupport.liveFloorFreeDefaults)
            }
        }

        let pings = try ModelContext(container).fetch(FetchDescriptor<LocationPing>(
            sortBy: [SortDescriptor(\.timestamp)]))
        #expect(pings.map(\.timestamp) == [Self.base, Self.base.addingTimeInterval(638)])
        let cells = try ModelContext(container).fetch(FetchDescriptor<HexVisit>()).map(\.h3Index)
        #expect(!cells.contains(H3Service.cellIndex(latitude: Self.lat, longitude: Self.east(43)) ?? ""))
    }

    private func pingTimes(_ container: ModelContainer) throws -> [Date] {
        try ModelContext(container).fetch(FetchDescriptor<LocationPing>(
            sortBy: [SortDescriptor(\.timestamp)])).map(\.timestamp)
    }

    /// Another device's fix synced into the store never judges this
    /// device's: half an hour after one 2,000 km away, a fix lands.
    @Test func anotherDevicesSyncedFixJudgesNothing() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LocationPing(
            timestamp: Self.base, latitude: Self.lat, longitude: Self.east(2_000),
            horizontalAccuracy: 5, h3IndexRes6: H3Service.cellIndex(
                latitude: Self.lat, longitude: Self.east(2_000)) ?? "",
            altitude: 10, verticalAccuracy: 3, source: .liveSLC))
        try context.save()
        let recorder = PingRecorder(modelContainer: container)

        await recorder.processLocations(
            [candidate(km: 0, at: 1_800, accuracy: 40, verticalAccuracy: -1)],
            defaults: TestSupport.liveFloorFreeDefaults)

        #expect(try pingTimes(container).count == 2)
    }

    /// A wrong fix that passed the allowance after hours without fixes does
    /// not lock out right ones: the first fix back is rejected, and the
    /// next that agrees with it a minute or more later lands and re-anchors.
    @Test func twoAgreeingRejectedFixesOutvoteAWrongAnchor() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let recorder = PingRecorder(modelContainer: container)
        let fixes = [
            candidate(km: 0, at: 0, verticalAccuracy: 4),
            // Eight hours later, a mislocated Wi-Fi fix 2,000 km away passes.
            candidate(km: 2_000, at: 8 * 3_600, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.1, at: 8 * 3_600 + 300, accuracy: 40, verticalAccuracy: -1),
            // A repeat inside the minute does not count twice.
            candidate(km: 0.1, at: 8 * 3_600 + 330, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.2, at: 8 * 3_600 + 600, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.3, at: 8 * 3_600 + 900, accuracy: 40, verticalAccuracy: -1),
        ]
        for fix in fixes {
            await recorder.processLocations([fix], defaults: TestSupport.liveFloorFreeDefaults)
        }

        let landed: [TimeInterval] = try pingTimes(container).map { $0.timeIntervalSince(Self.base) }
        let eight: TimeInterval = 8 * 3_600
        let expected: [TimeInterval] = [0, eight, eight + 600, eight + 900]
        #expect(landed == expected)
    }

    /// Correct fixes arriving every 30 s still outvote a wrong anchor: a
    /// rejected fix that agrees with the earlier witness keeps it, so the
    /// third is a minute past the first.
    @Test func agreeingFixesFasterThanTheRecoveryWindowRecover() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let recorder = PingRecorder(modelContainer: container)
        let eight: TimeInterval = 8 * 3_600
        let fixes = [
            candidate(km: 0, at: 0, verticalAccuracy: 4),
            candidate(km: 2_000, at: eight, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.1, at: eight + 300, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.3, at: eight + 330, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.5, at: eight + 360, accuracy: 40, verticalAccuracy: -1),
            candidate(km: 0.7, at: eight + 390, accuracy: 40, verticalAccuracy: -1),
        ]
        for fix in fixes {
            await recorder.processLocations([fix], defaults: TestSupport.liveFloorFreeDefaults)
        }

        let landed: [TimeInterval] = try pingTimes(container).map { $0.timeIntervalSince(Self.base) }
        let expected: [TimeInterval] = [0, eight, eight + 360, eight + 390]
        #expect(landed == expected)
    }

    /// A fix stamped with the anchor's own time had no time to travel: one
    /// 43 km away is rejected and leaves the anchor.
    @Test func aFixAtTheAnchorsTimeIsJudged() {
        let anchor = PingRecorder.JumpFix(
            timestamp: Self.base, latitude: Self.lat, longitude: Self.lon, accuracy: 10)
        let jump = PingRecorder.JumpFix(
            timestamp: Self.base, latitude: Self.lat, longitude: Self.east(43), accuracy: 10)
        let judged = PingRecorder.judgeJump(
            jump, verticalAccuracy: -1, state: PingRecorder.JumpState(anchor: anchor, rejected: nil))
        #expect(!judged.accepted)
        #expect(judged.state.anchor == anchor)
    }

    /// A batch whose save failed is judged again on retry from the state
    /// before it: the ghost between two good fixes is still dropped, not
    /// admitted as older than the anchor the failed attempt advanced to.
    @Test func failedSaveRetryStillDropsTheGhost() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let recorder = PingRecorder(modelContainer: container)
        let fixes = [
            candidate(km: 0, at: 0, verticalAccuracy: 4),
            candidate(km: 43, at: 337, verticalAccuracy: -1),
            candidate(km: 0.2, at: 638, accuracy: 5, verticalAccuracy: -1),
        ]
        await recorder.setFailNextLiveSaveForTesting(true)
        await recorder.processLocations(fixes, defaults: TestSupport.liveFloorFreeDefaults)
        #expect(try pingTimes(container).isEmpty)

        await recorder.processLocations([], defaults: TestSupport.liveFloorFreeDefaults)
        #expect(try pingTimes(container) == [Self.base, Self.base.addingTimeInterval(638)])
    }

    /// The state a recorder is given persists across recorders (a relaunch);
    /// one given none keeps its own.
    @Test func jumpStatePersistsInTheGivenDefaults() async throws {
        let suite = "LiveFixJumpTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let first = try TestSupport.makeInMemoryContainer()
        await PingRecorder(modelContainer: first).processLocations(
            [candidate(km: 0, at: 0, verticalAccuracy: 4)],
            defaults: TestSupport.liveFloorFreeDefaults, jumpStateDefaults: UserDefaults(suiteName: suite))

        let relaunched = try TestSupport.makeInMemoryContainer()
        await PingRecorder(modelContainer: relaunched).processLocations(
            [candidate(km: 43, at: 337, verticalAccuracy: -1)],
            defaults: TestSupport.liveFloorFreeDefaults, jumpStateDefaults: UserDefaults(suiteName: suite))
        #expect(try pingTimes(relaunched).isEmpty)

        let fresh = try TestSupport.makeInMemoryContainer()
        await PingRecorder(modelContainer: fresh).processLocations(
            [candidate(km: 43, at: 337, verticalAccuracy: -1)], defaults: TestSupport.liveFloorFreeDefaults)
        #expect(try pingTimes(fresh).count == 1)
    }

    @Test("a wipe that clears the saved state also clears the running recorder's anchor")
    func clearedJumpStateForgetsTheAnchor() async throws {
        let suite = "LiveFixJumpTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let container = try TestSupport.makeInMemoryContainer()
        let recorder = PingRecorder(modelContainer: container)
        await recorder.processLocations(
            [candidate(km: 0, at: 0, verticalAccuracy: 4)],
            defaults: TestSupport.liveFloorFreeDefaults, jumpStateDefaults: UserDefaults(suiteName: suite))

        UserDefaults(suiteName: suite)?.removeObject(forKey: PingRecorder.jumpStateKey)
        await recorder.processLocations(
            [candidate(km: 43, at: 337, verticalAccuracy: -1)],
            defaults: TestSupport.liveFloorFreeDefaults, jumpStateDefaults: UserDefaults(suiteName: suite))
        #expect(try pingTimes(container).count == 2)
    }
}
