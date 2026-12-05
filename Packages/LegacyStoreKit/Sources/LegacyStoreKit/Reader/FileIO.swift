//
//  FileIO.swift
//  LegacyStoreKit
//
//  File writes that report failures as retryable `LegacyStoreError.io`, and
//  the final rename that publishes an output only when it is complete.
//

import Foundation

enum FileIO {
    static func ioError(_ error: any Error) -> LegacyStoreError {
        if let error = error as? LegacyStoreError { return error }
        let ns = error as NSError
        return .io(domain: ns.domain, code: ns.code)
    }

    static func createDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch { throw ioError(error) }
    }

    static func createFile(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw LegacyStoreError.io(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError)
        }
        do { return try FileHandle(forWritingTo: url) } catch { throw ioError(error) }
    }

    static func append(_ data: Data, to handle: FileHandle) throws {
        do { try handle.write(contentsOf: data) } catch { throw ioError(error) }
    }

    static func write(_ data: Data, to url: URL) throws {
        do { try data.write(to: url) } catch { throw ioError(error) }
    }

    /// Flushes `source` (a file or a directory of files) and renames it to
    /// `destination`, which must not exist.
    static func moveIntoPlace(_ source: URL, at destination: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            let children = (try? fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
            for child in children { try synchronize(child) }
        } else {
            try synchronize(source)
        }
        guard !fileManager.fileExists(atPath: destination.path) else { throw LegacyStoreError.destinationExists }
        do { try fileManager.moveItem(at: source, to: destination) } catch { throw ioError(error) }
    }

    private static func synchronize(_ url: URL) throws {
        do {
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch { throw ioError(error) }
    }
}
