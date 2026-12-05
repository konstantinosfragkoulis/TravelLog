//
//  CollectionsStartOrderTests.swift
//  TravelLogTests
//
//  `CollectionsAggregator.startOrder` sorts indices by (start, UUID bytes)
//  and must equal the stable sort of (start, uuidString) pairs it replaced,
//  ties and twins included.
//

import Foundation
import Testing
@testable import TravelLog

struct CollectionsStartOrderTests {

    /// The order before: rows sorted by (start, uuidString), stably.
    private static func reference(starts: [Date], ids: [UUID]) -> [Int] {
        starts.indices.map { (index: $0, start: starts[$0], id: ids[$0].uuidString) }
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.id < $1.id
            }
            .map(\.index)
    }

    /// A deterministic generator so failures reproduce.
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func uuid(_ generator: inout SplitMix) -> UUID {
        let a = generator.next(), b = generator.next()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * i))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * i))
        }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    @Test("UUID byte order is uuidString order, pair by pair")
    func uuidKeyOrder() {
        var generator = SplitMix(state: 7)
        var ids = (0..<400).map { _ in Self.uuid(&generator) }
        // Nibble edges: 9 against A, 0 against F, the bytes either side of a dash.
        ids += ["00000000-0000-0000-0000-000000000000", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
                "9FFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", "A0000000-0000-0000-0000-000000000000",
                "00000009-A000-0000-0000-000000000000", "0000000A-0000-0000-0000-000000000000",
                "00000000-0000-0000-0009-FFFFFFFFFFFF", "00000000-0000-0000-000A-000000000000"]
            .compactMap(UUID.init(uuidString:))
        for a in ids {
            for b in ids {
                let byString = a.uuidString < b.uuidString
                let byKey = CollectionsAggregator.uuidOrderKey(a) < CollectionsAggregator.uuidOrderKey(b)
                #expect(byString == byKey, "\(a) \(b)")
            }
        }
    }

    @Test("start order equals the stable (start, uuidString) sort: ties, twins, empty and one row")
    func matchesReference() {
        var generator = SplitMix(state: 42)
        #expect(CollectionsAggregator.startOrder(starts: [], ids: []) == [])
        let one = Self.uuid(&generator)
        #expect(CollectionsAggregator.startOrder(starts: [Date(timeIntervalSince1970: 0)], ids: [one]) == [0])
        for round in 0..<200 {
            let count = Int(generator.next() % 120)
            // Few distinct starts and a small UUID pool: many equal starts,
            // equal (start, id) twins whose input order must survive.
            let startPool = 1 + Int(generator.next() % 6)
            let pool = (0..<(1 + Int(generator.next() % 8))).map { _ in Self.uuid(&generator) }
            var starts: [Date] = []
            var ids: [UUID] = []
            for _ in 0..<count {
                starts.append(Date(timeIntervalSince1970: 1_700_000_000 + Double(generator.next() % UInt64(startPool)) * 3_600))
                ids.append(round.isMultiple(of: 2) ? pool[Int(generator.next() % UInt64(pool.count))]
                                                    : Self.uuid(&generator))
            }
            #expect(CollectionsAggregator.startOrder(starts: starts, ids: ids)
                == Self.reference(starts: starts, ids: ids))
        }
    }
}
