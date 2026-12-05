//
//  StoreActivationTests.swift
//  TravelLogDataTests
//
//  The store contracts the update migration builds on: a detached container
//  opens and creates nothing, a must-exist attach never creates a file and
//  checks identity before writing, closeForActivation checkpoints and closes
//  (and fails retryably, leaving the store usable), isPopulated counts entity
//  rows only, a staged store_meta write commits or rolls back with the rows,
//  and `migrated` rows are never local changes.
//

import Foundation
import SQLite3
import Testing
@testable import TravelLog

/// A test's commit hook refuses the COMMIT (turning it into a rollback) while set.
nonisolated(unsafe) private var refuseCommit = false

struct StoreActivationTests {

    private static let base = Date(timeIntervalSinceReferenceDate: 700_000_000)

    private func stay(_ day: Double) -> Stay {
        Stay(startTime: Self.base.addingTimeInterval(day * 86_400),
             endTime: Self.base.addingTimeInterval(day * 86_400 + 3_600),
             centroidLatitude: 10, centroidLongitude: 20, h3IndexRes6: "86aaaaaaaffffff",
             pingCount: 1, distanceFromHomeKm: 0, pingIDs: [])
    }

    private func directory() throws -> URL {
        let url = TestSupport.temporaryStoreURL().deletingPathExtension()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func count(_ container: ModelContainer, _ sql: String) throws -> Int {
        try container.database.write { try $0.scalarInt(sql) }
    }

    private func metaValue(_ container: ModelContainer, _ key: String) throws -> SQLValue? {
        try container.database.write {
            try $0.query("SELECT \"value\" FROM \"store_meta\" WHERE \"key\" = ?", [.text(key)]).first?.first
        }
    }

    @Test func detachedContainerCreatesNothingAndThrowsNotActive() throws {
        let folder = try directory().appendingPathComponent("absent", isDirectory: true)
        let url = folder.appendingPathComponent("TravelLog.sqlite")
        let container = ModelContainer(detachedFor: TestSupport.schema, configuration: ModelConfiguration(url: url))
        let context = ModelContext(container)
        #expect(!container.isAttached)
        #expect(throws: StoreError.notActive) { try context.fetch(FetchDescriptor<Stay>()) }
        #expect(throws: StoreError.notActive) { try container.storeID() }
        let early = stay(1)
        context.insert(early)
        #expect(throws: StoreError.notActive) { try context.save() }
        #expect(throws: StoreError.storeMissing) { try container.attach(mustExist: true) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(throws: StoreError.storeMissing) { try ModelContainer.isPopulated(storeAt: url) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        try container.attach(mustExist: false)
        #expect(container.isAttached && FileManager.default.fileExists(atPath: url.path))
        // An object inserted while detached never takes a stored row's number.
        #expect(throws: StoreError.self) { try context.save() }
        context.rollback()
        context.insert(stay(2))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<Stay>()) == 1)
    }

    @Test func isPopulatedCountsEntityRowsOnly() throws {
        let url = try directory().appendingPathComponent("fresh.sqlite")
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        #expect(try !container.isPopulated())
        let context = ModelContext(container)
        let row = stay(1)
        context.insert(row)
        try context.save()
        #expect(try container.isPopulated())
        context.delete(row)
        try context.save()
        #expect(try count(container, "SELECT COUNT(*) FROM \"change_log\"") > 0)
        #expect(try !container.isPopulated())
        try container.closeForActivation()
        #expect(try !ModelContainer.isPopulated(storeAt: url))
    }

    @Test func closeForActivationThenMustExistAttachChecksIdentity() throws {
        let folder = try directory()
        let stagingURL = folder.appendingPathComponent("staging.sqlite")
        let staging = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: stagingURL))
        let context = ModelContext(staging)
        for day in 0..<5 { context.insert(stay(Double(day))) }
        context.stageMetaWrite(key: "migration_receipt", value: .text("R1"))
        try context.save()
        let storeID = try staging.storeID()

        // A statement left unfinalized makes the checked close fail: retryable, still usable.
        var leaked: OpaquePointer?
        try staging.database.write { db in _ = sqlite3_prepare_v2(db.handle, "SELECT 1", -1, &leaked, nil) }
        let failure = #expect(throws: SQLiteError.self) { try staging.closeForActivation() }
        #expect(failure?.isRetryable == true)
        #expect(staging.isAttached)
        #expect(try context.fetchCount(FetchDescriptor<Stay>()) == 5)
        try staging.database.write { _ in _ = sqlite3_finalize(leaked) }

        try staging.closeForActivation()
        #expect(!staging.isAttached)
        let walSize = (try? FileManager.default.attributesOfItem(atPath: stagingURL.path + "-wal"))?[.size] as? NSNumber
        #expect((walSize?.intValue ?? 0) == 0)

        let finalURL = folder.appendingPathComponent("TravelLog.sqlite")
        try FileManager.default.moveItem(at: stagingURL, to: finalURL)
        let final = ModelContainer(detachedFor: TestSupport.schema, configuration: ModelConfiguration(url: finalURL))
        let before = FileManager.default.contents(atPath: finalURL.path)
        #expect(throws: StoreError.self) {
            try final.attach(mustExist: true) { meta in
                guard meta.storeID == UUID() else { throw StoreError(message: "mismatch") }
            }
        }
        #expect(!final.isAttached)
        #expect(FileManager.default.contents(atPath: finalURL.path) == before)
        try final.attach(mustExist: true) { meta in
            guard meta.storeID == storeID, meta.values["migration_receipt"] == .text("R1") else {
                throw StoreError(message: "mismatch")
            }
        }
        #expect(try ModelContext(final).fetchCount(FetchDescriptor<Stay>()) == 5)
    }

    @Test func heldReaderFailsCloseRetryably() throws {
        let url = try directory().appendingPathComponent("held.sqlite")
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let holding = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let reader = Thread { _ = try? container.database.read { _ in holding.signal(); release.wait() } }
        reader.start()
        holding.wait()
        let failure = #expect(throws: StoreError.self) { try container.closeForActivation(readerTimeout: 0.2) }
        #expect(failure?.isRetryable == true)
        #expect(container.isAttached)
        release.signal()
        try container.closeForActivation()
        #expect(!container.isAttached)
    }

    @Test func stagedMetaWriteCommitsAndRollsBackWithTheRows() throws {
        let url = try directory().appendingPathComponent("meta.sqlite")
        let container = try ModelContainer(for: TestSupport.schema, configurations: ModelConfiguration(url: url))
        let context = ModelContext(container)
        let receipt = SQLValue.text("{\"id\":\"W1\"}")

        context.stageMetaWrite(key: "wipe_receipt", value: receipt)
        #expect(context.hasChanges)
        context.rollback()
        #expect(!context.hasChanges)

        try container.database.write { db in
            _ = sqlite3_commit_hook(db.handle, { _ in refuseCommit ? 1 : 0 }, nil)
        }
        refuseCommit = true
        defer { refuseCommit = false }
        context.insert(stay(1))
        context.stageMetaWrite(key: "wipe_receipt", value: receipt)
        #expect(throws: SQLiteError.self) { try context.save() }
        #expect(try count(container, "SELECT COUNT(*) FROM \"stay\"") == 0)
        #expect(try metaValue(container, "wipe_receipt") == nil)
        refuseCommit = false
        try context.save()
        #expect(try count(container, "SELECT COUNT(*) FROM \"stay\"") == 1)
        #expect(try metaValue(container, "wipe_receipt") == receipt)

        context.stageMetaWrite(key: "store_id", value: .blob(Data(count: 16)))
        #expect(throws: StoreError.self) { try context.save() }
        context.rollback()
        context.stageMetaWrite(key: "wipe_receipt", value: .null)
        try context.save()
        #expect(try metaValue(container, "wipe_receipt") == nil)
    }

    @Test func migratedOriginIsNeverALocalChange() throws {
        let container = try TestSupport.makeInMemoryContainer()
        container.defaultChangeOrigin = StoreChangeRecord.migrated
        let context = ModelContext(container)
        #expect(context.changeOrigin == StoreChangeRecord.migrated)
        context.insert(stay(1))
        try context.save()
        let adapter = StoreSyncAdapter(container: container)
        #expect(try adapter.localChanges(after: 0, limit: 100).changes.isEmpty)
        let records = try context.changes(after: StoreChangeToken(store: container.storeID(), seq: 0))
        #expect(records.map(\.origin) == [StoreChangeRecord.migrated])

        container.defaultChangeOrigin = StoreChangeRecord.local
        let local = ModelContext(container)
        local.insert(stay(2))
        try local.save()
        #expect(try adapter.localChanges(after: 0, limit: 100).changes.count == 1)
    }
}
