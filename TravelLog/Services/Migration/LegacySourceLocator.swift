//
//  LegacySourceLocator.swift
//  TravelLog
//
//  Where the released app's SwiftData store lives, and the launch resolution
//  table (plan 1.2): what the coordinator does given state.json, the SQLite
//  store and the legacy family. The table is a pure function so every row is
//  tested without files.
//
//  Kept in the removal release: no LegacyStoreKit or gateway types.
//

import Foundation

/// The released app's store family: the main file and the files that travel
/// with it. Nothing here opens it.
nonisolated struct LegacyFamily: Equatable, Sendable {
    static let storeFileName = "TravelLog.store"
    /// Copied with the main file, in this order before it.
    static let sidecarSuffixes = ["-wal", "-shm"]
    /// Core Data's external storage (`.TravelLog_SUPPORT/_EXTERNAL_DATA/`):
    /// externally stored CloudKit archives live there (WP1).
    static let supportDirectoryName = ".TravelLog_SUPPORT"

    var kind: MigrationStateRecord.SourceKind
    /// The directory holding the family (`Library/Application Support`).
    var directory: URL
    /// The main file's name: `TravelLog.store`, or WP6's `Mirror.store`.
    var mainName: String = LegacyFamily.storeFileName

    /// Core Data's external storage folder for `mainName`.
    var supportName: String { "." + (mainName as NSString).deletingPathExtension + "_SUPPORT" }
    var mainURL: URL { directory.appending(path: mainName) }
    var supportDirectoryURL: URL { directory.appending(path: supportName, directoryHint: .isDirectory) }

    /// A member's name in the run's copy: the family renamed consistently to
    /// `TravelLog.store` (main, sidecars and external storage), which SQLite
    /// and Core Data accept as one family.
    func copyName(_ member: String) -> String {
        Self.copyName(member, mainName: mainName)
    }

    static func copyName(_ member: String, kind: MigrationStateRecord.SourceKind) -> String {
        copyName(member, mainName: kind == .oldZoneMirror ? "Mirror.store" : storeFileName)
    }

    private static func copyName(_ member: String, mainName: String) -> String {
        guard mainName != storeFileName else { return member }
        let support = "." + (mainName as NSString).deletingPathExtension + "_SUPPORT"
        if member.hasPrefix(support + "/") { return supportDirectoryName + member.dropFirst(support.count) }
        if member.hasPrefix(mainName) { return storeFileName + member.dropFirst(mainName.count) }
        return member
    }

    /// Family members relative to `directory`, in copy order: sidecars, then
    /// the main file, then every file under the support directory. Only
    /// members that exist are listed.
    func existingMembers(fileManager: FileManager = .default) -> [String] {
        var names: [String] = []
        for suffix in Self.sidecarSuffixes {
            let name = mainName + suffix
            if fileManager.fileExists(atPath: directory.appending(path: name).path(percentEncoded: false)) {
                names.append(name)
            }
        }
        if fileManager.fileExists(atPath: mainURL.path(percentEncoded: false)) {
            names.append(mainName)
        }
        let supportPath = supportDirectoryURL.path(percentEncoded: false)
        if let subpaths = try? fileManager.subpathsOfDirectory(atPath: supportPath) {
            var isDirectory: ObjCBool = false
            let files = subpaths.filter {
                fileManager.fileExists(atPath: supportPath + "/" + $0, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
            names.append(contentsOf: files.sorted().map { supportName + "/" + $0 })
        }
        return names
    }
}

/// Finds the legacy family by the released app's own rules
/// (main 7b10e9e `migrateStoreToAppGroupIfNeeded`): the App Group store wins;
/// otherwise the pre-App-Group store in the app's container, unless a
/// committed Delete All Data retired it (`legacyStoreRemovalPending_v1`).
nonisolated struct LegacySourceLocator: Sendable {
    /// main's `DataWipe.legacyStoreRemovalPendingKey`.
    static let removalPendingKey = "legacyStoreRemovalPending_v1"
    static let appGroupIdentifier = "group.com.kfragkoulis.TravelLog"

    /// `<App Group>/Library/Application Support`, nil when the group is unavailable.
    var appGroupSupportDirectory: URL?
    /// `<app container>/Library/Application Support`.
    var appSupportDirectory: URL
    /// Reads `legacyStoreRemovalPending_v1`.
    var removalPending: @Sendable () -> Bool

    static var production: LegacySourceLocator {
        LegacySourceLocator(
            appGroupSupportDirectory: FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
                .appending(path: "Library/Application Support", directoryHint: .isDirectory),
            appSupportDirectory: URL.applicationSupportDirectory,
            removalPending: { UserDefaults.standard.bool(forKey: removalPendingKey) })
    }

    func family(_ kind: MigrationStateRecord.SourceKind) -> LegacyFamily? {
        switch kind {
        case .appGroup: appGroupSupportDirectory.map { LegacyFamily(kind: .appGroup, directory: $0) }
        case .appContainer: LegacyFamily(kind: .appContainer, directory: appSupportDirectory)
        case .oldZoneMirror, .none: nil
        }
    }

    /// The family a migration reads, or nil when there is none.
    func locate(fileManager: FileManager = .default) -> LegacyFamily? {
        if let group = family(.appGroup), fileManager.fileExists(atPath: group.mainURL.path(percentEncoded: false)) {
            return group
        }
        if let local = family(.appContainer),
           fileManager.fileExists(atPath: local.mainURL.path(percentEncoded: false)),
           !removalPending() {
            return local
        }
        return nil
    }

    /// Every family file that exists, either location (for downgrade
    /// detection and reports; never for choosing a source).
    func anyFamilyExists(fileManager: FileManager = .default) -> Bool {
        [family(.appGroup), family(.appContainer)].compactMap { $0 }.contains {
            !$0.existingMembers(fileManager: fileManager).isEmpty
        }
    }
}

// MARK: - Launch resolution (plan 1.2)

/// What launch knows before deciding.
nonisolated struct LaunchFacts: Equatable, Sendable {
    enum StateFact: Equatable, Sendable {
        case missing
        /// EPERM/EACCES: before the first unlock.
        case notReady
        /// Undecodable, or written by a newer build.
        case unreadable
        case record(MigrationStateRecord)
    }

    /// `Application Support/TravelLog.sqlite` (only consulted without state).
    enum FinalStoreFact: Equatable, Sendable {
        case missing
        /// Some row in the 15 entity tables.
        case populated
        /// No entity rows: empty, or only `store_meta` / `change_log` / `sync_*`.
        case empty
        case notReady
        /// A read failure that can pass (busy, I/O): never judged empty.
        case transientlyUnreadable
        /// Exists but is not a readable store (not a database, corrupt).
        case unreadable
    }

    var state: StateFact
    var finalStore: FinalStoreFact
    /// The located family (`LegacySourceLocator.locate`).
    var legacy: MigrationStateRecord.SourceKind?
}

nonisolated enum LaunchResolution: Equatable, Sendable {
    case waitingForFirstUnlock
    /// Must-exist open with the identity check, then attach.
    case openActive
    /// Finish an interrupted activation (plan 1.3).
    case rollForward
    /// Continue the recorded run at its phase.
    case resume
    /// A deterministic failure is on record: show it, no automatic retry.
    case showFailure
    /// Keep the populated store (`adoptedExisting`).
    case adoptExisting(legacyIgnored: Bool)
    /// Move the empty store aside (never delete it), then resolve again.
    case replaceEmptyFinal
    /// Start a run from this family.
    case migrate(MigrationStateRecord.SourceKind)
    /// No local source: the cloud probe decides (WP6), else an empty store.
    case probeCloud
    /// Fail closed with this code; nothing is moved or created.
    case fail(MigrationFailureCode)
}

nonisolated enum LaunchResolver {
    static func resolve(_ facts: LaunchFacts) -> LaunchResolution {
        switch facts.state {
        case .notReady:
            return .waitingForFirstUnlock
        case .unreadable:
            return .fail(.stateUnreadable)
        case .record(let record):
            switch record.state {
            case .active:
                return .openActive
            case .activating:
                return .rollForward
            case .failed:
                if record.failure?.kind == .deterministic { return .showFailure }
                return record.retired ? .probeCloud : .resume
            case .pending:
                return record.retired ? .probeCloud : .resume
            }
        case .missing:
            switch facts.finalStore {
            case .notReady:
                return .waitingForFirstUnlock
            case .transientlyUnreadable:
                return .fail(.io)
            case .unreadable:
                return .fail(.corrupt)
            case .populated:
                return .adoptExisting(legacyIgnored: facts.legacy != nil)
            case .empty:
                return .replaceEmptyFinal
            case .missing:
                if let legacy = facts.legacy { return .migrate(legacy) }
                return .probeCloud
            }
        }
    }
}
