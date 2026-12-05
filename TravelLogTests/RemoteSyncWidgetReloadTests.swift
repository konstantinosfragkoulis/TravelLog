//
//  RemoteSyncWidgetReloadTests.swift
//  TravelLogTests
//
//  Pins the CloudKit sync diagnostics and the post-import maintenance pass
//  ordering. (The new-hex widget reload throttle tests went with the widget
//  snapshot writer, which throttles its own background hex reloads.)
//

import Testing
import Foundation
@testable import TravelLog

private actor MaintenancePassRecorder {
    private var values: [String] = []

    func append(_ value: String) {
        values.append(value)
    }

    func snapshot() -> [String] {
        values
    }
}

private actor MaintenancePassLatch {
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        released = true
        let waiting = continuations
        continuations.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}

struct RemoteSyncWidgetReloadTests {

    @Test("title maintenance waits for a successful completed CloudKit import")
    func completedImportGate() {
        let finished = Date(timeIntervalSinceReferenceDate: 100)
        #expect(AppDelegate.shouldRunPostCloudImportMaintenance(
            eventType: .import, endDate: finished,
            succeeded: true, iCloudEnabled: true))
        #expect(!AppDelegate.shouldRunPostCloudImportMaintenance(
            eventType: .import, endDate: nil,
            succeeded: true, iCloudEnabled: true))
        #expect(!AppDelegate.shouldRunPostCloudImportMaintenance(
            eventType: .import, endDate: finished,
            succeeded: false, iCloudEnabled: true))
        #expect(!AppDelegate.shouldRunPostCloudImportMaintenance(
            eventType: .export, endDate: finished,
            succeeded: true, iCloudEnabled: true))
        #expect(!AppDelegate.shouldRunPostCloudImportMaintenance(
            eventType: .import, endDate: finished,
            succeeded: true, iCloudEnabled: false))
    }

    @Test("only completed CloudKit imports and exports change the sync diagnostic; retried failures do not")
    func syncDiagnosticGate() {
        let finished = Date(timeIntervalSinceReferenceDate: 100)
        let failure = NSError(domain: "CKErrorDomain", code: 4)
        let deferral = CloudSyncFailure(description: "network unavailable", isRetryable: true)
        func change(_ type: CloudSyncEventType, _ end: Date?,
                    _ succeeded: Bool, _ error: Error?) -> AppDelegate.CloudKitSyncDiagnosticChange {
            AppDelegate.cloudKitSyncDiagnosticChange(
                eventType: type, endDate: end, succeeded: succeeded, error: error)
        }
        #expect(change(.import, finished, false, failure) == .failed)
        #expect(change(.export, finished, false, nil) == .failed)
        #expect(change(.setup, finished, false, failure) == .none)
        #expect(change(.import, nil, false, failure) == .none)
        #expect(change(.export, finished, true, nil) == .succeeded)
        #expect(change(.import, finished, false, deferral) == .none)
        #expect(change(.export, finished, false, deferral) == .none)
    }

    @Test("a later success clears only the failure its own operation recorded")
    func syncDiagnosticClearsOnSameOperationSuccess() {
        let suite = "SyncDiagnostic-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let finished = Date(timeIntervalSinceReferenceDate: 100)
        let failure = NSError(domain: "CKErrorDomain", code: 4)
        let deferral = CloudSyncFailure(description: "network unavailable", isRetryable: true)
        func apply(_ type: CloudSyncEventType, _ succeeded: Bool, _ error: Error?) {
            AppDelegate.applyCloudKitSyncDiagnostic(
                eventType: type, endDate: finished, succeeded: succeeded,
                error: error, defaults: defaults)
        }
        var message: String? { defaults.string(forKey: AppDelegate.lastCloudKitErrorKey) }

        apply(.import, false, deferral)
        #expect(message == nil)

        apply(.import, false, failure)
        #expect(message?.isEmpty == false)
        apply(.export, true, nil)
        #expect(message?.isEmpty == false, "an export success says nothing about imports")
        apply(.import, false, deferral)
        #expect(message?.isEmpty == false, "a deferral neither records nor clears")
        apply(.import, true, nil)
        #expect(message == nil)
        #expect(defaults.string(forKey: AppDelegate.lastCloudKitErrorEventTypeKey) == nil)

        // A setup failure carries no operation tag, so no event clears it.
        defaults.set("setup failed", forKey: AppDelegate.lastCloudKitErrorKey)
        apply(.import, true, nil)
        apply(.export, true, nil)
        #expect(message == "setup failed")
    }

    @Test("Settings follows the engine's phase under the switch")
    @MainActor
    func iCloudSyncStatus() {
        let synced = Date(timeIntervalSinceReferenceDate: 100)
        let later = Date(timeIntervalSinceReferenceDate: 200)
        func status(
            _ preference: Bool, _ phase: CloudSyncController.Phase, _ last: Date?
        ) -> AppDelegate.ICloudSyncStatus {
            AppDelegate.iCloudSyncStatus(preference: preference, phase: phase, lastSyncedAt: last)
        }
        // Switch off: nothing, unless the user deleted the iCloud data.
        #expect(status(false, .off, synced) == .off)
        #expect(status(false, .synced(synced), synced) == .off)
        #expect(status(false, .zonePurged, synced) == .zonePurged)
        // Starting: the stored stamp stands, else waiting.
        #expect(status(true, .off, synced) == .lastSynced(synced))
        #expect(status(true, .off, nil) == .waitingForFirstSync)
        // A new account scope waits for its first fetch whatever the stamp says.
        #expect(status(true, .waitingForFirstSync, synced) == .waitingForFirstSync)
        #expect(status(true, .synced(later), synced) == .lastSynced(later))
        #expect(status(true, .synced(synced), later) == .lastSynced(later))
        #expect(status(true, .signedOut, synced) == .signedOut)
        #expect(status(true, .accountChanged, synced) == .accountChanged)
        #expect(status(true, .quotaExceeded, synced) == .quotaExceeded)
    }

    @Test("a successful import or export stamps the last sync; a failure or deferral does not")
    func lastSyncStamp() {
        let suite = "SyncStamp-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let finished = Date(timeIntervalSinceReferenceDate: 200)
        func apply(_ type: CloudSyncEventType, _ succeeded: Bool) {
            AppDelegate.applyCloudKitSyncDiagnostic(
                eventType: type, endDate: finished, succeeded: succeeded,
                error: succeeded ? nil : NSError(domain: "CKErrorDomain", code: 4), defaults: defaults)
        }
        apply(.import, false)
        #expect(defaults.object(forKey: AppDelegate.lastSuccessfulCloudSyncAtKey) == nil)
        apply(.export, true)
        #expect(defaults.double(forKey: AppDelegate.lastSuccessfulCloudSyncAtKey)
            == finished.timeIntervalSinceReferenceDate)
    }

    @Test("failed CloudKit event diagnostics include the operation, timestamp, and error")
    func failedSyncEventDescription() {
        let finished = Date(timeIntervalSince1970: 1_700_000_000)
        let expectedTimestamp = ISO8601DateFormatter().string(from: finished)

        let importMessage = AppDelegate.cloudKitSyncFailureDescription(
            eventType: .import,
            errorDescription: "network unavailable",
            timestamp: finished
        )
        #expect(importMessage?.contains("import") == true)
        #expect(importMessage?.contains(expectedTimestamp) == true)
        #expect(importMessage?.contains("network unavailable") == true)

        #expect(AppDelegate.cloudKitSyncFailureDescription(
            eventType: .setup,
            errorDescription: "ignored",
            timestamp: finished
        ) == nil)
    }

    @Test("completed-import maintenance supersedes pending speculative push work")
    func completedImportSupersedesPendingPush() async throws {
        let admissions = AuditAsyncBarrier()
        let release = AuditAsyncBarrier()
        let coalescer = RemotePushCoalescer(waitForQuietWindow: {
            await release.wait(until: 1)
            try Task.checkCancellation()
        }, admitted: { await admissions.arrive() })
        let recorder = MaintenancePassRecorder()

        let push = Task {
            await coalescer.schedule {
                await recorder.append("push")
            }
        }
        await admissions.wait(until: 1)
        let completedImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("completed-import")
            }
        }
        await admissions.wait(until: 2)
        await release.arrive()
        await push.value
        await completedImport.value

        #expect(await recorder.snapshot() == ["completed-import"])
    }

    @Test("a push superseded by completed-import maintenance waits for that pass")
    func supersededPushAwaitsCompletedImport() async throws {
        let admissions = AuditAsyncBarrier()
        let release = AuditAsyncBarrier()
        let coalescer = RemotePushCoalescer(waitForQuietWindow: {
            await release.wait(until: 1)
            try Task.checkCancellation()
        }, admitted: { await admissions.arrive() })
        let recorder = MaintenancePassRecorder()
        let latch = MaintenancePassLatch()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        var startedIterator = started.makeAsyncIterator()

        let push = Task {
            await coalescer.schedule {
                await recorder.append("push")
            }
            await recorder.append("push-returned")
        }
        await admissions.wait(until: 1)
        let completedImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("completed-import-start")
                startedContinuation.yield()
                await latch.wait()
                await recorder.append("completed-import-end")
            }
        }
        await admissions.wait(until: 2)
        await release.arrive()
        _ = await startedIterator.next()
        // The push's background window must still be held.
        try await Task.sleep(for: .milliseconds(30))
        #expect(await !recorder.snapshot().contains("push-returned"))
        await latch.release()
        await push.value
        await completedImport.value

        #expect(await recorder.snapshot()
            == ["completed-import-start", "completed-import-end", "push-returned"])
    }

    @Test("a superseded push follows every completed-import pass that replaces its replacement",
          .timeLimit(.minutes(1)))
    func supersededPushFollowsReplacementChain() async throws {
        let admissions = AuditAsyncBarrier()
        let release = AuditAsyncBarrier()
        let coalescer = RemotePushCoalescer(waitForQuietWindow: {
            await release.wait(until: 1)
            try Task.checkCancellation()
        }, admitted: { await admissions.arrive() })
        let recorder = MaintenancePassRecorder()
        let firstLatch = MaintenancePassLatch()
        let secondLatch = MaintenancePassLatch()
        let (firstStarted, firstContinuation) = AsyncStream<Void>.makeStream()
        var firstIterator = firstStarted.makeAsyncIterator()
        let (secondStarted, secondContinuation) = AsyncStream<Void>.makeStream()
        var secondIterator = secondStarted.makeAsyncIterator()

        let push = Task {
            await coalescer.schedule {
                await recorder.append("push")
            }
            await recorder.append("push-returned")
        }
        await admissions.wait(until: 1)
        let firstImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("first-import-start")
                firstContinuation.yield()
                await firstLatch.wait()
                await recorder.append("first-import-end")
            }
        }
        await admissions.wait(until: 2)
        await release.arrive()
        _ = await firstIterator.next()
        // Let the superseded push settle on the first import before a later
        // completed import replaces that still-running pass.
        try await Task.sleep(for: .milliseconds(30))
        let secondImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("second-import-start")
                secondContinuation.yield()
                await secondLatch.wait()
                await recorder.append("second-import-end")
            }
        }
        await admissions.wait(until: 3)
        await firstLatch.release()
        _ = await secondIterator.next()
        // The push's background window must still be held.
        try await Task.sleep(for: .milliseconds(30))
        #expect(await !recorder.snapshot().contains("push-returned"))
        await secondLatch.release()
        await push.value
        await firstImport.value
        await secondImport.value

        #expect(await recorder.snapshot() == [
            "first-import-start", "first-import-end",
            "second-import-start", "second-import-end", "push-returned",
        ])
    }

    @Test("a push joined to completed-import maintenance follows its replacement",
          .timeLimit(.minutes(1)))
    func joinedPushFollowsReplacedCompletedImport() async throws {
        let admissions = AuditAsyncBarrier()
        let release = AuditAsyncBarrier()
        let coalescer = RemotePushCoalescer(waitForQuietWindow: {
            await release.wait(until: 1)
            try Task.checkCancellation()
        }, admitted: { await admissions.arrive() })
        let recorder = MaintenancePassRecorder()
        let latch = MaintenancePassLatch()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        var startedIterator = started.makeAsyncIterator()

        let firstImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("first-import")
            }
        }
        await admissions.wait(until: 1)
        let push = Task {
            await coalescer.schedule {
                await recorder.append("push")
            }
            await recorder.append("push-returned")
        }
        await admissions.wait(until: 2)
        let secondImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("second-import-start")
                startedContinuation.yield()
                await latch.wait()
                await recorder.append("second-import-end")
            }
        }
        await admissions.wait(until: 3)
        await release.arrive()
        _ = await startedIterator.next()
        // The push's background window must still be held.
        try await Task.sleep(for: .milliseconds(30))
        #expect(await !recorder.snapshot().contains("push-returned"))
        await latch.release()
        await push.value
        await firstImport.value
        await secondImport.value

        #expect(await recorder.snapshot()
            == ["second-import-start", "second-import-end", "push-returned"])
    }

    @Test("a speculative push joins pending authoritative maintenance")
    func pendingCompletedImportCannotBeSupersededByPush() async throws {
        let admissions = AuditAsyncBarrier()
        let release = AuditAsyncBarrier()
        let coalescer = RemotePushCoalescer(waitForQuietWindow: {
            await release.wait(until: 1)
            try Task.checkCancellation()
        }, admitted: { await admissions.arrive() })
        let recorder = MaintenancePassRecorder()

        let completedImport = Task {
            await coalescer.schedule(authoritative: true) {
                await recorder.append("completed-import")
            }
        }
        await admissions.wait(until: 1)
        let push = Task {
            await coalescer.schedule {
                await recorder.append("push")
            }
        }
        await admissions.wait(until: 2)
        await release.arrive()
        await completedImport.value
        await push.value

        #expect(await recorder.snapshot() == ["completed-import"])
    }

    @Test("a cancelled waiter cannot race its replacement into maintenance")
    func cancelledWaiterCannotRunWithReplacement() async throws {
        let coalescer = RemotePushCoalescer(
            quietWindow: .milliseconds(10))
        let recorder = MaintenancePassRecorder()
        let latch = MaintenancePassLatch()
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        var startedIterator = started.makeAsyncIterator()

        let initial = Task {
            await coalescer.schedule {
                await recorder.append("initial")
                startedContinuation.yield()
                await latch.wait()
            }
        }
        _ = await startedIterator.next()

        let replaced = Task {
            await coalescer.schedule {
                await recorder.append("replaced")
            }
        }
        // Let the first replacement pass its debounce and suspend on the
        // running initial pass before a newer request cancels it.
        try await Task.sleep(for: .milliseconds(30))
        let replacement = Task {
            await coalescer.schedule {
                await recorder.append("replacement")
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        await latch.release()

        await initial.value
        await replaced.value
        await replacement.value

        #expect(await recorder.snapshot() == ["initial", "replacement"])
    }
}
