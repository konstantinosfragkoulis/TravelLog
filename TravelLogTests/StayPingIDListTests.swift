//
//  StayPingIDListTests.swift
//  TravelLogTests
//
//  `Stay.uuidList`, the byte-level read behind `Stay.pingIDs`, against the
//  `split` + `UUID(uuidString:)` read it replaces: canonical ids in either
//  case, empty pieces, braces, spaces, short and long pieces, stray bytes and
//  non-ASCII text, including a comma that a combining mark joins to the next
//  character.
//

import Foundation
import Testing
@testable import TravelLog

struct StayPingIDListTests {

    private static func splitRead(_ text: String) -> [UUID] {
        text.split(separator: ",").compactMap { UUID(uuidString: String($0)) }
    }

    @Test("odd id strings read exactly as split + UUID(uuidString:) reads them")
    func matchesSplitRead() {
        var rng = SplitMix64(state: 0x9_1D5)
        func next(_ bound: Int) -> Int { Int(rng.next() % UInt64(bound)) }
        func uuidString() -> String {
            withUnsafeBytes(of: (rng.next(), rng.next())) { UUID(uuid: $0.load(as: uuid_t.self)) }.uuidString
        }
        let junk = ["", ",", ",,", " ", "{", "}", "x", "\u{301}", "é", ",\u{301}", "\u{600}", "-", "g", "G", "0",
                    "😀", "\r\n", "\n"]
        var read = 0
        for _ in 0..<(TestSupport.soak ? 300_000 : 20_000) {
            var parts: [String] = []
            for _ in 0..<next(6) {
                var id = uuidString()
                switch next(10) {
                case 0: id = id.lowercased()
                case 1: id.insert(contentsOf: junk[next(junk.count)], at: id.index(id.startIndex, offsetBy: next(37)))
                case 2: id = String(id.dropLast())
                case 3: id = "{" + id + "}"
                case 4:
                    var characters = Array(id)
                    characters[next(36)] = Character(["-", "g", " ", "0", "é"][next(5)])
                    id = String(characters)
                default: break
                }
                parts.append(id)
            }
            var text = parts.joined(separator: next(8) == 0 ? junk[next(junk.count)] + "," : ",")
            if next(10) == 0 { text += "," }
            if next(10) == 0 { text = "," + text }
            let expected = Self.splitRead(text)
            #expect(Stay.uuidList(text) == expected, "\(text.debugDescription)")
            read += expected.count
        }
        #expect(read > 10_000)
    }

    @Test("a comma inside a larger character does not split, as split does not")
    func joinedCommaIsNoSeparator() {
        let a = "00000000-0000-0000-0000-00000000000A", b = "00000000-0000-0000-0000-00000000000B"
        for text in [a + ",\u{301}" + b, a + ",\u{301}," + b, "\u{600}," + a, a + "," + b, a.lowercased() + ",," + b, ""] {
            #expect(Stay.uuidList(text) == Self.splitRead(text), "\(text.debugDescription)")
        }
        #expect(Stay.uuidList(a + ",\u{301}" + b).isEmpty)
    }

    @Test("the getter returns the ids the setter wrote")
    func getterRoundTrips() {
        var rng = SplitMix64(state: 77)
        let ids = (0..<500).map { _ in withUnsafeBytes(of: (rng.next(), rng.next())) { UUID(uuid: $0.load(as: uuid_t.self)) } }
        let stay = Stay(
            startTime: Date(timeIntervalSinceReferenceDate: 0), endTime: Date(timeIntervalSinceReferenceDate: 3_600),
            centroidLatitude: 40, centroidLongitude: 20, h3IndexRes6: "H", pingCount: ids.count,
            distanceFromHomeKm: 0, pingIDs: ids)
        #expect(stay.pingIDs == ids)
        stay.pingIDs = []
        #expect(stay.pingIDs.isEmpty)
    }
}
