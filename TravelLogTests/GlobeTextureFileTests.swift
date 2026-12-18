//
//  GlobeTextureFileTests.swift
//  TravelLogTests
//
//  The globe textures ship each mip level LZFSE-compressed behind the KTX 1
//  header (`.ktxz`, scripts/globe/pack_ktx.py). Pins that the container and
//  a plain KTX file give the same level bytes, that a level whose stream does
//  not decode to its exact size is refused, that sizes which do not match a
//  level's dimensions are rejected, and that both bundled files parse.
//

import Compression
import Foundation
import Metal
import Testing
@testable import TravelLog

struct GlobeTextureFileTests {

    /// ASTC 8x8, 16 x 8: levels of 2, 1, 1, 1 and 1 blocks of 16 bytes.
    private static let width = 16, height = 8, levelCount = 5

    private static func levelPayloads() -> [Data] {
        (0..<levelCount).map { level in
            let blocks = level == 0 ? 2 : 1
            return Data((0..<(blocks * 16)).map { UInt8((level * 37 + $0) & 0xFF) })
        }
    }

    private static func header(
        width: UInt32 = UInt32(width), height: UInt32 = UInt32(height), levels: UInt32 = UInt32(levelCount)
    ) -> Data {
        var d = Data([0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A])
        for word: UInt32 in [0x0403_0201, 0, 1, 0, 0x93B7, 0x1908, width, height, 0, 0, 1, levels, 0] {
            withUnsafeBytes(of: word.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    private static func u32(_ value: Int, into d: inout Data) {
        withUnsafeBytes(of: UInt32(value).littleEndian) { d.append(contentsOf: $0) }
    }

    private static func plain() -> Data {
        var d = header()
        for payload in levelPayloads() {
            u32(payload.count, into: &d)
            d.append(payload)
        }
        return d
    }

    private static func lzfse(_ payload: Data) -> Data {
        var out = [UInt8](repeating: 0, count: payload.count + 1_024)
        let count = payload.withUnsafeBytes { raw in
            compression_encode_buffer(&out, out.count, raw.bindMemory(to: UInt8.self).baseAddress!,
                                      payload.count, nil, COMPRESSION_LZFSE)
        }
        return Data(out.prefix(count))
    }

    private static func container(_ streams: [Data]? = nil, sizes: [Int]? = nil) -> Data {
        var d = Data("TLGZ".utf8)
        u32(1, into: &d)
        d.append(header())
        let payloads = levelPayloads()
        for (index, payload) in payloads.enumerated() {
            let stream = streams?[index] ?? lzfse(payload)
            u32(sizes?[index] ?? payload.count, into: &d)
            u32(stream.count, into: &d)
            d.append(stream)
        }
        return d
    }

    private static func bytes(_ file: GlobeTextureFile, _ level: Int) -> Data? {
        var result: Data?
        let ok = file.withLevelBytes(level) { result = Data(bytes: $0, count: file.levelSizes[level]) }
        return ok ? result : nil
    }

    @Test("the compressed container and a plain KTX give the same levels")
    func containerMatchesPlain() throws {
        let plain = try #require(GlobeTextureFile(data: Self.plain()))
        let packed = try #require(GlobeTextureFile(data: Self.container()))
        #expect(!plain.isCompressed && packed.isCompressed)
        #expect(packed.pixelFormat == .astc_8x8_ldr && packed.width == 16 && packed.height == 8)
        #expect(packed.levelSizes == plain.levelSizes)
        for level in 0..<Self.levelCount {
            #expect(Self.bytes(packed, level) == Self.levelPayloads()[level])
            #expect(Self.bytes(plain, level) == Self.levelPayloads()[level])
        }
    }

    @Test("a stream that decodes short or long is refused")
    func wrongStreamLengthIsRefused() throws {
        var streams = Self.levelPayloads().map(Self.lzfse)
        streams[0] = Self.lzfse(Self.levelPayloads()[0].prefix(16))
        streams[1] = Self.lzfse(Self.levelPayloads()[1] + Data([1]))
        let file = try #require(GlobeTextureFile(data: Self.container(streams)))
        #expect(Self.bytes(file, 0) == nil)
        #expect(Self.bytes(file, 1) == nil)
        #expect(Self.bytes(file, 2) == Self.levelPayloads()[2])
    }

    @Test("a decoded size that does not match the level, an unknown version or a truncation is rejected")
    func malformedContainersAreRejected() {
        #expect(GlobeTextureFile(data: Self.container(sizes: [32, 16, 16, 16, 32])) == nil)
        var version = Self.container()
        version[4] = 2
        #expect(GlobeTextureFile(data: version) == nil)
        let whole = Self.container()
        for length in 0..<whole.count {
            #expect(GlobeTextureFile(data: whole.prefix(length)) == nil, "length \(length)")
        }
        #expect(GlobeTextureFile(data: whole + Data([0])) == nil, "trailing byte")
    }

    @Test("bytes after a level's stream, inside its declared length, are refused")
    func bytesAfterAStreamAreRefused() throws {
        var streams = Self.levelPayloads().map(Self.lzfse)
        streams[2] += Data([0])
        let file = try #require(GlobeTextureFile(data: Self.container(streams)))
        #expect(Self.bytes(file, 2) == nil)
        #expect(Self.bytes(file, 1) == Self.levelPayloads()[1])
    }

    @Test("a plain file with a byte past its last level is rejected")
    func plainTrailingByteIsRejected() {
        #expect(GlobeTextureFile(data: Self.plain()) != nil)
        #expect(GlobeTextureFile(data: Self.plain() + Data([0])) == nil)
    }

    @Test("a level that would decode past the size cap is rejected before any buffer is made")
    func oversizedLevelIsRejected() {
        // ASTC 4x4 at 16384 square: 256 MiB in its first level.
        var header = Self.header(width: 16_384, height: 16_384, levels: 1)
        header.replaceSubrange(28..<32, with: withUnsafeBytes(of: UInt32(0x93B0).littleEndian) { Data($0) })
        var d = Data("TLGZ".utf8)
        Self.u32(1, into: &d)
        d.append(header)
        Self.u32(16_384 / 4 * 16_384 / 4 * 16, into: &d)
        Self.u32(1, into: &d)
        d.append(0)
        #expect(GlobeTextureFile(data: d) == nil)
    }

    @Test("a header past the largest texture or with more levels than its chain is rejected before any size is computed")
    func oversizedHeadersAreRejected() {
        func file(_ header: Data) -> Data {
            var d = Data("TLGZ".utf8)
            Self.u32(1, into: &d)
            return d + header + Data(repeating: 0, count: 64)
        }
        #expect(GlobeTextureFile(data: file(Self.header(width: .max, height: .max))) == nil)
        #expect(GlobeTextureFile(data: file(Self.header(width: 131_072, height: 131_064))) == nil)
        #expect(GlobeTextureFile(data: file(Self.header(width: 1, height: 1, levels: 2))) == nil)
        #expect(GlobeTextureFile(data: file(Self.header(width: 16, height: 8, levels: 6))) == nil)
    }

    @Test("both bundled textures parse as compressed 8192 x 4096 chains, and every level decodes")
    func bundledTexturesParse() throws {
        for appearance in [GlobeTextureFile.Appearance.day, .night] {
            let file = try #require(GlobeTextureFile.bundled(appearance))
            #expect(file.isCompressed)
            #expect(file.width == 8192 && file.height == 4096 && file.levels.count == 14)
            for level in 0..<14 { #expect(Self.bytes(file, level) != nil, "level \(level)") }
        }
    }
}
