//
//  GlobeTextureFile.swift
//  TravelLog
//
//  The globe's Earth textures: one file per appearance, ASTC 8x8 with the
//  full mip chain from 8192 x 4096 down to 1 x 1, built by
//  scripts/globe/build.sh. The bundle ships each level compressed on its own
//  (`.ktxz`, see scripts/globe/pack_ktx.py); a plain KTX 1 file reads too.
//  A view loads only the levels it needs: the chain from 4096 for a whole
//  Earth, from 8192 once zoomed in, so the 8K level is decoded and resident
//  only while it is on screen.
//

import Compression
import Foundation
import Metal

nonisolated struct GlobeTextureFile: Sendable {
    enum Appearance: String, Sendable {
        case day = "globe-day"
        case night = "globe-night"
    }

    let data: Data
    let pixelFormat: MTLPixelFormat
    let blockWidth: Int
    let blockHeight: Int
    let width: Int
    let height: Int
    /// Each mip level's bytes in `data`, largest first: the ASTC blocks, or
    /// their LZFSE stream when `isCompressed`.
    let levels: [Range<Int>]
    /// Each level's ASTC byte count (its decoded size).
    let levelSizes: [Int]
    let isCompressed: Bool

    /// The bundled file, memory-mapped: only the levels a view uploads are
    /// ever read from disk.
    static func bundled(_ appearance: Appearance, bundle: Bundle = .main) -> GlobeTextureFile? {
        guard let url = bundle.url(forResource: appearance.rawValue, withExtension: "ktxz"),
              let data = try? Data(contentsOf: url, options: .alwaysMapped)
        else { return nil }
        return GlobeTextureFile(data: data)
    }

    /// Parses a little-endian KTX 1 file holding a 2D ASTC texture, or the
    /// same levels in the compressed container ("TLGZ", version 1, the KTX
    /// header, then per level its decoded size, its encoded size and its
    /// LZFSE stream); nil for anything else. Every size is checked against
    /// the level's dimensions and the file's bounds.
    init?(data: Data) {
        let identifier: [UInt8] = [0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
        let headerSize = 64
        let compressed = data.count >= 8 && Array(data.prefix(4)) == Array("TLGZ".utf8)
        let base = compressed ? 8 : 0
        guard data.count >= base + headerSize,
              Array(data[data.startIndex + base ..< data.startIndex + base + 12]) == identifier
        else { return nil }
        func word(_ offset: Int) -> Int {
            data.withUnsafeBytes { raw in
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
        }
        if compressed { guard word(4) == 1 else { return nil } }
        guard word(base + 12) == 0x0403_0201 else { return nil }
        let internalFormat = word(base + 28)
        guard let format = Self.astcFormats[internalFormat] else { return nil }
        let width = word(base + 36), height = word(base + 40)
        let depth = word(base + 44), arrayElements = word(base + 48), faces = word(base + 52)
        let levelCount = max(word(base + 56), 1)
        let keyValueBytes = word(base + 60)
        // Metal's largest 2D texture is 16384 wide; a full chain has
        // log2(largest side) + 1 levels. Anything past that is corrupt, and
        // the caps keep every size below fit an Int with room to spare.
        let maxLevels = Int.bitWidth - max(width, height).leadingZeroBitCount
        guard width > 0, height > 0, width <= Self.maxDimension, height <= Self.maxDimension,
              depth == 0, arrayElements == 0, faces == 1, levelCount <= maxLevels,
              keyValueBytes <= data.count, !compressed || keyValueBytes == 0 else { return nil }

        var levels: [Range<Int>] = []
        var sizes: [Int] = []
        var offset = base + headerSize + keyValueBytes
        for level in 0..<levelCount {
            let levelWidth = max(width >> level, 1), levelHeight = max(height >> level, 1)
            let expected = ((levelWidth + format.block.0 - 1) / format.block.0)
                * ((levelHeight + format.block.1 - 1) / format.block.1) * 16
            guard expected <= Self.maxLevelBytes else { return nil }
            if compressed {
                guard offset + 8 <= data.count else { return nil }
                let size = word(offset), encoded = word(offset + 4)
                let start = offset + 8
                guard size == expected, encoded > 0, start + encoded <= data.count else { return nil }
                levels.append(start..<(start + encoded))
                offset = start + encoded
            } else {
                guard offset + 4 <= data.count else { return nil }
                let size = word(offset)
                let start = offset + 4
                guard size == expected, start + size <= data.count else { return nil }
                levels.append(start..<(start + size))
                offset = start + ((size + 3) & ~3)
            }
            sizes.append(expected)
        }
        // The file ends with its last level.
        guard offset == data.count else { return nil }
        self.data = data
        self.pixelFormat = format.pixelFormat
        self.blockWidth = format.block.0
        self.blockHeight = format.block.1
        self.width = width
        self.height = height
        self.levels = levels
        self.levelSizes = sizes
        self.isCompressed = compressed
    }

    /// Calls `body` with level `level`'s ASTC blocks: in place for a plain
    /// file, else decoded into a buffer freed after the call. False when the
    /// stream does not decode to exactly the level's size.
    func withLevelBytes(_ level: Int, _ body: (UnsafeRawPointer) -> Void) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let source = base + levels[level].lowerBound
            guard isCompressed else {
                body(source)
                return true
            }
            let size = levelSizes[level]
            // One spare byte: a stream longer than the level fills it and fails.
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: size + 1, alignment: 16)
            defer { buffer.deallocate() }
            let stream = UnsafeRawBufferPointer(start: source, count: levels[level].count)
            guard stream.count >= 4, stream.suffix(4).elementsEqual(Self.lzfseEndOfStream) else { return false }
            let decoded = compression_decode_buffer(
                buffer.assumingMemoryBound(to: UInt8.self), size + 1,
                source.assumingMemoryBound(to: UInt8.self), stream.count,
                nil, COMPRESSION_LZFSE)
            guard decoded == size else { return false }
            body(UnsafeRawPointer(buffer))
            return true
        }
    }

    /// LZFSE's end-of-stream block: every level's stream ends with it.
    /// The decoder stops at the first one and ignores what follows, so a
    /// stream with bytes after it is refused here.
    private static let lzfseEndOfStream: [UInt8] = Array("bvx$".utf8)

    /// The largest width or height a file may declare.
    static let maxDimension = 16_384
    /// The most bytes one level may decode to (the bundled 8K level is 8 MiB).
    static let maxLevelBytes = 64 << 20

    /// The GL internal formats TextureConverter writes for LDR ASTC.
    private static let astcFormats: [Int: (pixelFormat: MTLPixelFormat, block: (Int, Int))] = [
        0x93B0: (.astc_4x4_ldr, (4, 4)),
        0x93B2: (.astc_5x5_ldr, (5, 5)),
        0x93B4: (.astc_6x6_ldr, (6, 6)),
        0x93B7: (.astc_8x8_ldr, (8, 8)),
    ]

    /// The level whose width is at most `maxWidth` (the smallest level if none is).
    func level(forMaxWidth maxWidth: Int) -> Int {
        var level = 0
        while level + 1 < levels.count, max(width >> level, 1) > maxWidth { level += 1 }
        return level
    }

    /// A texture of the chain from `baseLevel` down, or nil when the device
    /// can't sample ASTC.
    func makeTexture(device: any MTLDevice, baseLevel: Int) -> (any MTLTexture)? {
        guard device.supportsFamily(.apple2), baseLevel < levels.count else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(width >> baseLevel, 1),
            height: max(height >> baseLevel, 1),
            mipmapped: levels.count - baseLevel > 1
        )
        descriptor.mipmapLevelCount = levels.count - baseLevel
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        for level in baseLevel..<levels.count {
            let levelWidth = max(width >> level, 1), levelHeight = max(height >> level, 1)
            let blocksAcross = (levelWidth + blockWidth - 1) / blockWidth
            let uploaded = withLevelBytes(level) { bytes in
                texture.replace(
                    region: MTLRegionMake2D(0, 0, levelWidth, levelHeight),
                    mipmapLevel: level - baseLevel,
                    withBytes: bytes,
                    bytesPerRow: blocksAcross * 16
                )
            }
            // A level that does not decode leaves no half-filled texture.
            guard uploaded else { return nil }
        }
        return texture
    }
}
