//
//  GlobeRenderer.swift
//  TravelLog
//
//  Draws the Stats globe (or its flat map) with Metal: the Earth texture
//  for the appearance at the level of detail the zoom needs, the visited
//  countries' fill and borders, the atmosphere and the background.
//  Platform-neutral (Metal, CoreGraphics), so the offscreen preview harness
//  in scripts/globe draws with this exact code.
//
//  Memory: the 4096 chain (about 5 MB as ASTC) for a whole Earth, the 8192
//  chain (about 20 MB) only while zoomed in, a 4096 x 2048 fill mask with
//  mips (about 11 MB) and a one-byte-per-pixel border texture the size of
//  the view. Everything goes with the renderer.
//

import CoreGraphics
import Foundation
import Metal
import simd

// MARK: - Appearance

/// The globe's colours, sRGB 0...1 (the shader blends in sRGB, as
/// CoreGraphics and the former MapKit overlay did).
nonisolated struct GlobeAppearance: Sendable, Equatable {
    var isDark: Bool
    /// The app accent as resolved for this appearance: fill at 50 %, border at 75 %.
    var accent: SIMD3<Float>
    var backgroundTop: SIMD3<Float>
    var backgroundBottom: SIMD3<Float>
    var atmosphere: SIMD3<Float>
    var outerGlow: Float
    var innerRim: Float
    var limbFloor: Float
    /// Every country's border and coast, drawn as lines over the textures' fills.
    var border: SIMD3<Float>

    static func standard(isDark: Bool, accent: SIMD3<Float>) -> GlobeAppearance {
        isDark
            ? GlobeAppearance(isDark: true, accent: accent,
                              backgroundTop: GlobePalette.rgb(GlobePalette.darkTop),
                              backgroundBottom: GlobePalette.rgb(GlobePalette.darkBottom),
                              atmosphere: GlobePalette.rgb(0x5A6372), outerGlow: 0.3, innerRim: 0.3, limbFloor: 0.78,
                              border: GlobePalette.rgb(0x4E5560))
            : GlobeAppearance(isDark: false, accent: accent,
                              backgroundTop: GlobePalette.rgb(GlobePalette.lightTop),
                              backgroundBottom: GlobePalette.rgb(GlobePalette.lightBottom),
                              atmosphere: GlobePalette.rgb(0xB4BCC8), outerGlow: 0.35, innerRim: 0.25, limbFloor: 0.88,
                              border: GlobePalette.rgb(0x9DA2A9))
    }
}

/// Neutral greys around the globe, so the accent of the visited countries
/// is the only colour on screen. The SwiftUI stand-in uses the same values.
nonisolated enum GlobePalette {
    static let darkTop: UInt32 = 0x17181C
    static let darkBottom: UInt32 = 0x050506
    static let lightTop: UInt32 = 0xF6F6F8
    static let lightBottom: UInt32 = 0xE4E6EA

    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float(hex >> 16 & 0xFF), Float(hex >> 8 & 0xFF), Float(hex & 0xFF)) / 255
    }
}

/// Mirrors `Uniforms` in GlobeShaders.swift.
nonisolated struct GlobeUniforms {
    var eyePosition: SIMD4<Float>
    var eyeRight: SIMD4<Float>
    var eyeUp: SIMD4<Float>
    var eyeForward: SIMD4<Float>
    var viewport: SIMD4<Float>
    var flatFrame: SIMD4<Float>
    var fill: SIMD4<Float>
    var stroke: SIMD4<Float>
    var atmosphere: SIMD4<Float>
    var shading: SIMD4<Float>
    var backgroundTop: SIMD4<Float>
    var backgroundBottom: SIMD4<Float>
    var textures: SIMD4<Float>
    var border: SIMD4<Float>
}

/// Mirrors `StrokeLayer` in GlobeShaders.swift: one line layer, written to
/// its own channel of the stroke target (red the visited borders, green
/// every country's).
nonisolated struct GlobeStrokeLayer {
    var channel: SIMD4<Float>
    var halfWidth: Float
    var minRingPixels: Float
    var unused = SIMD2<Float>.zero
}

