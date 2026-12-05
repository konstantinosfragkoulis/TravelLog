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

        nonisolated var isPersistent: Bool {
            if case .inMemory = self { return false }
            return true
        }

        nonisolated var errorDescription: String? {
            switch self {
            case .persisted: nil
            case .localFallback(let description), .inMemory(let description): description
            }
        }
    }

    nonisolated private static let containerModeStorage =
        OSAllocatedUnfairLock(initialState: ContainerMode.persisted)

    /// Synchronous diagnostic/UI surface for the static container initializer.
    nonisolated static var containerMode: ContainerMode {
        containerModeStorage.withLock { $0 }
    }

    private nonisolated static func recordContainerMode(_ mode: ContainerMode) {
        containerModeStorage.withLock { $0 = mode }
    }

    /// The shared ModelContainer, initialized once and shared with the SwiftUI environment.
    ///
    /// One SQLite database, `Application Support/TravelLog.sqlite`, in the app's
    /// own container (not the App Group: a suspended app holding a lock on a file
    /// in a shared container is killed, and the widgets read a JSON snapshot
    /// instead). The store applies its own SQL migrations on open. If the open
    /// fails (a corrupted file, a schema newer than this build), it falls back to
    /// in-memory storage so the app can present an explicit recovery state. The
    /// on-disk file is NEVER deleted - a future update or manual recovery can
    /// still open it. The old SwiftData store files are left untouched.
    nonisolated static let modelContainer: ModelContainer = {
        let logger = Logger(subsystem: "com.travellog.app", category: "ModelContainer")
        // Every store write holds background time and is interrupted, not
        // killed, when the system suspends the app. Set before the first write.
        StoreWriteActivity.isEnabled = true
        let schema = Schema(StoreModelTypes.all)

        // The store itself never talks to CloudKit: the sync engine
        // (`configureCloudSync`) reads and writes it through `StoreSyncAdapter`.
        let configuration = ModelConfiguration(
            "TravelLog",
            schema: schema,
            isStoredInMemoryOnly: false,
            groupContainer: .none
        )

        do {
            let container = try ModelContainer(for: schema, configurations: [configuration])
            recordContainerMode(.persisted)
            return container
        } catch {
            let errorDetail = String(describing: error)
            logger.critical("ModelContainer creation failed: \(error.localizedDescription). Falling back to in-memory storage. On-disk store preserved at: \(configuration.url.path)")
            do {
                let container = try ModelContainer(
                    for: schema,
                    configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
                )
                recordContainerMode(.inMemory(errorDescription: errorDetail))
                return container
            } catch {
                // If even the in-memory schema cannot be realized, no usable container remains;
                // trap with a descriptive message.
                logger.critical("In-memory ModelContainer fallback also failed: \(error.localizedDescription)")
                fatalError("Store unusable — cannot create an in-memory container: \(error)")
            }
        }
    }()
}
