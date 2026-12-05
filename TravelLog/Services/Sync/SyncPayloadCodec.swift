//
//  SyncPayloadCodec.swift
//  TravelLog
//
//  A record's columns as one versioned, keyed blob for the `payload` field
//  (CloudKit `encryptedValues`: encrypted in iCloud; end to end only with
//  Advanced Data Protection on). Keys are column names, so adding a column
//  needs no CloudKit schema deploy: an older reader keeps the unknown key
//  aside and writes it back; a newer reader treats a missing key as absent
//  (keep what it has), which is distinct from an explicit null.
//
//  Layout (all integers little-endian; a varint is LEB128):
//    "TLSP"  magic
//    varint  v: format version of the writer
//    varint  m: the oldest reader version that may apply the payload
//    UInt8   flags: bit 0 = tombstone
//    Int64   g: the row's delete/recreate generation
//    varint  column count, then per column, keys in ascending byte order:
//      varint key length, key UTF-8,
//      UInt8 tag: 0 null | 1 integer (Int64) | 2 real (UInt64 bit pattern)
//                 | 3 text (varint length, UTF-8) | 4 blob (varint length, bytes)
//  A later format that old readers may still apply (m stays 1) can only add
//  bytes after the last column; this reader skips them when v is newer.
//  Hand-written rather than a property list: about 8x faster to write and to
//  read, 40% smaller, and the same columns always give the same bytes.
//

import Foundation

