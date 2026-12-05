//
//  MigrationFaults.swift
//  TravelLog
//
//  Named fault points in the migration run (plan section 3). Tests arm a
//  point with an error to throw, or with a simulated crash: the run stops at
//  once and writes nothing more, as if the process died there. A new
//  coordinator over the same directories must then converge. Release builds
//  carry the call sites but can never arm a point.
//

import Foundation

nonisolated enum MigrationFaultPoint: String, CaseIterable, Sendable {
    case preflightAfterStats
    case copyAfterWAL
    case copyBeforeHashCheck
    case copyBeforeRename
    case preManifestAfterEvidence
    case preManifestAfterManifest
    case migrateCopyAfterCopy
    case migrateCopyAfterMigration
    case postManifestAfterManifest
    case buildAfterBuild
    case importAfterImport
    case importBeforeClose
    case verifyAfterVerify
    case activateAfterReceipt
    case activateAfterClose
    case activateAfterActivatingState
    case activateAfterAside
    case activateAfterRename
    case activateAfterActiveState
    case adoptAfterAttach
    case replaceAfterMove
    case rehydrateAfterClose
    case rehydrateAfterActivatingState
    /// Each attempt to open the swapped-in store.
    case rehydrateReopen
    /// Before a rehydration's empty store record is put back.
    case rehydrateRestoreState
}

/// Thrown by an armed crash point: the run must stop without recording it.
nonisolated struct MigrationSimulatedCrash: Error, Equatable {
    let point: MigrationFaultPoint
}

nonisolated final class MigrationFaults: @unchecked Sendable {
    enum Action: Sendable {
        case crash
        case fail(any Error & Sendable)
        /// Runs `body` at the point (tests change files there); its throw
        /// is the point's failure.
        case call(@Sendable () throws -> Void)
    }

    private let lock = NSLock()
    private var armed: [MigrationFaultPoint: [Action]] = [:]
    private var hits: [MigrationFaultPoint: Int] = [:]

    init() {}

    /// Throws the next action armed at `point`, if any.
    func hit(_ point: MigrationFaultPoint) throws {
        #if DEBUG
        let action: Action? = lock.withLock {
            hits[point, default: 0] += 1
            guard var queue = armed[point], !queue.isEmpty else { return nil }
            let first = queue.removeFirst()
            armed[point] = queue
            return first
        }
        switch action {
        case .crash: throw MigrationSimulatedCrash(point: point)
        case .fail(let error): throw error
        case .call(let body): try body()
        case nil: return
        }
        #endif
    }

    #if DEBUG
    /// Arms `action` for the next `times` hits of `point`.
    func arm(_ point: MigrationFaultPoint, _ action: Action, times: Int = 1) {
        lock.withLock { armed[point, default: []].append(contentsOf: Array(repeating: action, count: times)) }
    }

    func hitCount(_ point: MigrationFaultPoint) -> Int {
        lock.withLock { hits[point, default: 0] }
    }

    func disarmAll() {
        lock.withLock { armed.removeAll() }
    }
    #endif
}
