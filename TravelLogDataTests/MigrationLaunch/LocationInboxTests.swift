//
//  LocationInboxTests.swift
//  TravelLogDataTests
//
//  The durable location inbox (plan 1.8): append and fsync per callback,
//  torn tails, undecodable lines, the cursor, the memory backlog.
//

import CoreLocation
import Foundation
import Testing
@testable import TravelLog

nonisolated enum InboxFixture {
    static let base = Date(timeIntervalSinceReferenceDate: 786_089_600)

    static func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "LocationInboxTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    static func fix(_ offset: TimeInterval, latitude: Double = 44.3, longitude: Double = 12.9) -> LiveLocationCandidate {
        LiveLocationCandidate(
            timestamp: base.addingTimeInterval(offset), latitude: latitude, longitude: longitude,
            horizontalAccuracy: 20, altitude: 10, verticalAccuracy: 5, source: .liveSLC)
    }

    static func record(_ offset: TimeInterval, latitude: Double = 44.3) -> LocationInbox.Record {
        LocationInbox.Record(receivedAt: base.addingTimeInterval(offset),
                             payload: .locations([fix(offset, latitude: latitude)]))
    }

    struct StubVisit: VisitEventSource {
        let coordinate: CLLocationCoordinate2D
        let horizontalAccuracy: CLLocationAccuracy
        let arrivalDate: Date
        let departureDate: Date
    }

    static func visit(arrival: TimeInterval, departure: TimeInterval? = nil) -> VisitObservation {
        VisitObservation(
            source: StubVisit(
                coordinate: CLLocationCoordinate2D(latitude: 44.3, longitude: 12.9),
                horizontalAccuracy: 25,
                arrivalDate: base.addingTimeInterval(arrival),
                departureDate: departure.map { base.addingTimeInterval($0) } ?? .distantFuture),
            receivedAt: base.addingTimeInterval((departure ?? arrival) + 60))
    }

    /// Every record left, committing each.
    static func drainAll(_ inbox: LocationInbox) throws -> [LocationInbox.Content] {
        var contents: [LocationInbox.Content] = []
        while let entry = try inbox.next() {
            contents.append(entry.content)
            try inbox.commit(entry)
        }
        return contents
    }
}

@Suite("Location inbox")
struct LocationInboxTests {

    @Test func appendedRecordsComeBackInOrderAndTheCursorPersists() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        #expect(inbox.isEmpty)
        let records = (0..<3).map { InboxFixture.record(Double($0) * 60) }
        for record in records { #expect(inbox.append(record) == .durable) }

        let first = try #require(try inbox.next())
        #expect(first.content == .record(records[0]))
        // Not committed: the same entry again.
        #expect(try inbox.next() == first)
        try inbox.commit(first)

        // A new process (new instance) resumes after the committed record.
        let reopened = LocationInbox(directory: dir)
        #expect(try InboxFixture.drainAll(reopened) == records.dropFirst().map { .record($0) })
        #expect(reopened.isEmpty)
        #expect(try reopened.resetIfDrained())
        let size = try FileManager.default.attributesOfItem(atPath: reopened.fileURL.path)[.size] as? NSNumber
        #expect(size?.intValue == 0)
    }

    @Test func resetRefusesWhileAnEntryWaits() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        inbox.append(InboxFixture.record(0))
        #expect(try inbox.resetIfDrained() == false)
        #expect(!inbox.isEmpty)
    }

    @Test func aTornTailIsNeverReadAndIsCutBeforeTheNextAppend() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        let kept = InboxFixture.record(0)
        inbox.append(kept)
        // A crash mid-write left half a line.
        let handle = try FileHandle(forWritingTo: inbox.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"payload":{"locations""#.utf8))
        try handle.close()

        let reopened = LocationInbox(directory: dir)
        let first = try #require(try reopened.next())
        #expect(first.content == .record(kept))
        try reopened.commit(first)
        #expect(try reopened.next() == nil)

        let later = InboxFixture.record(120)
        #expect(reopened.append(later) == .durable)
        #expect(try InboxFixture.drainAll(LocationInbox(directory: dir)) == [.record(later)])
    }

    @Test func aCompleteUndecodableLineIsReportedAndPassed() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        inbox.append(InboxFixture.record(0))
        let handle = try FileHandle(forWritingTo: inbox.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("not json\n".utf8))
        try handle.close()
        let after = InboxFixture.record(60)
        inbox.append(after)

        let contents = try InboxFixture.drainAll(LocationInbox(directory: dir))
        #expect(contents == [.record(InboxFixture.record(0)), .undecodable, .record(after)])
    }

    @Test func aCursorPastTheEndRestartsAtZero() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        inbox.append(InboxFixture.record(0))
        _ = try InboxFixture.drainAll(inbox)
        // The reset truncated the file, then the process died before the
        // cursor write.
        try FileManager.default.removeItem(at: inbox.fileURL)
        FileManager.default.createFile(atPath: inbox.fileURL.path, contents: Data())

        let reopened = LocationInbox(directory: dir)
        let fresh = InboxFixture.record(300)
        #expect(reopened.append(fresh) == .durable)
        #expect(try InboxFixture.drainAll(LocationInbox(directory: dir)) == [.record(fresh)])
    }

    @Test func aRefusedWriteKeepsTheRecordInMemoryAheadOfLaterOnes() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        let refused = LocationLockBox(true)
        inbox.appendFaultForTesting = { refused.value ? POSIXError(.EPERM) : nil }
        let early = InboxFixture.record(0)
        #expect(inbox.append(early) == .memoryOnly)
        #expect(inbox.backlogCount == 1)
        // Still refused: the later record queues behind it in memory.
        let middle = InboxFixture.record(30)
        #expect(inbox.append(middle) == .memoryOnly)
        // A memory entry is readable and committable (drain without disk).
        let entry = try #require(try inbox.next())
        #expect(entry.content == .record(early))

        refused.value = false
        let late = InboxFixture.record(60)
        #expect(inbox.append(late) == .durable)
        #expect(inbox.backlogCount == 0)
        #expect(try InboxFixture.drainAll(LocationInbox(directory: dir)) == [.record(early), .record(middle), .record(late)])
    }

    @Test func aCrashBetweenWriteAndFsyncLeavesAtMostOneCopy() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        inbox.afterWriteBeforeSyncForTesting = { throw POSIXError(.EIO) }
        let record = InboxFixture.record(0)
        _ = inbox.append(record)
        // The process dies here: its memory backlog is gone. Whatever the
        // file kept is read exactly once.
        let contents = try InboxFixture.drainAll(LocationInbox(directory: dir))
        #expect(contents.count <= 1)
        #expect(contents.allSatisfy { $0 == .record(record) })
    }

    @Test func visitsAndLocationsRoundTrip() throws {
        let dir = InboxFixture.directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = LocationInbox(directory: dir)
        let visit = LocationInbox.Record(receivedAt: InboxFixture.base, payload: .visit(InboxFixture.visit(arrival: 0, departure: 600)))
        let fixes = LocationInbox.Record(
            receivedAt: InboxFixture.base,
            payload: .locations([InboxFixture.fix(0), InboxFixture.fix(30, latitude: 44.4)]))
        inbox.append(visit)
        inbox.append(fixes)
        #expect(try InboxFixture.drainAll(LocationInbox(directory: dir)) == [.record(visit), .record(fixes)])
    }
}

/// A tiny lock-protected box for test flags read from `@Sendable` seams.
nonisolated final class LocationLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
