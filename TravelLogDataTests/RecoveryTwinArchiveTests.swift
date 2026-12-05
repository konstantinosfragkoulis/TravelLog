//
//  RecoveryTwinArchiveTests.swift
//  TravelLogTests
//
//  A queue that an older build left holding two archives under one trip id
//  loses neither: Restore removes only its own archive, and every pruning
//  path waits until each archive of an id settled.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor @Suite(IsolatedLineageDefaults())
struct RecoveryTwinArchiveTests {

    private static let day: TimeInterval = 24 * 60 * 60
    private static let village = (lat: 44.3, lon: 13.09)

    private func date(day offset: Double) -> Date {
        Date(timeIntervalSinceReferenceDate: (offset + 9_500) * Self.day)
    }

    private func makeVillageStay(_ ctx: ModelContext, day: Double) -> Stay {
        let start = date(day: day)
        let stay = Stay(
            startTime: start, endTime: start.addingTimeInterval(4 * 3_600),
            centroidLatitude: Self.village.lat, centroidLongitude: Self.village.lon,
            h3IndexRes6: "V", pingCount: 2, distanceFromHomeKm: 15, pingIDs: [])
        stay.category = .destination
        ctx.insert(stay)
        return stay
    }

    private func record(_ id: UUID, at instant: Double, stays: [Stay]) -> DissolvedTripRecord {
        DissolvedTripRecord(
            id: id, dissolvedAt: date(day: instant), displayName: "Village",
            startDate: date(day: 0), endDate: date(day: 2), isComplete: true,
            destinationSummary: "Village", countryCodes: "", classifiedByAI: false,
            aiGeneratedTitle: nil, aiGeneratedSummary: nil, summarySourceRaw: nil,
            sourceRaw: DataSource.liveSLC.rawValue, customName: nil, userEdited: false,
            stays: stays.enumerated().map {
                .init(id: $0.element.id, categoryRaw: "destination", orderInTrip: $0.offset)
            })
    }

    private func queueDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("twin-archive-queue-\(UUID().uuidString)")
    }

    @Test("restoring one of two archives a queue holds under one trip id removes that archive alone, and the other then completes the trip")
    func legacyTwinArchivesRestoreOneAtATime() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let ctx = ModelContext(container)
        let a = makeVillageStay(ctx, day: 0)
        let b = makeVillageStay(ctx, day: 1)
        a.category = .home
        b.category = .home
        try ctx.save()
        let tripID = UUID()
        let firstArchive = record(tripID, at: 3, stays: [a])
        let secondArchive = record(tripID, at: 3.000_001, stays: [b])
        let dir = queueDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // An older build's healing appended both in one batch.
        try DissolvedTripQueue.append([firstArchive, secondArchive], in: dir)
        #expect(DissolvedTripQueue.load(from: dir).count == 2)

        let classifier = TripClassifier(modelContainer: container)
        #expect(await classifier.restoreDissolvedTrip(firstArchive, markStaysSacred: true) == .restored)
        try DissolvedTripQueue.remove(archive: firstArchive, in: dir)
        let left = DissolvedTripQueue.load(from: dir)
        #expect(left.count == 1)
        #expect(left.first?.isSameArchive(as: secondArchive) == true)

        // The other archive's stay is still outstanding: no pruning path takes it.
        let read = ModelContext(container)
        let rows = try read.fetch(FetchDescriptor<Trip>())
        let stays = try read.fetch(FetchDescriptor<Stay>())
        #expect(!TripClassifier.returnedTripIsWhole(secondArchive, rows: rows, stays: stays))
        #expect(await classifier.settleReturnedDissolvedTrips([secondArchive]).isEmpty)

        #expect(await classifier.restoreDissolvedTrip(secondArchive, markStaysSacred: true) == .restored)
        let trips = try ModelContext(container).fetch(FetchDescriptor<Trip>())
        #expect(trips.count == 1)
        #expect(Set((trips.first?.stays ?? []).map(\.id)) == [a.id, b.id])
    }

    @Test("an id leaves the queue only once every archive under it settled")
    func idsSettleOnlyWhole() {
        let id = UUID()
        let other = UUID()
        let first = record(id, at: 3, stays: [])
        var second = record(id, at: 4, stays: [])
        second.customName = "Second"
        let lone = record(other, at: 5, stays: [])
        let queued = [first, second, lone]
        #expect(DissolvedTripQueue.idsSettledWhole([first, lone], of: queued) == [other])
        #expect(DissolvedTripQueue.idsSettledWhole([first, second, lone], of: queued) == [id, other])
        #expect(DissolvedTripQueue.idsSettledWhole([], of: queued).isEmpty)
    }

    @Test("removing one archive keeps the queue's bytes when the file is unreadable")
    func archiveRemovalFailsClosed() throws {
        let dir = queueDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try #require(DissolvedTripQueue.fileURL(in: dir))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let corrupt = Data("not json".utf8)
        try corrupt.write(to: url)
        #expect(throws: (any Error).self) {
            try DissolvedTripQueue.remove(archive: record(UUID(), at: 3, stays: []), in: dir)
        }
        #expect(try Data(contentsOf: url) == corrupt)
    }
}
