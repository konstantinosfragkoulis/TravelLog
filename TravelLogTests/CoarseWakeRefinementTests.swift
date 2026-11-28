//
//  CoarseWakeRefinementTests.swift
//  TravelLogTests
//
//  Pins when a coarse background wake asks for one precise fix, and that the
//  precise answer is not dropped as a repeat of the coarse fix it refines.
//

import CoreLocation
import Foundation
import Testing
@testable import TravelLog

@MainActor
struct CoarseWakeRefinementTests {

    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func refines(
        _ accuracy: Double, foreground: Bool = false, full: Bool = true, last: Date? = nil
    ) -> Bool {
        LocationService.refinesCoarseWake(
            bestAccuracy: accuracy, isForeground: foreground, fullAccuracy: full,
            lastRefinementAt: last, now: now)
    }

    @Test("a coarse background wake asks for a precise fix; a precise one does not")
    func coarseWakeRefines() {
        #expect(refines(1_414))
        #expect(!refines(1_000))
        #expect(!refines(65))
    }

    @Test("no refinement in the foreground or with reduced accuracy")
    func foregroundAndReducedAccuracySkip() {
        #expect(!refines(1_414, foreground: true))
        #expect(!refines(1_414, full: false))
    }

    @Test("one refinement per cooldown; a clock set back does not block it")
    func cooldown() {
        let cooldown = LocationService.refinementCooldown
        #expect(!refines(1_414, last: now.addingTimeInterval(-cooldown + 1)))
        #expect(refines(1_414, last: now.addingTimeInterval(-cooldown)))
        #expect(refines(1_414, last: now.addingTimeInterval(60)))
    }

    @Test("a fix at least twice as precise refines a stored one; a redelivery does not")
    func refinementIsNotARepeat() {
        #expect(PingRecorder.refines(23, stored: 1_414))
        #expect(PingRecorder.refines(500, stored: 1_000))
        #expect(!PingRecorder.refines(1_414, stored: 1_414))
        #expect(!PingRecorder.refines(600, stored: 1_000))
        #expect(!PingRecorder.refines(-1, stored: 1_414))
        #expect(!PingRecorder.refines(10, stored: 0))
    }

    @Test("the precise answer to a coarse wake is saved; a redelivery of the coarse fix is not")
    func preciseAnswerLands() async throws {
        let recorder = PingRecorder(modelContainer: try TestSupport.makeInMemoryContainer())
        let base = Date(timeIntervalSince1970: 1_721_772_800)
        func fix(_ seconds: TimeInterval, accuracy: Double) -> LiveLocationCandidate {
            LiveLocationCandidate(
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 44.3, longitude: 12.9),
                    altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: -1,
                    course: -1, speed: -1, timestamp: base.addingTimeInterval(seconds)),
                source: .liveSLC)
        }
        let coarse = await recorder.processLocations(
            [fix(0, accuracy: 1_414)], defaults: TestSupport.liveFloorFreeDefaults)
        let redelivery = await recorder.processLocations(
            [fix(5, accuracy: 1_414)], defaults: TestSupport.liveFloorFreeDefaults)
        let precise = await recorder.processLocations(
            [fix(12, accuracy: 23)], defaults: TestSupport.liveFloorFreeDefaults)
        let count = await recorder.totalPingCount()
        #expect(coarse.contains(.locationPing))
        #expect(redelivery.isEmpty)
        #expect(precise.contains(.locationPing))
        #expect(count == 2)
    }
}
