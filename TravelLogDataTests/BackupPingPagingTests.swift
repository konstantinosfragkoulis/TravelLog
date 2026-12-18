//
//  BackupPingPagingTests.swift
//  TravelLogDataTests
//
//  The backup writes its pings in keyset pages (`ExportSnapshotter`), and an
//  export whose reads saw a store change (a sync apply is not gated) reads
//  again. Pins that the file holds every ping exactly once, oldest first and
//  then by id, across a page boundary inside a run of equal timestamps; that
//  a write between pages yields the store's later state, never a mix; that a
//  store still changing is written after the last attempt; and that a stored
//  id that is not a UUID fails the export instead of dropping its row.
//

import Foundation
import Synchronization
import Testing
@testable import TravelLog

@MainActor
struct BackupPingPagingTests {

    private nonisolated static let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() throws -> ModelContainer {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        for index in 0..<(ExportSnapshotter.pingPageSize + 37) {
            // Runs of seven pings share a timestamp, so the page boundary
            // (5,000) falls inside a run and only the id orders it.
            context.insert(LocationPing(
                timestamp: Self.base.addingTimeInterval(Double(index / 7) * 60),
                latitude: 44.3, longitude: 12.9, horizontalAccuracy: 10, h3IndexRes6: "86abc"))
        }
        try context.save()
        return container
    }

    private func storedOrder(_ container: ModelContainer) throws -> [UUID] {
        try ModelContext(container).fetch(FetchDescriptor<LocationPing>(
            sortBy: [SortDescriptor(\.timestamp), SortDescriptor(\.id)])).map(\.id)
    }

    private func exportedOrder(_ snapshotter: ExportSnapshotter) async throws -> [UUID] {
        let payload = try TripDataImporter.parse(try await snapshotter.exportData())
        var exported: [UUID] = []
        try payload.pings.forEachChunk { chunk, _ in exported += chunk.map(\.id) }
        return exported
    }

    @Test("a sync write between pages yields the later state, never a mix of two")
    func writeBetweenPagesReadsAgain() async throws {
        let container = try makeStore()
        let first = try #require(try storedOrder(container).first)
        let snapshotter = ExportSnapshotter(modelContainer: container)
        let wrote = Mutex(false)
        await snapshotter.setPingPageHook { page in
            guard page == 2, !wrote.withLock({ $0 }) else { return }
            wrote.withLock { $0 = true }
            // One transaction, as a sync apply writes: the oldest ping goes,
            // an even older one arrives (before the first page's keys).
            let writer = ModelContext(container)
            writer.changeOrigin = StoreChangeRecord.remote
            let rows = try writer.fetch(FetchDescriptor<LocationPing>(predicate: #Predicate { $0.id == first }))
            for row in rows { writer.delete(row) }
            writer.insert(LocationPing(
                timestamp: Self.base.addingTimeInterval(-60), latitude: 44.3, longitude: 12.9,
                horizontalAccuracy: 10, h3IndexRes6: "86abc"))
            try writer.save()
        }
        let exported = try await exportedOrder(snapshotter)
        #expect(wrote.withLock { $0 })
        #expect(exported == (try storedOrder(container)))
        #expect(!exported.contains(first))
    }

    @Test("a store that keeps changing fails the export after the last attempt, keeping the earlier file",
          arguments: [false, true])
    func changingStoreFailsTheExport(encrypted: Bool) async throws {
        let container = try makeStore()
        let snapshotter = ExportSnapshotter(modelContainer: container)
        let attempts = Mutex(0)
        await snapshotter.setPingPageHook { page in
            guard page == 2 else { return }
            attempts.withLock { $0 += 1 }
            // The last ping moves before the cursor: published as read, the
            // file would miss it.
            let writer = ModelContext(container)
            let rows = try writer.fetch(FetchDescriptor<LocationPing>(
                sortBy: [SortDescriptor(\.timestamp, order: .reverse)]))
            let last = try #require(rows.first)
            last.timestamp = Self.base.addingTimeInterval(-Double(attempts.withLock { $0 }) * 60)
            try writer.save()
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupPingPagingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("backup.\(TripDataExporter.backupFileExtension)")
        try Data("an earlier backup".utf8).write(to: url)
        let sealing = encrypted ? try BackupEncryption.Sealing(password: "correct horse", iterations: 1_000) : nil
        await #expect(throws: BackupStoreKeptChanging.self) {
            try await snapshotter.writeBackupFile(BackupExtras(), to: url, sealing: sealing)
        }
        #expect(attempts.withLock { $0 } == ExportSnapshotter.consistentAttempts)
        #expect(try Data(contentsOf: url) == Data("an earlier backup".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [url.lastPathComponent])
    }

    @Test("every sealing of one export key gets its own nonce")
    func retrySealingsHaveDistinctNonces() throws {
        let sealing = try BackupEncryption.Sealing(password: "correct horse", iterations: 1_000)
        let attempts = try (0..<8).map { _ in try sealing.withFreshNonce() }
        let nonces = Set(([sealing] + attempts).map(\.header.nonce))
        #expect(nonces.count == 9)
        for attempt in attempts {
            #expect(attempt.header.salt == sealing.header.salt)
            #expect(attempt.header.check == sealing.header.check)
            #expect(attempt.header.iterations == sealing.header.iterations)
        }
    }

    @Test("a stored ping id that is not a UUID fails the export")
    func malformedIDFailsTheExport() async throws {
        let container = try makeStore()
        try container.database.write {
            _ = try $0.run(#"UPDATE "location_ping" SET "id" = X'01' WHERE "pk" = 1"#)
        }
        let snapshotter = ExportSnapshotter(modelContainer: container)
        await #expect(throws: StoreError.self) { _ = try await snapshotter.exportData() }
    }

    @Test("pings span pages exactly once, oldest first then by id")
    func pingsSpanPagesInOrder() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let count = ExportSnapshotter.pingPageSize + 37
        for index in 0..<count {
            // Runs of seven pings share a timestamp, so the page boundary
            // (5,000) falls inside a run and only the id orders it.
            let ping = LocationPing(
                timestamp: base.addingTimeInterval(Double(index / 7) * 60),
                latitude: 44.3, longitude: 12.9, horizontalAccuracy: 10, h3IndexRes6: "86abc")
            context.insert(ping)
        }
        try context.save()
        let expected = try ModelContext(container).fetch(FetchDescriptor<LocationPing>(
            sortBy: [SortDescriptor(\.timestamp), SortDescriptor(\.id)])).map(\.id)

        let payload = try TripDataImporter.parse(
            try await ExportSnapshotter(modelContainer: container).exportData())
        var exported: [UUID] = []
        try payload.pings.forEachChunk { chunk, _ in exported += chunk.map(\.id) }
        #expect(exported.count == count)
        #expect(Set(exported).count == count)
        #expect(exported == expected)
    }
}