/// Carries Metal objects across the hop back from a loading task; each is
/// handed over once and never used by the task again.
nonisolated struct GlobeHandoff<Value>: @unchecked Sendable {
    let value: Value
}

// MARK: - Pipelines

/// The compiled shaders, shared by every globe for the rest of the launch.
nonisolated final class GlobePipelines: @unchecked Sendable {
    static let colorFormat = MTLPixelFormat.bgra8Unorm
    static let strokeFormat = MTLPixelFormat.rg8Unorm

    let stroke: any MTLRenderPipelineState
    let globe: any MTLRenderPipelineState
    let sampler: any MTLSamplerState
    let emptyMask: any MTLTexture

    private init(stroke: any MTLRenderPipelineState, globe: any MTLRenderPipelineState,
                 sampler: any MTLSamplerState, emptyMask: any MTLTexture) {
        self.stroke = stroke
        self.globe = globe
        self.sampler = sampler
        self.emptyMask = emptyMask
    }

    static func make(device: any MTLDevice) async -> GlobePipelines? {
        guard let library = try? await device.makeLibrary(source: GlobeShaders.source, options: nil),
              let strokeVertex = library.makeFunction(name: "strokeVertex"),
              let strokeFragment = library.makeFunction(name: "strokeFragment"),
              let screenVertex = library.makeFunction(name: "screenVertex"),
              let globeFragment = library.makeFunction(name: "globeFragment")
        else { return nil }

        let strokeDescriptor = MTLRenderPipelineDescriptor()
        strokeDescriptor.vertexFunction = strokeVertex
        strokeDescriptor.fragmentFunction = strokeFragment
        let coverage = strokeDescriptor.colorAttachments[0]!
        coverage.pixelFormat = strokeFormat
        coverage.isBlendingEnabled = true
        coverage.rgbBlendOperation = .max
        coverage.alphaBlendOperation = .max
        coverage.sourceRGBBlendFactor = .one
        coverage.destinationRGBBlendFactor = .one
        coverage.sourceAlphaBlendFactor = .one
        coverage.destinationAlphaBlendFactor = .one

        let globeDescriptor = MTLRenderPipelineDescriptor()
        globeDescriptor.vertexFunction = screenVertex
        globeDescriptor.fragmentFunction = globeFragment
        globeDescriptor.colorAttachments[0].pixelFormat = colorFormat

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .linear
        samplerDescriptor.maxAnisotropy = 8
        samplerDescriptor.sAddressMode = .repeat
        samplerDescriptor.tAddressMode = .clampToEdge

        let maskDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        maskDescriptor.usage = .shaderRead
        guard let stroke = try? await device.makeRenderPipelineState(descriptor: strokeDescriptor),
              let globe = try? await device.makeRenderPipelineState(descriptor: globeDescriptor),
              let sampler = device.makeSamplerState(descriptor: samplerDescriptor),
              let emptyMask = device.makeTexture(descriptor: maskDescriptor)
        else { return nil }
        return GlobePipelines(stroke: stroke, globe: globe, sampler: sampler, emptyMask: emptyMask)
    }

    @MainActor private static var shared: Task<GlobePipelines?, Never>?

    /// Compiles once per launch; a failed compile is retried by the next globe.
    @MainActor
    static func shared(device: any MTLDevice) async -> GlobePipelines? {
        if let shared {
            if let pipelines = await shared.value { return pipelines }
            Self.shared = nil
        }
        let task = Task.detached(priority: .userInitiated) { await make(device: device) }
        shared = task
        return await task.value
    }
}

// MARK: - Renderer

final class GlobeRenderer {
    let device: any MTLDevice
    private let queue: any MTLCommandQueue

    var style: GlobeStyle = .globe
    var camera = GlobeCamera.initial
    var appearance: GlobeAppearance
    /// The drawable's pixels per point.
    var contentScale: Float = 3

