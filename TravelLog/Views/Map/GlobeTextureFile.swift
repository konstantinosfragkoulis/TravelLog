//
//  GlobeTextureFile.swift
//  TravelLog
//
//  The globe's Earth textures: one KTX (version 1) file per appearance,
//  ASTC 8x8 with the full mip chain from 8192 x 4096 down to 1 x 1, built by
//  scripts/globe/build.sh. A view loads only the levels it needs: the chain
//  from 4096 for a whole Earth, from 8192 once zoomed in, so the 8K level
//  is resident only while it is on screen.
//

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
    /// Each mip level's byte range in `data`, largest first.
    let levels: [Range<Int>]

    /// The bundled file, memory-mapped: only the levels a view uploads are
    /// ever read from disk.
    static func bundled(_ appearance: Appearance, bundle: Bundle = .main) -> GlobeTextureFile? {
        guard let url = bundle.url(forResource: appearance.rawValue, withExtension: "ktx"),
              let data = try? Data(contentsOf: url, options: .alwaysMapped)
        else { return nil }
        return GlobeTextureFile(data: data)
    }

    /// Parses a little-endian KTX 1 file holding a 2D ASTC texture; nil for
    /// anything else.
    init?(data: Data) {
        let identifier: [UInt8] = [0xAB, 0x4B, 0x54, 0x58, 0x20, 0x31, 0x31, 0xBB, 0x0D, 0x0A, 0x1A, 0x0A]
        let headerSize = 64
        guard data.count >= headerSize, Array(data.prefix(12)) == identifier else { return nil }
        func word(_ offset: Int) -> Int {
            data.withUnsafeBytes { raw in
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
        }
        guard word(12) == 0x0403_0201 else { return nil }
        let internalFormat = word(28)
        guard let format = Self.astcFormats[internalFormat] else { return nil }
        let width = word(36), height = word(40)
        let depth = word(44), arrayElements = word(48), faces = word(52)
        let levelCount = max(word(56), 1)
        let keyValueBytes = word(60)
        guard width > 0, height > 0, depth == 0, arrayElements == 0, faces == 1 else { return nil }

        var levels: [Range<Int>] = []
        var offset = headerSize + keyValueBytes
        for level in 0..<levelCount {
            guard offset + 4 <= data.count else { return nil }
            let size = word(offset)
            let levelWidth = max(width >> level, 1), levelHeight = max(height >> level, 1)
            let expected = ((levelWidth + format.block.0 - 1) / format.block.0)
                * ((levelHeight + format.block.1 - 1) / format.block.1) * 16
            let start = offset + 4
            guard size == expected, start + size <= data.count else { return nil }
            levels.append(start..<(start + size))
            offset = start + ((size + 3) & ~3)
        }
        self.data = data
        self.pixelFormat = format.pixelFormat
        self.blockWidth = format.block.0
        self.blockHeight = format.block.1
        self.width = width
        self.height = height
        self.levels = levels
    }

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
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for level in baseLevel..<levels.count {
                let levelWidth = max(width >> level, 1), levelHeight = max(height >> level, 1)
                let blocksAcross = (levelWidth + blockWidth - 1) / blockWidth
                texture.replace(
                    region: MTLRegionMake2D(0, 0, levelWidth, levelHeight),
                    mipmapLevel: level - baseLevel,
                    withBytes: base + levels[level].lowerBound,
                    bytesPerRow: blocksAcross * 16
                )
            }
        }
        return texture
    }
}
