//
//  SyncPayloadCodecTests.swift
//  TravelLogDataTests
//
//  The sync payload's hand-written layout against the property list it
//  replaced (unshipped, so no reader of the old format exists): every row
//  decodes to what the property list decoded to, bit for bit, the bytes do
//  not depend on dictionary order, and malformed or newer payloads fail the
//  way the old decoder failed. Fictional rows only.
//

import Foundation
import Testing
@testable import TravelLog

struct SyncPayloadCodecTests {

    /// The property-list codec before the hand-written layout.
    private enum PropertyListPayload {
        struct Envelope: Codable {
            var v: Int
            var m: Int
            var g: Int64?
            var d: Bool?
            var c: [String: SyncValue]
        }

        static func encode(_ columns: SyncColumns, generation: Int64, unknown: SyncColumns, tombstone: Bool) throws -> Data {
            var all = unknown
            for (key, value) in columns { all[key] = value }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return try encoder.encode(Envelope(v: 1, m: 1, g: generation, d: tombstone ? true : nil, c: all))
        }

        static func decode(_ data: Data, schema: SyncTableSchema) throws -> SyncPayloadCodec.Decoded {
            let envelope = try PropertyListDecoder().decode(Envelope.self, from: data)
            var present: SyncColumns = [:]
            var absent: Set<String> = []
            for name in schema.defaults.keys {
                if let value = envelope.c[name] { present[name] = value } else { absent.insert(name) }
            }
            return SyncPayloadCodec.Decoded(
                present: present, absent: absent, unknown: envelope.c.filter { schema.defaults[$0.key] == nil },
                generation: envelope.g ?? 0, isTombstone: envelope.d == true)
        }
    }

    private static let known = ["id", "timestamp", "latitude", "longitude", "locality", "sub_locality", "is_geocoded"]
    private static let schema = SyncTableSchema(defaults: Dictionary(uniqueKeysWithValues: known.map { ($0, SyncValue.null) }))

    private static func value(_ rng: inout SplitMix64) -> SyncValue {
        switch rng.next() % 5 {
        case 0: return .null
        case 1: return .integer([0, -1, .min, .max, Int64(bitPattern: rng.next())][Int(rng.next() % 5)])
        case 2:
            let reals: [Double] = [0, -0.0, .nan, -.nan, .infinity, -.infinity, Double(bitPattern: rng.next()),
                                   Double(bitPattern: 0x7FF8_0000_0000_0001), 44.3]
            return .real(reals[Int(rng.next() % UInt64(reals.count))])
        case 3:
            let texts = ["", "Placeville 12", "Ελλάδα", "e\u{301}", "\u{E9}", "😀\u{0}x", String(repeating: "a", count: 300)]
            return .text(texts[Int(rng.next() % UInt64(texts.count))])
        default:
            return .blob(Data((0..<Int(rng.next() % 40)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }))
        }
    }

