//
//  ManifestReader.swift
//  LegacyStoreKit
//
//  Reads back what ManifestWriter and the evidence reader wrote.
//

import Foundation

/// Streams one entity's manifest rows in file order (ascending `_pk`).
public final class LegacyManifestRowReader {
    private let handle: FileHandle
    private let fileName: String
    private var buffer = Data()
    private var position = 0
    private var atEnd = false
    private var line = 0
    private let decoder = JSONDecoder()
    private static let chunkSize = 1 << 20

    init(url: URL) throws(LegacyStoreError) {
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw FileIO.ioError(error) }
        fileName = url.lastPathComponent
    }

    deinit { try? handle.close() }

    /// The next row, or nil at the end of the file.
    public func next() throws(LegacyStoreError) -> LegacyManifestRow? {
        while true {
            if let newline = buffer[position...].firstIndex(of: 0x0A) {
                let lineData = buffer[position..<newline]
                position = newline + 1
                line += 1
                if lineData.isEmpty { continue }
                return try decode(Data(lineData))
            }
            if atEnd {
                guard position < buffer.endIndex else { return nil }
                line += 1
                let rest = Data(buffer[position...])
                position = buffer.endIndex
                return try decode(rest)
            }
            // Drop consumed bytes before refilling; Data indices restart at 0.
            buffer = Data(buffer[position...])
            position = buffer.startIndex
            let chunk: Data?
            do { chunk = try handle.read(upToCount: Self.chunkSize) } catch { throw FileIO.ioError(error) }
            if let chunk, !chunk.isEmpty { buffer.append(chunk) } else { atEnd = true }
        }
    }

    private func decode(_ data: Data) throws(LegacyStoreError) -> LegacyManifestRow {
        do {
            let row = try decoder.decode(ManifestRowLine.self, from: data)
            return LegacyManifestRow(pk: row.pk, values: row.values)
        } catch {
            throw .malformedManifest(file: fileName, line: line)
        }
    }
}

enum ManifestReader {
    static func summary(in directory: URL) throws(LegacyStoreError) -> LegacyManifestSummary {
        let url = directory.appendingPathComponent(LegacyManifestSummary.fileName)
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw FileIO.ioError(error) }
        do {
            return try JSONDecoder().decode(LegacyManifestSummary.self, from: data)
        } catch {
            throw .malformedManifest(file: LegacyManifestSummary.fileName, line: 0)
        }
    }

    static func evidence(at url: URL) throws(LegacyStoreError) -> [LegacyMirrorEvidenceRecord] {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw FileIO.ioError(error) }
        let decoder = JSONDecoder()
        var records: [LegacyMirrorEvidenceRecord] = []
        var number = 0
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            number += 1
            do {
                records.append(try decoder.decode(LegacyMirrorEvidenceRecord.self, from: Data(line)))
            } catch {
                throw .malformedManifest(file: url.lastPathComponent, line: number)
            }
        }
        return records
    }
}
