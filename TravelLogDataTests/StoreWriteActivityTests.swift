//
//  StoreWriteActivityTests.swift
//  TravelLogDataTests
//
//  Store writes under thread pressure. The system starts its answer to a
//  background-time request through Swift's cooperative pool, so writes that
//  waited for that answer from tasks used the pool up and deadlocked (the
//  scenario suites ran into it from `ModelContext.save`: every cooperative
//  thread waiting for an answer). Writes now start at once and the answer
//  only holds the time or interrupts the write.
//

import Foundation
import Testing
@testable import TravelLog

/// Blocks the threads of a pool until released (at the latest by a watchdog
/// thread, so a regression fails instead of hanging). `isSaturated` tells
/// whether enough blockers got a thread to use the pool up.
nonisolated private final class PoolPressure: @unchecked Sendable {
    enum Pool { case cooperative, global }

    private let hold = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)
    private let count: Int
    private(set) var isSaturated = false
    private let lock = NSLock()
    private var released = false
    private(set) var releasedByWatchdog = false

    init(_ pool: Pool, watchdog seconds: Double) {
        let needed: Int
        switch pool {
        case .cooperative:
            // More tasks than the pool has threads (one per core), each
            // holding its thread; the test itself may hold one more.
            let width = ProcessInfo.processInfo.activeProcessorCount
            count = width + 4
            needed = width - 1
            for _ in 0..<count { Task.detached { [hold, entered] in Self.block(hold, entered) } }
        case .global:
            // More than the global queues' 64-thread cap (shared with other threads).
            count = 80
            needed = 60
            for _ in 0..<count { DispatchQueue.global().async { [hold, entered] in Self.block(hold, entered) } }
        }
        Thread.detachNewThread { [self] in
            Thread.sleep(forTimeInterval: seconds)
            release(byWatchdog: true)
        }
        var running = 0
        while running < needed, entered.wait(timeout: .now() + 5) == .success { running += 1 }
        isSaturated = running == needed
        // Let the remaining blockers take any thread still free.
        Thread.sleep(forTimeInterval: 0.2)
    }

    private static func block(_ semaphore: DispatchSemaphore, _ entered: DispatchSemaphore) {
        entered.signal()
        semaphore.wait()
    }

    func release(byWatchdog: Bool = false) {
        let first = lock.withLock {
            defer { released = true }
            if !released { releasedByWatchdog = byWatchdog }
            return !released
        }
        guard first else { return }
        for _ in 0..<count { hold.signal() }
    }
}

@Suite(.serialized)
struct StoreWriteActivityTests {

    private static let base = Date(timeIntervalSinceReferenceDate: 700_000_000)

    /// Writes once on a plain thread while `pool` is blocked; true if it
    /// finished before the watchdog released the pool.
    private func writeOnAThread(while pool: PoolPressure.Pool) throws -> Bool {
        let url = TestSupport.temporaryStoreURL()
        defer { TestSupport.removeStoreFamily(at: url) }
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let database = container.database
        try database.write { try $0.execute("CREATE TABLE pressure_probe (n INTEGER)") }

        let pressure = PoolPressure(pool, watchdog: 20)
        #expect(pressure.isSaturated, "the pool was not used up")
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? database.write { try $0.execute("INSERT INTO pressure_probe (n) VALUES (1)") }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 10) == .success
        pressure.release()
        if !finished { _ = done.wait(timeout: .now() + 10) }
        #expect(try database.write { try $0.scalarInt("SELECT COUNT(*) FROM pressure_probe") } == 1)
        return finished
    }

    @Test func writeFinishesWhileTheCooperativePoolIsBlocked() throws {
        let wasEnabled = StoreWriteActivity.isEnabled
        StoreWriteActivity.isEnabled = true
        defer { StoreWriteActivity.isEnabled = wasEnabled }
        #expect(try writeOnAThread(while: .cooperative), "the write waited for the background-time answer")
    }

    @Test func writeFinishesWhileTheGlobalPoolIsStarved() throws {
        let wasEnabled = StoreWriteActivity.isEnabled
        StoreWriteActivity.isEnabled = true
        defer { StoreWriteActivity.isEnabled = wasEnabled }
        #expect(try writeOnAThread(while: .global), "the write waited for the background-time answer")
    }

    @Test @MainActor func mainActorSavesFinishWhileTheGlobalPoolIsStarved() throws {
        let wasEnabled = StoreWriteActivity.isEnabled
        StoreWriteActivity.isEnabled = true
        defer { StoreWriteActivity.isEnabled = wasEnabled }
        let url = TestSupport.temporaryStoreURL()
        defer { TestSupport.removeStoreFamily(at: url) }
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)

        // (A blocked cooperative pool alone did not stop the answer to a
        // request made on the main thread.)
        let pressure = PoolPressure(.global, watchdog: 10)
        defer { pressure.release() }
        #expect(pressure.isSaturated, "the pool was not used up")
        for day in 0..<20 {
            let start = Self.base.addingTimeInterval(Double(day) * 86_400)
            context.insert(Stay(startTime: start, endTime: start.addingTimeInterval(3_600),
                                centroidLatitude: 10, centroidLongitude: 20, h3IndexRes6: "86aaaaaaaffffff",
                                pingCount: day + 1, distanceFromHomeKm: 0, pingIDs: []))
            try context.save()
        }
        pressure.release()

        #expect(!pressure.releasedByWatchdog, "a save waited for the background-time answer")
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<Stay>()) == 20)
    }
}