nonisolated enum SyncPayloadCodec {

    /// The format this build writes.
    static let formatVersion = 1
    /// The newest `minimumReader` this build can apply. A payload that asks
    /// for more is read-only here.
    static let readerVersion = 1

    enum CodecError: Error, Equatable {
        case undecodable
        /// Written by a build whose format this one cannot read; leave the
        /// record untouched for an updated app rather than misapply it.
        case requiresNewerApp(minimumReader: Int)
    }

    struct Decoded: Equatable, Sendable {
        /// Known columns the payload carries (explicit nulls included).
        var present: SyncColumns
        /// Known columns the payload does not carry (an older writer's row).
        var absent: Set<String>
        /// Payload keys the table does not have (a newer build's columns).
        var unknown: SyncColumns
        var generation: Int64
        var isTombstone = false

        /// Full row values: what the payload says, and for absent columns
        /// what this device already has, else the column default.
        func columns(over local: SyncColumns?, schema: SyncTableSchema) -> SyncColumns {
            var result = present
            for name in absent {
                result[name] = local?[name] ?? schema.defaults[name] ?? .null
            }
            return result
        }
    }

    static func encode(_ columns: SyncColumns, generation: Int64 = 0, unknown: SyncColumns = [:]) throws -> Data {
        var all = unknown
        for (key, value) in columns { all[key] = value }
        return write(generation: generation, tombstone: false, columns: all)
    }

    /// A tombstone payload: generation `generation` of the row is deleted.
    static func encodeTombstone(generation: Int64) throws -> Data {
        write(generation: generation, tombstone: true, columns: [:])
    }

    static func decode(_ data: Data, schema: SyncTableSchema) throws -> Decoded {
        let payload = try read(data)
        var present: SyncColumns = [:]
        var absent: Set<String> = []
        for name in schema.defaults.keys {
            if let value = payload.columns[name] { present[name] = value } else { absent.insert(name) }
        }
        let unknown = payload.columns.filter { schema.defaults[$0.key] == nil }
        return Decoded(
            present: present, absent: absent, unknown: unknown,
            generation: payload.generation, isTombstone: payload.isTombstone)
    }

    /// Whether `data` is a tombstone payload carrying no column values, read
    /// from its header alone (also for a payload that needs a newer app).
    static func isTombstone(_ data: Data) -> Bool {
        (try? data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> Bool in
            var reader = Reader(bytes: bytes)
            guard try reader.take(magic.count).elementsEqual(magic) else { return false }
            _ = try reader.varint()
            _ = try reader.varint()
            guard try reader.byte() == 1 else { return false }
            _ = try reader.load(Int64.self)
            return try reader.length() == 0
        }) ?? false
    }

    /// Unknown entries for the metadata side table; nil when there are none.
    static func encodeExtras(_ unknown: SyncColumns) throws -> Data? {
        guard !unknown.isEmpty else { return nil }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(unknown)
    }

    static func decodeExtras(_ data: Data?) -> SyncColumns {
        guard let data else { return [:] }
        return (try? PropertyListDecoder().decode(SyncColumns.self, from: data)) ?? [:]
    }

    // MARK: - Layout

    private static let magic: [UInt8] = Array("TLSP".utf8)

    private enum Tag: UInt8 { case null = 0, integer, real, text, blob }

    private static func write(generation: Int64, tombstone: Bool, columns: SyncColumns) -> Data {
        var out: [UInt8] = magic
        out.reserveCapacity(64 + columns.count * 24)
        appendVarint(UInt64(formatVersion), to: &out)
        appendVarint(1, to: &out)
        out.append(tombstone ? 1 : 0)
        withUnsafeBytes(of: generation.littleEndian) { out.append(contentsOf: $0) }
        appendVarint(UInt64(columns.count), to: &out)
        // Byte order of the keys, so the same columns always give the same bytes.
        for (key, value) in columns.map({ (Array($0.key.utf8), $0.value) }).sorted(by: { $0.0.lexicographicallyPrecedes($1.0) }) {
            appendVarint(UInt64(key.count), to: &out)
            out.append(contentsOf: key)
            switch value {
            case .null:
                out.append(Tag.null.rawValue)
            case .integer(let integer):
                out.append(Tag.integer.rawValue)
                withUnsafeBytes(of: integer.littleEndian) { out.append(contentsOf: $0) }
            case .real(let real):
                out.append(Tag.real.rawValue)
                withUnsafeBytes(of: real.bitPattern.littleEndian) { out.append(contentsOf: $0) }
            case .text(let text):
                out.append(Tag.text.rawValue)
                appendVarint(UInt64(text.utf8.count), to: &out)
                out.append(contentsOf: text.utf8)
            case .blob(let blob):
                out.append(Tag.blob.rawValue)
                appendVarint(UInt64(blob.count), to: &out)
                out.append(contentsOf: blob)
            }
        }
        return Data(out)
    }

    private static func appendVarint(_ value: UInt64, to out: inout [UInt8]) {
        var value = value
        while value >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: value) | 0x80)
            value >>= 7
        }
        out.append(UInt8(value))
    }

    private struct Payload {
        var generation: Int64
        var isTombstone: Bool
        var columns: SyncColumns
    }

    /// Reads a payload; anything malformed or truncated is `.undecodable`, a
    /// payload for newer readers `.requiresNewerApp`.
    private static func read(_ data: Data) throws -> Payload {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> Payload in
            var reader = Reader(bytes: bytes)
            guard try reader.take(magic.count).elementsEqual(magic) else { throw CodecError.undecodable }
            let writerVersion = try reader.varint()
            let minimumReader = try reader.varint()
            guard minimumReader <= UInt64(readerVersion) else {
                throw CodecError.requiresNewerApp(minimumReader: Int(clamping: minimumReader))
            }
            let flags = try reader.byte()
            guard flags & ~1 == 0 else { throw CodecError.undecodable }
            let generation = Int64(littleEndian: try reader.load(Int64.self))
            let count = try reader.length()
            var columns = SyncColumns(minimumCapacity: min(count, bytes.count))
            for _ in 0..<count {
                let key = try reader.text()
                let value: SyncValue
                switch Tag(rawValue: try reader.byte()) {
                case .null: value = .null
                case .integer: value = .integer(Int64(littleEndian: try reader.load(Int64.self)))
                case .real: value = .real(Double(bitPattern: UInt64(littleEndian: try reader.load(UInt64.self))))
                case .text: value = .text(try reader.text())
                case .blob: value = .blob(Data(try reader.take(try reader.length())))
                case nil: throw CodecError.undecodable
                }
                guard columns.updateValue(value, forKey: key) == nil else { throw CodecError.undecodable }
            }
            // A newer writer may append what this reader can skip; this
            // version's own payloads end with their last column.
            guard reader.isAtEnd || writerVersion > UInt64(formatVersion) else { throw CodecError.undecodable }
            return Payload(generation: generation, isTombstone: flags == 1, columns: columns)
        }
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        var isAtEnd: Bool { offset == bytes.count }

        mutating func take(_ count: Int) throws -> UnsafeRawBufferPointer {
            guard count >= 0, count <= bytes.count - offset else { throw CodecError.undecodable }
            defer { offset += count }
            return UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)])
        }

        mutating func byte() throws -> UInt8 { try take(1)[0] }

        mutating func load<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            try take(MemoryLayout<T>.size).loadUnaligned(as: T.self)
        }

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                let byte = try byte()
                guard shift < 64, shift < 63 || byte <= 1 else { throw CodecError.undecodable }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
        }

        /// A varint that counts bytes or entries still to come.
        mutating func length() throws -> Int {
            let value = try varint()
            guard value <= UInt64(bytes.count - offset) else { throw CodecError.undecodable }
            return Int(value)
        }

        /// Length-prefixed UTF-8; invalid UTF-8 is malformed, not repaired.
        mutating func text() throws -> String {
            guard let text = String(validating: try take(try length()), as: UTF8.self) else {
                throw CodecError.undecodable
            }
            return text
        }
    }
}