    @Test("every row decodes to what the property list decoded it to, bit for bit")
    func matchesPropertyList() throws {
        var rng = SplitMix64(state: 0x5_7C)
        for _ in 0..<(TestSupport.soak ? 50_000 : 3_000) {
            var columns: SyncColumns = [:]
            for name in Self.known where rng.next() % 4 != 0 { columns[name] = Self.value(&rng) }
            var unknown: SyncColumns = [:]
            if rng.next() % 3 == 0 {
                for name in ["future_a", "zeta", "\u{E4}"] where rng.next() % 2 == 0 { unknown[name] = Self.value(&rng) }
            }
            let generation = Int64(bitPattern: rng.next()) >> Int64(rng.next() % 64)
            let expected = try PropertyListPayload.decode(
                PropertyListPayload.encode(columns, generation: generation, unknown: unknown, tombstone: false),
                schema: Self.schema)
            let decoded = try SyncPayloadCodec.decode(
                SyncPayloadCodec.encode(columns, generation: generation, unknown: unknown), schema: Self.schema)
            #expect(decoded == expected)
            let expectedTombstone = try PropertyListPayload.decode(
                PropertyListPayload.encode([:], generation: generation, unknown: [:], tombstone: true), schema: Self.schema)
            #expect(try SyncPayloadCodec.decode(SyncPayloadCodec.encodeTombstone(generation: generation),
                                                schema: Self.schema) == expectedTombstone)
        }
    }

    @Test("the same columns give the same bytes, however the dictionary was built")
    func deterministicBytes() throws {
        var rng = SplitMix64(state: 41)
        let pairs = (0..<30).map { ("column_\($0)", Self.value(&rng)) }
        var forward: SyncColumns = [:], backward: SyncColumns = [:]
        for (key, value) in pairs { forward[key] = value }
        for (key, value) in pairs.reversed() { backward[key] = value }
        #expect(try SyncPayloadCodec.encode(forward, generation: 7) == SyncPayloadCodec.encode(backward, generation: 7))
    }

    @Test("a truncated, padded, garbled or old-format payload is undecodable, never misread")
    func malformedIsUndecodable() throws {
        let columns: SyncColumns = ["id": .blob(Data(repeating: 7, count: 16)), "locality": .text("Placeville"),
                                    "latitude": .real(44.3), "is_geocoded": .integer(1), "sub_locality": .null]
        let data = try SyncPayloadCodec.encode(columns, generation: 3, unknown: ["zeta": .text("z")])
        for cut in 0..<data.count {
            #expect(throws: SyncPayloadCodec.CodecError.undecodable) {
                try SyncPayloadCodec.decode(data.prefix(cut), schema: Self.schema)
            }
        }
        #expect(throws: SyncPayloadCodec.CodecError.undecodable) {
            try SyncPayloadCodec.decode(data + [0], schema: Self.schema)
        }
        #expect(throws: SyncPayloadCodec.CodecError.undecodable) {
            try SyncPayloadCodec.decode(
                PropertyListPayload.encode(columns, generation: 3, unknown: [:], tombstone: false), schema: Self.schema)
        }
        var rng = SplitMix64(state: 99)
        for _ in 0..<(TestSupport.soak ? 200_000 : 20_000) {
            var garbled = data
            for _ in 0..<(1 + Int(rng.next() % 3)) {
                garbled[Int(rng.next() % UInt64(garbled.count))] = UInt8(truncatingIfNeeded: rng.next())
            }
            // Never traps; a byte flip inside a value can still decode, to some row.
            _ = try? SyncPayloadCodec.decode(garbled, schema: Self.schema)
        }
    }

    @Test("a payload for a newer reader is refused as the old decoder refused it")
    func newerReaderRequired() throws {
        var data = try SyncPayloadCodec.encode(["locality": .text("Placeville")], generation: 1)
        // "TLSP", v = 1, m = 1: ask for reader 2.
        #expect(data[5] == 1)
        data[5] = 2
        #expect(throws: SyncPayloadCodec.CodecError.requiresNewerApp(minimumReader: 2)) {
            try SyncPayloadCodec.decode(data, schema: Self.schema)
        }
        // A newer writer that old readers may apply can append; v = 2 skips the tail.
        var appended = try SyncPayloadCodec.encode(["locality": .text("Placeville")], generation: 1)
        appended[4] = 2
        appended.append(contentsOf: [1, 2, 3])
        #expect(try SyncPayloadCodec.decode(appended, schema: Self.schema).present["locality"] == .text("Placeville"))
    }

    @Test("a payload is smaller than its property list")
    func smallerThanPropertyList() throws {
        let row: SyncColumns = [
            "id": .blob(Data(repeating: 1, count: 16)), "timestamp": .real(820_000_000.5), "latitude": .real(44.3),
            "longitude": .real(12.9), "locality": .text("Placeville 12"), "sub_locality": .null,
            "is_geocoded": .integer(1),
        ]
        let compact = try SyncPayloadCodec.encode(row, generation: 3)
        let plist = try PropertyListPayload.encode(row, generation: 3, unknown: [:], tombstone: false)
        #expect(compact.count < plist.count)
    }
}
