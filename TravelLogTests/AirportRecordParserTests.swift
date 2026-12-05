//
//  AirportRecordParserTests.swift
//  TravelLogTests
//
//  `AirportRecord.parseGeneratedList` reads `airports.json` without
//  `JSONDecoder`. It must read the shipped file value for value as the
//  decoder does, and return nil (so the caller decodes) for anything the
//  generator never writes. Besides the shipped file, fictional records only.
//

import Foundation
import Testing
@testable import TravelLog

@MainActor
struct AirportRecordParserTests {

    /// Every field, bit for bit.
    private static func fields(_ record: AirportRecord) -> String {
        [record.code, "\(record.lat.bitPattern)", "\(record.lon.bitPattern)", record.name ?? "-", record.city ?? "-",
         record.iso ?? "-", "\(String(describing: record.svc))", record.size ?? "-",
         record.ring.map { "\($0.bitPattern)" } ?? "-", record.isl ?? "-", "\(String(describing: record.islid))"]
            .joined(separator: "\u{1}")
    }

    private static func decoded(_ data: Data) -> [String]? {
        (try? JSONDecoder().decode([AirportRecord].self, from: data))?.map(fields)
    }

    @Test("the shipped airports.json reads as the decoder reads it")
    func shippedFile() throws {
        let url = try #require(Bundle.main.url(forResource: "airports", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let fast = try #require(AirportRecord.parseGeneratedList(data))
        #expect(fast.count > 1_000)
        #expect(fast.map(Self.fields) == Self.decoded(data))
    }

    @Test("a record the generator could write reads as the decoder reads it; anything else falls back")
    func edgeRecords() {
        let readable = [
            #"[]"#,
            #" [ { "code" : "Q\"R\\S\/T\nU\tV" , "lat" : -0.0 , "lon" : 1e2 , "svc" : false } ] "#,
            #"[{"code":"QFA","lat":1.5E+3,"lon":-2e-3,"ring":1500,"islid":-7}]"#,
            #"[{"code":"QFB","lat":0.12345678901234567890123,"lon":-0,"islid":0,"isl":"Νήσος","name":"Ελλάδα 😀"}]"#,
            #"[{"code":"Qé","lat":1.5,"lon":-2}]"#,
            #"[{"code":"QFC","lat":45,"lon":90,"name":"","city":"Placeville","iso":"FD","svc":true,"size":"S"}]"#,
        ]
        for text in readable {
            let data = Data(text.utf8)
            #expect(AirportRecord.parseGeneratedList(data)?.map(Self.fields) == Self.decoded(data), "\(text)")
            #expect(AirportRecord.parseGeneratedList(data) != nil, "\(text)")
        }
        let fallsBack = [
            #"[{"code":"QFA","lat":1.5,"lon":-2,"extra":1}]"#, #"[{"code":"QFA","lat":1.5,"lon":-2,"name":null}]"#,
            #"[{"code":"Q\"# + #"u00e9","lat":1.5,"lon":-2}]"#, #"[{"code":"QFA","lat":01.5,"lon":-2}]"#,
            #"[{"code":"QFA","lat":+1.5,"lon":-2}]"#, #"[{"code":"QFA","lat":1.,"lon":-2}]"#,
            #"[{"code":"QFA","lat":.5,"lon":-2}]"#, #"[{"code":"QFA","lat":1e999,"lon":-2}]"#,
            #"[{"code":"QFA","lat":1.5}]"#, #"[{"code":"QFA","lat":1.5,"lon":-2,"islid":1.5}]"#,
            #"[{"code":"QFA","lat":1.5,"lon":-2,"islid":9223372036854775808}]"#,
            #"[{"code":"QFA","lat":1.5,"lon":-2,"code":"QFB"}]"#, #"[{"code":"QFA","lat":1.5,"lon":-2},]"#,
            #"[{"code":"QFA","lat":1.5,"lon":-2}] x"#, #"[{"code":"QFA","lat":"1.5","lon":-2}]"#,
            #"[{"code":"QFA","lat":1.5,"lon":-2,"svc":1}]"#, #"[{}]"#, #"{"code":"QFA"}"#, "",
        ]
        for text in fallsBack {
            #expect(AirportRecord.parseGeneratedList(Data(text.utf8)) == nil, "\(text)")
        }
        var invalid = Data(#"[{"code":"Q"#.utf8)
        invalid.append(0xFF)
        invalid.append(contentsOf: #"","lat":1,"lon":2}]"#.utf8)
        #expect(AirportRecord.parseGeneratedList(invalid) == nil)
    }

    @Test("numbers read to the decoder's bits")
    func numbers() {
        var rng = SplitMix64(state: 0xA1_C0)
        var records: [String] = []
        for index in 0..<(TestSupport.soak ? 200_000 : 5_000) {
            let digits = (0..<(1 + Int(rng.next() % 20))).map { _ in String(rng.next() % 10) }.joined()
            let whole = String(rng.next() % 400)
            let sign = rng.next() % 2 == 0 ? "" : "-"
            var number = "\(sign)\(whole).\(digits)"
            if rng.next() % 5 == 0 { number += "e\(Int(rng.next() % 40) - 20)" }
            let lon = String(Double(bitPattern: rng.next() & 0x3FFF_FFFF_FFFF_FFFF))
            records.append(#"{"code":"Q\#(index)","lat":\#(number),"lon":\#(lon),"ring":\#(rng.next() % 3000)}"#)
        }
        let data = Data("[\(records.joined(separator: ","))]".utf8)
        let fast = AirportRecord.parseGeneratedList(data)
        #expect(fast != nil)
        #expect(fast?.map(Self.fields) == Self.decoded(data))
    }
}