    /// Called on the main actor when a texture arrives and the view should redraw.
    var onResourcesChange: (() -> Void)?

    private var pipelines: GlobePipelines?
    private var pipelineTask: Task<Void, Never>?

    private var files: [GlobeTextureFile.Appearance: GlobeTextureFile] = [:]
    private var earth: (texture: any MTLTexture, appearance: GlobeTextureFile.Appearance, width: Int)?
    private var earthTask: Task<Void, Never>?
    private var earthRequest: (appearance: GlobeTextureFile.Appearance, width: Int)?

    private var countries = GlobeCountries.empty
    private var mask: (any MTLTexture)?
    private var segments: (any MTLBuffer)?
    private var ringSizes: (any MTLBuffer)?
    private var segmentCount = 0
    private var countriesTask: Task<Void, Never>?
    private var baseBorders: GlobeBaseBorders.Buffers?
    private var baseBordersTask: Task<Void, Never>?

    private var strokeTexture: (any MTLTexture)?

    init?(device: (any MTLDevice)?, appearance: GlobeAppearance) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.appearance = appearance
        pipelineTask = Task { [weak self] in
            let pipelines = await GlobePipelines.shared(device: device)
            guard let self, !Task.isCancelled else { return }
            self.pipelines = pipelines
            self.onResourcesChange?()
        }
        baseBordersTask = Task { [weak self] in
            let borders = await GlobeBaseBorders.load(device: device)
            guard let self, !Task.isCancelled else { return }
            self.baseBorders = borders
            self.onResourcesChange?()
        }
    }

    deinit {
        pipelineTask?.cancel()
        earthTask?.cancel()
        countriesTask?.cancel()
        baseBordersTask?.cancel()
    }

    var commandQueue: any MTLCommandQueue { queue }

    /// True once a frame can show the Earth.
    var isReady: Bool { pipelines != nil && earth != nil }

    /// Resident texture bytes, for the memory report.
    var residentTextureBytes: Int {
        [earth?.texture, mask, strokeTexture].compactMap { $0?.allocatedSize }.reduce(0, +)
            + (segments?.allocatedSize ?? 0) + (ringSizes?.allocatedSize ?? 0)
    }

    /// The Earth level now resident, as its width (0 before the first load).
    var earthWidth: Int { earth?.width ?? 0 }

    // MARK: Resources

    /// The visited countries; rebuilt off the main thread when they change.
    func setCountries(_ next: GlobeCountries) {
        guard next != countries else { return }
        countries = next
        countriesTask?.cancel()
        let device = self.device
        countriesTask = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) { () -> GlobeHandoff<(mask: (any MTLTexture)?, segments: (any MTLBuffer)?, sizes: (any MTLBuffer)?, count: Int)>? in
                let rings = next.rings
                let (lines, sizes) = GlobeOverlayBuilder.segments(for: rings)
                guard !Task.isCancelled else { return nil }
                var mask: (any MTLTexture)?
                if let bytes = GlobeOverlayBuilder.mask(for: rings) {
                    let width = GlobeOverlayBuilder.maskWidth, height = GlobeOverlayBuilder.maskHeight
                    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .r8Unorm, width: width, height: height, mipmapped: true)
                    descriptor.usage = .shaderRead
                    mask = device.makeTexture(descriptor: descriptor)
                    bytes.withUnsafeBytes { raw in
                        mask?.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                      withBytes: raw.baseAddress!, bytesPerRow: width)
                    }
                }
                func buffer<T>(_ values: [T]) -> (any MTLBuffer)? {
                    values.isEmpty ? nil : values.withUnsafeBytes { raw in
                        device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
                    }
                }
                return GlobeHandoff(value: (mask, buffer(lines), buffer(sizes), lines.count))
            }.value
            guard let self, let built, !Task.isCancelled else { return }
            // The mips come from level 0 on the GPU, ahead of the first frame
            // that samples them (same queue).
            if let texture = built.value.mask, let commands = self.queue.makeCommandBuffer(),
               let blit = commands.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: texture)
                blit.endEncoding()
                commands.commit()
            }
            self.mask = built.value.mask
            self.segments = built.value.segments
            self.ringSizes = built.value.sizes
            self.segmentCount = built.value.count
            self.onResourcesChange?()
        }
    }

    /// The Earth width the view needs: texels per radian matching its pixels.
    func neededEarthWidth(in viewport: GlobeViewport) -> Double {
        // Mercator stretches the latitude by 1 / cos: zoomed in far north or
        // south, the map needs that much more detail than at the equator.
        let stretch = style == .flat ? 1 / max(cos(camera.latitude * .pi / 180), 0.25) : 1
        let perRadian = camera.pixelsPerRadian(in: viewport) * stretch
        return 2 * .pi * perRadian
    }

    /// Loads the Earth for the appearance at the detail the view needs. More
    /// detail loads at once; less waits until `settled` (no gesture or
    /// animation), so a pinch back and forth doesn't churn.
    func updateTextures(for viewport: GlobeViewport, settled: Bool) {
        guard !viewport.isEmpty else { return }
        let appearance: GlobeTextureFile.Appearance = self.appearance.isDark ? .night : .day
        let need = neededEarthWidth(in: viewport)
        let width = need > 4096 * 1.25 ? 8192 : need > 2048 * 0.9 ? 4096 : 2048
        if let earth, earth.appearance == appearance {
            if earth.width == width || (width < earth.width && !settled) { return }
        }
        if let earthRequest, earthRequest.appearance == appearance, earthRequest.width == width { return }
        loadEarth(appearance, width: width)
    }

    private func loadEarth(_ appearance: GlobeTextureFile.Appearance, width: Int) {
        earthTask?.cancel()
        earthRequest = (appearance, width)
        let file = files[appearance]
        let device = self.device
        earthTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> (GlobeTextureFile, GlobeHandoff<any MTLTexture>)? in
                guard let source = file ?? GlobeTextureFile.bundled(appearance), !Task.isCancelled,
                      let texture = source.makeTexture(device: device, baseLevel: source.level(forMaxWidth: width))
                else { return nil }
                return (source, GlobeHandoff(value: texture))
            }.value
            guard let self, !Task.isCancelled else { return }
            self.earthRequest = nil
            guard let loaded else { return }
            self.files[appearance] = loaded.0
            self.earth = (loaded.1.value, appearance, loaded.1.value.width)
            self.onResourcesChange?()
        }
    }

    /// Waits for everything in flight (the harness renders once it is all in).
    func settle() async {
        await pipelineTask?.value
        await countriesTask?.value
        await baseBordersTask?.value
        await earthTask?.value
    }

    // MARK: Drawing

    /// Encodes one frame into `target`; false (nothing encoded) until the
    /// shaders and the Earth are in.
    @discardableResult
    func encode(into commands: any MTLCommandBuffer, target: any MTLTexture) -> Bool {
        guard let pipelines, let earth else { return false }
        let viewport = GlobeViewport(width: Double(target.width), height: Double(target.height))
        camera = camera.clamped(style, in: viewport)

        if strokeTexture?.width != target.width || strokeTexture?.height != target.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: GlobePipelines.strokeFormat, width: target.width, height: target.height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            strokeTexture = device.makeTexture(descriptor: descriptor)
        }
        guard let strokeTexture else { return false }
        var uniforms = makeUniforms(viewport, earthWidth: earth.width)

        let strokePass = MTLRenderPassDescriptor()
        strokePass.colorAttachments[0].texture = strokeTexture
        strokePass.colorAttachments[0].loadAction = .clear
        strokePass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        strokePass.colorAttachments[0].storeAction = .store
        guard let strokes = commands.makeRenderCommandEncoder(descriptor: strokePass) else { return false }
        strokes.setRenderPipelineState(pipelines.stroke)
        strokes.setVertexBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 1)
        strokes.setFragmentBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 1)
        let halfWidth = borderWidth(viewport) * contentScale / 2
        func draw(_ segments: any MTLBuffer, _ sizes: any MTLBuffer, count: Int, layer: GlobeStrokeLayer) {
            var layer = layer
            strokes.setVertexBuffer(segments, offset: 0, index: 0)
            strokes.setVertexBuffer(sizes, offset: 0, index: 2)
            strokes.setVertexBytes(&layer, length: MemoryLayout<GlobeStrokeLayer>.stride, index: 3)
            strokes.setFragmentBytes(&layer, length: MemoryLayout<GlobeStrokeLayer>.stride, index: 3)
            strokes.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        }
        if let baseBorders {
            // Every country, a little finer than the visited borders over it.
            draw(baseBorders.segments, baseBorders.sizes, count: baseBorders.count,
                 layer: GlobeStrokeLayer(channel: SIMD4(0, 1, 0, 0), halfWidth: halfWidth * 0.7, minRingPixels: 12))
        }
        if let segments, let ringSizes, segmentCount > 0 {
            draw(segments, ringSizes, count: segmentCount,
                 layer: GlobeStrokeLayer(channel: SIMD4(1, 0, 0, 0), halfWidth: halfWidth, minRingPixels: 12))
        }
        strokes.endEncoding()

        let globePass = MTLRenderPassDescriptor()
        globePass.colorAttachments[0].texture = target
        globePass.colorAttachments[0].loadAction = .dontCare
        globePass.colorAttachments[0].storeAction = .store
        guard let globe = commands.makeRenderCommandEncoder(descriptor: globePass) else { return false }
        globe.setRenderPipelineState(pipelines.globe)
        globe.setFragmentBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 0)
        globe.setFragmentTexture(earth.texture, index: 0)
        globe.setFragmentTexture(mask ?? pipelines.emptyMask, index: 1)
        globe.setFragmentTexture(strokeTexture, index: 2)
        globe.setFragmentSamplerState(pipelines.sampler, index: 0)
        globe.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        globe.endEncoding()
        return true
    }

    /// The border width in points: a hairline over the whole Earth, where
    /// small and island countries would drown in a wide one, growing to the
    /// former map's 1.5 pt zoomed in.
    func borderWidth(_ viewport: GlobeViewport) -> Float {
        let pointsPerRadian = camera.pixelsPerRadian(in: viewport) / Double(max(contentScale, 1))
        return Float(min(max(pointsPerRadian / 1000, 0.6), 1.5))
    }

    private func makeUniforms(_ viewport: GlobeViewport, earthWidth: Int) -> GlobeUniforms {
        let eye = GlobeEye(camera)
        let frame = camera.flatFrame(in: viewport)
        let look = appearance
        func vector(_ value: SIMD3<Double>, _ w: Float = 0) -> SIMD4<Float> {
            SIMD4(Float(value.x), Float(value.y), Float(value.z), w)
        }
        func color(_ value: SIMD3<Float>, _ w: Float = 1) -> SIMD4<Float> { SIMD4(value, w) }
        return GlobeUniforms(
            eyePosition: vector(eye.position, style == .flat ? 1 : 0),
            eyeRight: vector(eye.right),
            eyeUp: vector(eye.up),
            eyeForward: vector(eye.forward),
            viewport: SIMD4(Float(viewport.width), Float(viewport.height), Float(viewport.focal),
                            Float(camera.pixelsPerRadian(in: viewport))),
            flatFrame: SIMD4(Float(frame.centre.x), Float(frame.centre.y), Float(frame.scale), 0),
            fill: color(look.accent, 0.5),
            stroke: color(look.accent, 0.75),
            atmosphere: color(look.atmosphere, 0.035),
            shading: SIMD4(look.outerGlow, look.innerRim, look.limbFloor, borderWidth(viewport) * contentScale / 2),
            backgroundTop: color(look.backgroundTop),
            backgroundBottom: color(look.backgroundBottom),
            textures: SIMD4(Float(earthWidth), Float(GlobeOverlayBuilder.maskWidth), mask == nil ? 0 : 1, 0),
            border: color(look.border)
        )
    }
}
