//
//  AppDelegate+Persistence.swift
//  TravelLog
//
//  Created by Konstantinos Fragkoulis on 26/3/26.
//

import Foundation
import os.log

extension AppDelegate {

    /// App Group identifier shared with the widget extension: shared defaults
    /// and the widget snapshot. The store itself is not in the App Group.
    nonisolated static let appGroupIdentifier = "group.com.kfragkoulis.TravelLog"

    /// CloudKit container holding the synced store (matches the entitlements).
    nonisolated static let cloudKitContainerIdentifier = CloudSyncDefaultsKeys.cloudKitContainerIdentifier

    /// UserDefaults key for the user's iCloud sync preference. The sync
    /// engine (`CloudSyncController`) starts and stops on it without a relaunch.
    nonisolated static let iCloudSyncEnabledKey = CloudSyncDefaultsKeys.iCloudSyncEnabled

    /// Stores the last iCloud sync error for display in Settings.
    nonisolated static let lastCloudKitErrorKey = CloudSyncDefaultsKeys.lastCloudKitError

    /// How the process-wide store container was opened. Error payloads are
    /// strings rather than `Error` existentials so the value remains Sendable
    /// and can be read safely from any isolation domain.
    nonisolated enum ContainerMode: Equatable, Sendable {
        case persisted
        case localFallback(errorDescription: String)
        case inMemory(errorDescription: String)
        /// The store is detached: the launch coordinator has not activated
        /// it yet (a migration runs, waits or failed). Nothing may read,
        /// write or publish from it.
        case migrationPending

        nonisolated var isPersistent: Bool {
            switch self {
            case .inMemory, .migrationPending: false
            case .persisted, .localFallback: true
            }
        }

        nonisolated var errorDescription: String? {
            switch self {
            case .persisted, .migrationPending: nil
            case .localFallback(let description), .inMemory(let description): description
            }
        }
    }

    nonisolated private static let containerModeStorage =
        OSAllocatedUnfairLock(initialState: ContainerMode.migrationPending)

    /// Synchronous diagnostic/UI surface for the static container initializer.
    nonisolated static var containerMode: ContainerMode {
        containerModeStorage.withLock { $0 }
    }

    /// Set by `LaunchCoordinator` when it attaches the store.
    nonisolated static func recordContainerMode(_ mode: ContainerMode) {
        containerModeStorage.withLock { $0 = mode }
    }

    /// The shared ModelContainer, shared with the SwiftUI environment.
    ///
    /// One SQLite database, `Application Support/TravelLog.sqlite`, in the app's
    /// own container (not the App Group: a suspended app holding a lock on a file
    /// in a shared container is killed, and the widgets read a JSON snapshot
    /// instead). It starts DETACHED: no file is opened or created here, and
    /// every read and write throws the retryable `StoreError.notActive` until
    /// `LaunchCoordinator` has resolved this launch (moved the released app's
    /// SwiftData store over once, or verified the active store's identity)
    /// and attached it. An open failure is a coordinator failure state, never
    /// an in-memory fallback, and no file is ever deleted. The old SwiftData
    /// store files are left untouched.
    nonisolated static let modelContainer: ModelContainer = {
        // Every store write holds background time and is interrupted, not
        // killed, when the system suspends the app. Set before the first write.
        StoreWriteActivity.isEnabled = true
        let schema = Schema(StoreModelTypes.all)

        // The store itself never talks to CloudKit: the sync engine
        // (`configureCloudSync`) reads and writes it through `StoreSyncAdapter`.
        let configuration: ModelConfiguration
        if LaunchCoordinator.isTestHost {
            // A hosted test run never touches the simulator app's real store.
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "TravelLogTestHost", directoryHint: .isDirectory)
            configuration = ModelConfiguration("TravelLog", schema: schema, url: directory.appending(path: "TravelLog.sqlite"))
        } else {
            configuration = ModelConfiguration(
                "TravelLog",
                schema: schema,
                isStoredInMemoryOnly: false,
                groupContainer: .none
            )
        }
        recordContainerMode(.migrationPending)
        return ModelContainer(detachedFor: schema, configuration: configuration)
    }()
}
