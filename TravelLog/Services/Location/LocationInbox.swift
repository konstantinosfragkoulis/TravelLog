//
//  LocationInbox.swift
//  TravelLog
//
//  Durable holding area for location callbacks that arrive while the store is
//  not active yet (the one-time move from the SwiftData store, plan 1.8).
//  `Application Support/LegacyMigration/inbox/locations.ndjson` holds one JSON
//  line per callback batch, appended and fsynced before the callback returns;
//  `cursor.json` holds the byte offset of the first line not yet recorded.
//  `LocationIntake` drains it in order once the store is active and moves the
//  cursor only past a record the recorder committed or rejected.
//

import Foundation
import os

nonisolated final class LocationInbox: @unchecked Sendable {
    /// One callback batch as it arrived.
    struct Record: Codable, Equatable, Sendable {
        enum Payload: Codable, Equatable, Sendable {
            case locations([LiveLocationCandidate])
            case visit(VisitObservation)
        }

        var receivedAt: Date
        var payload: Payload
    }

    /// Where an entry sits, for `commit`.
    enum Position: Equatable, Sendable {
        /// A durable line ending at this byte offset.
        case file(end: UInt64)
        /// A record held in memory only (written before the first unlock or
        /// while the disk refused it); its index in the backlog's order.
        case memory(id: UInt64)
    }

    enum Content: Equatable, Sendable {
        case record(Record)
        /// A complete line that does not decode: it can never be recorded.
        case undecodable
    }

    struct Entry: Equatable, Sendable {
        var content: Content
        var position: Position
    }

    enum AppendResult: Equatable, Sendable {
        case durable
        /// Kept in memory only: lost if the process dies before a later
        /// append or `flushBacklog` writes it (same as today's app before the
        /// first unlock).
        case memoryOnly
    }

    /// A hosted test run keeps its own inbox beside its own store, so it
    /// never replays (and consumes) the simulator app's held callbacks.
    static let shared = LocationInbox(
        directory: LaunchCoordinator.isTestHost
            ? FileManager.default.temporaryDirectory
                .appending(path: "TravelLogTestHost", directoryHint: .isDirectory)
                .appending(path: "inbox", directoryHint: .isDirectory)
            : URL.applicationSupportDirectory
                .appending(path: "LegacyMigration", directoryHint: .isDirectory)
                .appending(path: "inbox", directoryHint: .isDirectory))

    let directory: URL
    var fileURL: URL { directory.appending(path: "locations.ndjson") }
    var cursorURL: URL { directory.appending(path: "cursor.json") }

    private let lock = NSLock()
    /// Records not yet on disk, oldest first; always after every durable line.
    private var backlog: [(id: UInt64, record: Record)] = []
    private var nextBacklogID: UInt64 = 0
    /// The cursor as last read or written; nil until loaded.
    private var cursor: UInt64?
    private let logger = Logger(subsystem: "com.travellog.app", category: "LocationInbox")

    #if DEBUG
    /// Test seam: thrown instead of writing (the disk or protection refused).
    var appendFaultForTesting: (@Sendable () -> Error?)?
    /// Test seam: called after a line is written and before it is fsynced.
    var afterWriteBeforeSyncForTesting: (@Sendable () throws -> Void)?
    #endif

    init(directory: URL) {
        self.directory = directory
    }

    // MARK: Append

    /// Appends one record durably (write, then `F_FULLFSYNC`) after any
    /// records still held in memory. When the file cannot be written (before
    /// the first unlock, a full disk) the record joins the memory backlog.
    @discardableResult
    func append(_ record: Record) -> AppendResult {
        lock.withLock {
            if !backlog.isEmpty, !flushBacklogLocked() {
                keepInMemory(record)
                return .memoryOnly
            }
            do {
                try writeLines([record])
                return .durable
            } catch {
                logger.error("Inbox append failed (\(Self.describe(error), privacy: .public)); keeping the record in memory.")
                keepInMemory(record)
                return .memoryOnly
            }
        }
    }

    /// Writes the memory backlog to the file. True when nothing is left in
    /// memory.
    @discardableResult
    func flushBacklog() -> Bool {
        lock.withLock { flushBacklogLocked() }
    }

    var backlogCount: Int { lock.withLock { backlog.count } }

    private func keepInMemory(_ record: Record) {
        backlog.append((nextBacklogID, record))
        nextBacklogID &+= 1
    }

    private func flushBacklogLocked() -> Bool {
        guard !backlog.isEmpty else { return true }
        do {
            try writeLines(backlog.map(\.record))
            backlog.removeAll()
            return true
        } catch {
            return false
        }
    }

    private func writeLines(_ records: [Record]) throws {
        #if DEBUG
        if let fault = appendFaultForTesting?() { throw fault }
        #endif
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for record in records {
            data.append(try encoder.encode(record))
            data.append(0x0A)
        }
        try prepareDirectory()
        try loadCursorIfNeeded()
        let path = fileURL.path(percentEncoded: false)
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        // A crash between a write and its fsync can leave a torn last line:
        // cut it before appending, so the next line starts on its own.
        var end = try Self.fileSize(fd)
        let complete = try Self.completeLength(fd: fd, size: end)
        if complete < end {
            guard ftruncate(fd, off_t(complete)) == 0 else { throw POSIXError.current }
            end = complete
        }
        guard lseek(fd, off_t(end), SEEK_SET) >= 0 else { throw POSIXError.current }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let error = POSIXError.current
                    // Leave no partial record behind.
                    _ = ftruncate(fd, off_t(end))
                    throw error
                }
                offset += written
            }
        }
        #if DEBUG
        try afterWriteBeforeSyncForTesting?()
        #endif
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else {
            let error = POSIXError.current
            _ = ftruncate(fd, off_t(end))
            throw error
        }
    }

    private func prepareDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path(percentEncoded: false)) {
            try fm.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
    }

    // MARK: Read and commit

    /// The first entry not yet committed: durable lines first, then the
    /// memory backlog. Nil when everything was committed. A torn last line
    /// (no newline) is not an entry.
    func next() throws -> Entry? {
        try lock.withLock {
            if let line = try nextLineLocked() {
                return line
            }
            if let first = backlog.first {
                return Entry(content: .record(first.record), position: .memory(id: first.id))
            }
            return nil
        }
    }

    /// Marks `entry` recorded (committed or rejected): the cursor moves past
    /// a durable line (written atomically before this returns); a memory
    /// record leaves the backlog.
    func commit(_ entry: Entry) throws {
        try lock.withLock {
            switch entry.position {
            case .file(let end):
                try writeCursor(end)
            case .memory(let id):
                backlog.removeAll { $0.id == id }
            }
        }
    }

    /// Empties the file and resets the cursor once every entry was
    /// committed; false (nothing changed) while any entry remains. The file
    /// is truncated before the cursor is reset: a crash in between leaves a
    /// cursor past the end, which loading treats as 0.
    @discardableResult
    func resetIfDrained() throws -> Bool {
        try lock.withLock {
            guard backlog.isEmpty, try nextLineLocked() == nil else { return false }
            let path = fileURL.path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path) else {
                if cursor != 0 { try writeCursor(0) }
                return true
            }
            let fd = open(path, O_WRONLY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError.current }
            defer { close(fd) }
            guard ftruncate(fd, 0) == 0 else { throw POSIXError.current }
            _ = fcntl(fd, F_FULLFSYNC)
            try writeCursor(0)
            return true
        }
    }

    /// True when no entry waits (durable or in memory).
    /// A read failure is not emptiness.
    var isEmpty: Bool {
        do { return try next() == nil } catch { return false }
    }

    private func nextLineLocked() throws -> Entry? {
        try loadCursorIfNeeded()
        let start = cursor ?? 0
        let path = fileURL.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard start < size else { return nil }
        try handle.seek(toOffset: start)
        let tail = try handle.read(upToCount: Int(size - start)) ?? Data()
        guard let newline = tail.firstIndex(of: 0x0A) else { return nil }
        let line = tail[tail.startIndex..<newline]
        let end = start + UInt64(tail.distance(from: tail.startIndex, to: newline) + 1)
        if let record = try? JSONDecoder().decode(Record.self, from: Data(line)) {
            return Entry(content: .record(record), position: .file(end: end))
        }
        return Entry(content: .undecodable, position: .file(end: end))
    }

    // MARK: Cursor

    private struct CursorFile: Codable {
        var offset: UInt64
    }

    /// Loads the cursor once per process; a cursor past the file's end (a
    /// crash between the reset's truncate and its cursor write) becomes 0.
    private func loadCursorIfNeeded() throws {
        guard cursor == nil else { return }
        let fm = FileManager.default
        var offset: UInt64 = 0
        if fm.fileExists(atPath: cursorURL.path(percentEncoded: false)) {
            let data = try Data(contentsOf: cursorURL)
            if let decoded = try? JSONDecoder().decode(CursorFile.self, from: data) {
                offset = decoded.offset
            } else {
                // An unreadable cursor replays from the start: the recorders
                // absorb redelivery, a skipped record would be lost.
                logger.error("Inbox cursor unreadable; replaying from the start.")
            }
        }
        let size = (try? fm.attributesOfItem(atPath: fileURL.path(percentEncoded: false))[.size] as? NSNumber)?
            .uint64Value ?? 0
        if offset > size {
            // Persisted before use: a cursor left past the end would later
            // point into the middle of a newer line.
            try writeCursor(0)
        } else {
            cursor = offset
        }
    }

    private func writeCursor(_ offset: UInt64) throws {
        try prepareDirectory()
        let data = try JSONEncoder().encode(CursorFile(offset: offset))
        try DurableFile.write(data, to: cursorURL)
        cursor = offset
    }

    // MARK: Helpers

    private static func fileSize(_ fd: Int32) throws -> UInt64 {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError.current }
        return UInt64(info.st_size)
    }

    /// The length of the file up to and including its last newline.
    private static func completeLength(fd: Int32, size: UInt64) throws -> UInt64 {
        guard size > 0 else { return 0 }
        var position = size
        var buffer = [UInt8](repeating: 0, count: 4096)
        while position > 0 {
            let chunk = UInt64(min(UInt64(buffer.count), position))
            position -= chunk
            let read = pread(fd, &buffer, Int(chunk), off_t(position))
            guard read == Int(chunk) else { throw POSIXError.current }
            if let index = buffer[0..<Int(chunk)].lastIndex(of: 0x0A) {
                return position + UInt64(index) + 1
            }
        }
        return 0
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}

nonisolated extension POSIXError {
    /// The calling thread's `errno` as an error.
    static var current: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
