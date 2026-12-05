//
//  IntentDataError.swift
//  TravelLog
//
//  The failures the read-only Siri and Shortcuts intents report when they
//  cannot read the journal. A failed required read, the empty in-memory
//  fallback store, or a store the one-time update has not activated yet is
//  not "no travel", so an intent throws one of these instead of speaking an
//  empty answer.
//

import AppIntents
import Foundation
import os.log

nonisolated enum IntentDataError: Error, CustomLocalizedStringResourceConvertible {
    case unavailable
    /// The store is detached while the one-time update runs (plan 1.7):
    /// nothing is read or written until it is active.
    case updating

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unavailable:
            LocalizedStringResource(
                "app-intent.data-unavailable",
                defaultValue: "Travel Log couldn't read your travel data. Try again in a moment.",
                comment: "Siri and Shortcuts response when the travel journal could not be read, so no answer is given."
            )
        case .updating:
            MigrationText.intentUpdating
        }
    }

    private static let logger = Logger(subsystem: "com.travellog.app", category: "AppIntents")

    /// Refuses a store that is not the persistent journal: `.updating` while
    /// the launch coordinator has not activated it (`migrationPending`),
    /// `.unavailable` for the in-memory fallback. Capture
    /// `AppDelegate.modelContainer` before reading the mode: its initializer
    /// records the mode.
    static func requirePersistentStore(
        _ isPersistentStore: Bool, mode: AppDelegate.ContainerMode = AppDelegate.containerMode
    ) throws {
        guard isPersistentStore else {
            if mode == .migrationPending {
                logger.notice("Intent refused: the store is not active yet (update pending).")
                throw IntentDataError.updating
            }
            logger.error("Intent refused: the journal store is the in-memory fallback.")
            throw IntentDataError.unavailable
        }
    }

    /// Runs `body` and turns any storage error into `.unavailable`.
    static func reading<T>(_ intent: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw mapped(error, intent: intent)
        }
    }

    /// Logs a storage error and replaces it with `.unavailable`, or with
    /// `.updating` for a store that is not active yet. Cancellation stays
    /// cancellation.
    static func mapped(_ error: any Error, intent: String) -> any Error {
        if error is CancellationError || error is IntentDataError { return error }
        if let storeError = error as? StoreError, storeError == .notActive {
            logger.notice("\(intent, privacy: .public) refused: the store is not active yet.")
            return IntentDataError.updating
        }
        logger.error("\(intent, privacy: .public) read failed: \(error.localizedDescription, privacy: .private)")
        return IntentDataError.unavailable
    }

    /// Refuses the in-memory fallback, then runs `read` on a detached worker
    /// so an intent never reduces rows on the main thread. Caller
    /// cancellation reaches the worker; only a complete value returns.
    static func detachedRead<Value: Sendable>(
        _ intent: String,
        isPersistentStore: Bool,
        _ read: @escaping @Sendable (_ checkCancellation: () throws -> Void) throws -> Value
    ) async throws -> Value {
        try requirePersistentStore(isPersistentStore)
        try Task.checkCancellation()
        #if DEBUG
        let readFailure = IntentRead.failureForTesting
        #endif
        let worker = Task.detached(priority: .userInitiated) { () throws -> Value in
            let checkCancellation: () throws -> Void = { try Task.checkCancellation() }
            #if DEBUG
            return try IntentRead.$failureForTesting.withValue(readFailure) {
                try IntentDataError.reading(intent) { try read(checkCancellation) }
            }
            #else
            return try IntentDataError.reading(intent) { try read(checkCancellation) }
            #endif
        }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            worker.cancel()
        }
    }
}

/// Required intent reads, so tests can fail one by name.
nonisolated enum IntentRead: Sendable, Equatable {
    case dayStays, tripEntities, searchTrips

    #if DEBUG
    /// `IntentDataError.detachedRead` re-installs it on its detached worker.
    @TaskLocal static var failureForTesting: (@Sendable (IntentRead) throws -> Void)?
    #endif

    /// Test checkpoint immediately before a required read; a no-op in release.
    static func check(_ read: IntentRead) throws {
        #if DEBUG
        try failureForTesting?(read)
        #endif
    }
}
