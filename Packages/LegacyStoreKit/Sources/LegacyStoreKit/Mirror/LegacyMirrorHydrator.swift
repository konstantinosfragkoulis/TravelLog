//
//  LegacyMirrorHydrator.swift
//  LegacyStoreKit
//
//  The hydration mirror: an NSPersistentCloudKitContainer over the released
//  V21 model, pointed at the old app's zone in the private database, that
//  imports the zone into a private store file (`runs/<id>/source/Mirror.store`)
//  for a fresh install whose only copy of its trips is there. One call is one
//  import round: load the store, wait for Core Data's import to finish,
//  release the store. Loading again later imports what changed since.
//
//  The mirror never initializes the CloudKit schema and never saves a
//  context, so it has nothing to export: the old zone is only read. The app
//  checks the result against a metadata capture of the zone
//  (`mirroringEvidence` on the closed store) before using it.
//

import CloudKit
import CoreData
public import Foundation
import os
import Synchronization

public enum LegacyMirrorError: Error, Sendable, Hashable {
    /// The store or the mirroring could not be set up.
    case loadFailed(domain: String, code: Int)
    /// Core Data's import ended with an error.
    case importFailed(domain: String, code: Int)
    /// No import finished within the time allowed.
    case timedOut
    /// The store could not be released.
    case releaseFailed(domain: String, code: Int)
}

public enum LegacyMirrorHydrator {

    /// Loads the mirror store at `url` (created if missing) with CloudKit
    /// mirroring of the private database's old zone, waits until an import
    /// that began after the load finishes, and releases the store.
    public static func importRound(
        storeAt url: URL, containerIdentifier: String, timeout: Duration
    ) async throws(LegacyMirrorError) {
        let container = makeContainer(storeAt: url, containerIdentifier: containerIdentifier)
        let events = ImportEvents(container: container)
        defer { events.stop() }
        try load(container)
        let outcome = await events.next(timeout: timeout)
        // Released whatever the outcome; the import's failure wins.
        var releaseError: LegacyMirrorError?
        do { try release(container) } catch { releaseError = error }
        switch outcome {
        case .imported: break
        case .failed(let error): throw error
        case .timedOut: throw .timedOut
        }
        if let releaseError { throw releaseError }
    }

    static func makeContainer(storeAt url: URL, containerIdentifier: String) -> NSPersistentCloudKitContainer {
        let container = NSPersistentCloudKitContainer(
            name: "Mirror", managedObjectModel: LegacySchemas.managedObjectModel(for: .v21))
        let description = NSPersistentStoreDescription(url: url)
        description.type = NSSQLiteStoreType
        description.shouldAddStoreAsynchronously = false
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        // Mirroring needs persistent history and remote-change notifications.
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        let options = NSPersistentCloudKitContainerOptions(containerIdentifier: containerIdentifier)
        options.databaseScope = .private
        description.cloudKitContainerOptions = options
        container.persistentStoreDescriptions = [description]
        return container
    }

    private static func load(_ container: NSPersistentCloudKitContainer) throws(LegacyMirrorError) {
        let failure = Mutex<LegacyMirrorError?>(nil)
        // Synchronous (`shouldAddStoreAsynchronously = false`): the handler
        // runs before this returns.
        container.loadPersistentStores { _, error in
            guard let error else { return }
            let (domain, code) = LegacyStoreError.frameworkCode(error)
            failure.withLock { $0 = .loadFailed(domain: domain, code: code) }
        }
        if let error = failure.withLock({ $0 }) { throw error }
    }

    private static func release(_ container: NSPersistentCloudKitContainer) throws(LegacyMirrorError) {
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            do {
                try coordinator.remove(store)
            } catch {
                let (domain, code) = LegacyStoreError.frameworkCode(error)
                throw .releaseFailed(domain: domain, code: code)
            }
        }
    }
}

/// Core Data's mirroring events for one container, reduced to the first
/// finished import (or a failed setup). Its state is guarded by `lock`.
private final class ImportEvents: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.travellog.app", category: "LegacyMirror")

    enum Outcome: Sendable {
        case imported
        case failed(LegacyMirrorError)
        case timedOut
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var waiter: CheckedContinuation<Outcome, Never>?
    private var observer: (any NSObjectProtocol)?

    init(container: NSPersistentCloudKitContainer) {
        let observer = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: container, queue: nil
        ) { [weak self] note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                as? NSPersistentCloudKitContainer.Event, event.endDate != nil else { return }
            switch event.type {
            case .export:
                // The mirror never saves, so it should never export: logged
                // for the device check that the old zone is only read.
                let seconds = event.endDate.map { $0.timeIntervalSince(event.startDate) } ?? 0
                let code = event.error.map { LegacyStoreError.frameworkCode($0).1 } ?? 0
                Self.logger.error(
                    "Mirror export event: succeeded \(event.succeeded, privacy: .public), \(seconds, privacy: .public) s, error \(code, privacy: .public)")
            case .setup where !event.succeeded:
                let (domain, code) = event.error.map(LegacyStoreError.frameworkCode) ?? ("CoreData+CloudKit", -1)
                self?.finish(.failed(.loadFailed(domain: domain, code: code)))
            case .import:
                if event.succeeded {
                    self?.finish(.imported)
                } else {
                    let (domain, code) = event.error.map(LegacyStoreError.frameworkCode) ?? ("CoreData+CloudKit", -1)
                    self?.finish(.failed(.importFailed(domain: domain, code: code)))
                }
            default:
                break
            }
        }
        lock.withLock { self.observer = observer }
    }

    private func finish(_ result: Outcome) {
        let resume: CheckedContinuation<Outcome, Never>? = lock.withLock {
            guard outcome == nil else { return nil }
            outcome = result
            defer { waiter = nil }
            return waiter
        }
        resume?.resume(returning: result)
    }

    func next(timeout: Duration) async -> Outcome {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finish(.timedOut)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let ready: Outcome? = lock.withLock {
                if let outcome { return outcome }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func stop() {
        let removed: (any NSObjectProtocol)? = lock.withLock {
            defer { observer = nil }
            return observer
        }
        if let removed { NotificationCenter.default.removeObserver(removed) }
    }
}
