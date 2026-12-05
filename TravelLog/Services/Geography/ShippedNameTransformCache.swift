//
//  ShippedNameTransformCache.swift
//  TravelLog
//

import Foundation
import os.log

/// A persistent memo of one ICU transform over names the app ships (the
/// bundled geocoder's island and region names), so a launch reads the
/// answers instead of building an ICU transliterator per name: thousands of
/// names cost seconds each launch (`IslandAreaTable.prepare()`).
///
/// Answers are keyed by the name's exact UTF-8 bytes (two canonically
/// equivalent spellings need not transform alike), so a name the file
/// lacks, whatever the data, is transformed as before and added. The whole
/// file belongs to one `environment` (the transform's format version, the
/// OS whose ICU answered, the app build, the source file): another reads as
/// empty and is rewritten. A transform that failed (`complete` false) is
/// never kept, as the in-memory memos retry it. The file lives in Caches
/// (the system may purge it: the next prepare rebuilds it), is written
/// atomically and carries a checksum; a missing, truncated or corrupt file
/// reads as empty.
///
/// Holds names from shipped data only, never the user's. Thread-safe (one
/// lock, never held while transforming); its owners use it off the main
/// thread.
nonisolated final class ShippedNameTransformCache: @unchecked Sendable {

    /// Bump when a cached transform's code changes.
    static let formatVersion = 1

    private static let logger = Logger(subsystem: "com.travellog.app", category: "ShippedNameTransformCache")
    private static let magic = Array("TLNC".utf8)

    private let fileURL: URL?
    private let environment: [UInt8]
    /// Guards `entries`, `dirty` and `misses`.
    private let lock = NSLock()
    private var entries: [[UInt8]: String] = [:]
    private var dirty = false
    private var missCount = 0

    /// Whether the file was read and matched the environment.
    let loadedFromDisk: Bool
    /// Names transformed because the file lacked them.
    var misses: Int {
        lock.lock()
        defer { lock.unlock() }
        return missCount
    }

    init(fileURL: URL?, environment: String) {
        self.fileURL = fileURL
        let environmentBytes = Array(environment.utf8)
        self.environment = environmentBytes
        if let fileURL, let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
           let parsed = Self.parse(data, environment: environmentBytes) {
            entries = parsed
            loadedFromDisk = true
        } else {
            loadedFromDisk = false
        }
    }

    /// `transform(name)`'s value, from the file when it holds the name.
    func value(_ name: String, transform: (String) -> (value: String, complete: Bool)) -> String {
        let key = Array(name.utf8)
        lock.lock()
        if let cached = entries[key] {
            lock.unlock()
            return cached
        }
        missCount += 1
        lock.unlock()
        let answer = transform(name)
        if answer.complete {
            lock.lock()
            entries[key] = answer.value
            dirty = true
            lock.unlock()
        }
        return answer.value
    }

    /// Writes the file when a name was added (or it did not match).
    func saveIfNeeded() {
        lock.lock()
        let snapshot = dirty ? entries : nil
        dirty = false
        lock.unlock()
        guard let snapshot, let fileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.serialize(snapshot, environment: environment).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to write \(fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Location and environment

    /// `Caches/ShippedNameTransforms/<name>.bin`.
    static func defaultURL(_ name: String) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ShippedNameTransforms", isDirectory: true)
            .appendingPathComponent("\(name).bin")
    }

    /// What every answer in a file depends on: the format version, the OS
    /// (its ICU data), the app's version, build and executable (the
    /// transform's code), and the source file's size and date.
    static func environment(transform: String, source: URL?) -> String {
        func stamp(_ url: URL?) -> String {
            guard let url, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return "-"
            }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(size)@\(date)"
        }
        let info = Bundle.main.infoDictionary ?? [:]
        return [
            "\(transform) v\(formatVersion)",
            ProcessInfo.processInfo.operatingSystemVersionString,
            info["CFBundleShortVersionString"] as? String ?? "-",
            info["CFBundleVersion"] as? String ?? "-",
            stamp(Bundle.main.executableURL),
            stamp(source),
        ].joined(separator: "|")
    }

    // MARK: - File format

    // "TLNC", u32 environment length, environment, u32 count, then per entry
    // u32 key length, key bytes, u32 value length, value bytes; last, the
    // FNV-1a 64 of everything before it. Little-endian.

    static func serialize(_ entries: [[UInt8]: String], environment: [UInt8]) -> Data {
        var bytes: [UInt8] = magic
        func u32(_ value: Int) {
            withUnsafeBytes(of: UInt32(value).littleEndian) { bytes.append(contentsOf: $0) }
        }
        u32(environment.count)
        bytes.append(contentsOf: environment)
        u32(entries.count)
        for (key, value) in entries {
            let valueBytes = Array(value.utf8)
            u32(key.count)
            bytes.append(contentsOf: key)
            u32(valueBytes.count)
            bytes.append(contentsOf: valueBytes)
        }
        withUnsafeBytes(of: fnv1a(bytes[...]).littleEndian) { bytes.append(contentsOf: $0) }
        return Data(bytes)
    }

    static func parse(_ data: Data, environment: [UInt8]) -> [[UInt8]: String]? {
        let bytes = [UInt8](data)
        guard bytes.count >= magic.count + 16, bytes.starts(with: magic) else { return nil }
        let bodyEnd = bytes.count - 8
        let checksum = bytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: bodyEnd, as: UInt64.self)) }
        guard checksum == fnv1a(bytes[..<bodyEnd]) else { return nil }
        var offset = magic.count
        func u32() -> Int? {
            guard offset + 4 <= bodyEnd else { return nil }
            let value = bytes.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            offset += 4
            return Int(value)
        }
        func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count <= bodyEnd - offset else { return nil }
            defer { offset += count }
            return bytes[offset..<(offset + count)]
        }
        guard let environmentCount = u32(), let stored = take(environmentCount),
              stored.elementsEqual(environment), let count = u32() else { return nil }
        var entries: [[UInt8]: String] = [:]
        entries.reserveCapacity(min(count, bodyEnd / 8))
        for _ in 0..<count {
            guard let keyCount = u32(), let key = take(keyCount), let valueCount = u32(),
                  let value = take(valueCount), let text = String(validating: value, as: UTF8.self)
            else { return nil }
            entries[Array(key)] = text
        }
        return offset == bodyEnd ? entries : nil
    }

    private static func fnv1a(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return hash
    }
}
