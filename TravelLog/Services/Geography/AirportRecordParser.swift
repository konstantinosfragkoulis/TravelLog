//
//  AirportRecordParser.swift
//  TravelLog
//
//  `airports.json` read without `JSONDecoder`, about 3x faster, on the
//  first airport check after every launch, background relaunches included.
//  Only the flat records `scripts/build-airports-json.py` writes are read
//  here, value for value what `JSONDecoder` reads; any other byte (an
//  unknown or repeated key, a null, an escape other than \" \\ \/ \n \t,
//  invalid UTF-8, a number outside JSON's grammar) returns nil and the
//  caller decodes as before.
//

import Foundation

nonisolated extension AirportRecord {

    static func parseGeneratedList(_ data: Data) -> [AirportRecord]? {
        data.withUnsafeBytes { raw -> [AirportRecord]? in
            var parser = GeneratedListParser(bytes: raw.bindMemory(to: UInt8.self))
            return parser.records()
        }
    }

    private nonisolated struct GeneratedListParser {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0
        var scratch: [UInt8] = []

        init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        mutating func records() -> [AirportRecord]? {
            var records: [AirportRecord] = []
            records.reserveCapacity(bytes.count / 120)
            skipWhitespace()
            guard consume(UInt8(ascii: "[")) else { return nil }
            skipWhitespace()
            if consume(UInt8(ascii: "]")) { return finish(records) }
            while true {
                guard let record = record() else { return nil }
                records.append(record)
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { skipWhitespace(); continue }
                guard consume(UInt8(ascii: "]")) else { return nil }
                return finish(records)
            }
        }

        private mutating func finish(_ records: [AirportRecord]) -> [AirportRecord]? {
            skipWhitespace()
            return index == bytes.count ? records : nil
        }

        private mutating func record() -> AirportRecord? {
            guard consume(UInt8(ascii: "{")) else { return nil }
            var code: String?, lat: Double?, lon: Double?, name: String?, city: String?, iso: String?
            var svc: Bool?, size: String?, ring: Double?, isl: String?, islid: Int64?
            skipWhitespace()
            guard !consume(UInt8(ascii: "}")) else { return nil }
            while true {
                skipWhitespace()
                // Keys by their bytes: a key spelled any other way is the decoder's to read.
                guard consume(UInt8(ascii: "\"")) else { return nil }
                let keyStart = index
                while index < bytes.count, bytes[index] != UInt8(ascii: "\""), bytes[index] != UInt8(ascii: "\\") { index += 1 }
                guard consume(UInt8(ascii: "\"")) else { return nil }
                let key = UnsafeBufferPointer(rebasing: bytes[keyStart..<(index - 1)])
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { return nil }
                skipWhitespace()
                // A repeated key, a null or an unknown key is the decoder's to read.
                if key.elementsEqual("code".utf8) { guard code == nil, let value = string() else { return nil }; code = value }
                else if key.elementsEqual("lat".utf8) { guard lat == nil, let value = double() else { return nil }; lat = value }
                else if key.elementsEqual("lon".utf8) { guard lon == nil, let value = double() else { return nil }; lon = value }
                else if key.elementsEqual("name".utf8) { guard name == nil, let value = string() else { return nil }; name = value }
                else if key.elementsEqual("city".utf8) { guard city == nil, let value = string() else { return nil }; city = value }
                else if key.elementsEqual("iso".utf8) { guard iso == nil, let value = string() else { return nil }; iso = value }
                else if key.elementsEqual("svc".utf8) { guard svc == nil, let value = bool() else { return nil }; svc = value }
                else if key.elementsEqual("size".utf8) { guard size == nil, let value = string() else { return nil }; size = value }
                else if key.elementsEqual("ring".utf8) { guard ring == nil, let value = double() else { return nil }; ring = value }
                else if key.elementsEqual("isl".utf8) { guard isl == nil, let value = string() else { return nil }; isl = value }
                else if key.elementsEqual("islid".utf8) { guard islid == nil, let value = int64() else { return nil }; islid = value }
                else { return nil }
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { continue }
                guard consume(UInt8(ascii: "}")) else { return nil }
                break
            }
            guard let code, let lat, let lon else { return nil }
            return AirportRecord(
                code: code, lat: lat, lon: lon, name: name, city: city, iso: iso, svc: svc,
                size: size, ring: ring, isl: isl, islid: islid)
        }

        private mutating func skipWhitespace() {
            while index < bytes.count,
                  bytes[index] == 0x20 || bytes[index] == 0x0A || bytes[index] == 0x0D || bytes[index] == 0x09 {
                index += 1
            }
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        /// A string with no escape but \" \\ \/ \n \t, valid UTF-8, no control byte.
        private mutating func string() -> String? {
            guard consume(UInt8(ascii: "\"")) else { return nil }
            // Most strings hold no escape: read them in place.
            let start = index
            while index < bytes.count, bytes[index] >= 0x20, bytes[index] != UInt8(ascii: "\""),
                  bytes[index] != UInt8(ascii: "\\") { index += 1 }
            if index < bytes.count, bytes[index] == UInt8(ascii: "\"") {
                index += 1
                return String(validating: UnsafeBufferPointer(rebasing: bytes[start..<(index - 1)]), as: UTF8.self)
            }
            scratch.removeAll(keepingCapacity: true)
            scratch.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[start..<index]))
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    return String(validating: scratch, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    guard index < bytes.count else { return nil }
                    switch bytes[index] {
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): scratch.append(bytes[index])
                    case UInt8(ascii: "n"): scratch.append(0x0A)
                    case UInt8(ascii: "t"): scratch.append(0x09)
                    default: return nil
                    }
                    index += 1
                case ..<0x20:
                    return nil
                default:
                    scratch.append(byte)
                }
            }
            return nil
        }

        /// The bytes of a number in JSON's grammar: -?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?
        private mutating func numberBytes() -> Range<Int>? {
            let start = index
            func digits() -> Int {
                let first = index
                while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") { index += 1 }
                return index - first
            }
            _ = consume(UInt8(ascii: "-"))
            if consume(UInt8(ascii: "0")) {
                // A leading zero stands alone.
            } else if digits() == 0 {
                return nil
            }
            if consume(UInt8(ascii: ".")), digits() == 0 { return nil }
            if consume(UInt8(ascii: "e")) || consume(UInt8(ascii: "E")) {
                if !consume(UInt8(ascii: "+")) { _ = consume(UInt8(ascii: "-")) }
                if digits() == 0 { return nil }
            }
            return start..<index
        }

        /// Swift's `Double(_:)` (C locale, correctly rounded), as the decoder reads it.
        private mutating func double() -> Double? {
            guard let range = numberBytes(), range.count < 64,
                  let value = Double(String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)),
                  value.isFinite
            else { return nil }
            return value
        }

        /// Digits only: an integer a fraction or exponent would make the decoder's question.
        private mutating func int64() -> Int64? {
            guard let range = numberBytes() else { return nil }
            return Int64(String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self))
        }

        private mutating func bool() -> Bool? {
            if matches("true") { return true }
            if matches("false") { return false }
            return nil
        }

        private mutating func matches(_ word: StaticString) -> Bool {
            let count = word.utf8CodeUnitCount
            guard bytes.count - index >= count,
                  memcmp(bytes.baseAddress! + index, word.utf8Start, count) == 0 else { return false }
            index += count
            return true
        }
    }
}
