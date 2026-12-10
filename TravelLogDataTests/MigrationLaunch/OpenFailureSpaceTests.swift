//
//  OpenFailureSpaceTests.swift
//  TravelLogDataTests
//
//  An updated store that fails to open on a nearly full device shows the
//  space screen: SQLite reports a full volume as an I/O error.
//

import Testing
@testable import TravelLog

@Suite("Open failure on a full device")
struct OpenFailureSpaceTests {

    @Test("an I/O failure with little free space reads as a full device")
    func lowSpaceIOIsDiskSpace() {
        let low = LaunchCoordinator.lowSpaceBytes - 1
        #expect(LaunchCoordinator.openFailureCode(.io, freeBytes: low) == .diskSpace)
        #expect(LaunchCoordinator.openFailureCode(.io, freeBytes: 0) == .diskSpace)
    }

    @Test("enough space, an unknown amount or another code keeps the code")
    func otherFailuresKeepTheirCode() {
        #expect(LaunchCoordinator.openFailureCode(.io, freeBytes: LaunchCoordinator.lowSpaceBytes) == .io)
        #expect(LaunchCoordinator.openFailureCode(.io, freeBytes: nil) == .io)
        #expect(LaunchCoordinator.openFailureCode(.busy, freeBytes: 0) == .busy)
        #expect(LaunchCoordinator.openFailureCode(.full, freeBytes: 0) == .full)
    }
}
