// Offscreen preview harness for the Stats globe: compiles the app's own
// globe files for macOS (see render-previews.sh) and renders the card and
// full-screen framings, globe and flat, dark and light, to PNG, with the
// process footprint at each level of detail. Mac numbers, not iPhone ones.

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import simd

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: GlobeHarness <output dir> [ISO codes, comma separated] [one shot, e.g. dark-zoom-islands]")
    exit(2)
}
let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
let codes = Set((arguments.count > 2 ? arguments[2] : "BR,CA,ZA,AU").split(separator: ",").map(String.init))
/// One shot alone, in a fresh process, measures that state without the
/// allocations earlier shots leave in Metal's and malloc's caches.
let only = arguments.count > 3 ? arguments[3] : nil
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func writePNG(_ texture: any MTLTexture, to url: URL) {
    let width = texture.width, height = texture.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                              intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

struct Shot {
    let name: String
    let style: GlobeStyle
    let width: Int
    let height: Int
    let camera: (GlobeViewport) -> GlobeCamera
}

let card = (1110, 660)      // 370 x 220 pt at 3x
let full = (1206, 2622)     // iPhone 18 Pro class, 402 x 874 pt at 3x
let shots: [Shot] = [
    Shot(name: "card-globe", style: .globe, width: card.0, height: card.1) { _ in .initial },
    Shot(name: "full-globe", style: .globe, width: full.0, height: full.1) { _ in
        GlobeCamera(latitude: 30, longitude: 60, distance: GlobeGeometry.fitDistance) },
    // Closest zoom over island-heavy coasts, where borders and fills show their detail.
    Shot(name: "zoom-islands", style: .globe, width: full.0, height: full.1) { _ in
        GlobeCamera(latitude: 10, longitude: 122, distance: GlobeGeometry.nearestDistance) },
    Shot(name: "zoom-fjords", style: .globe, width: full.0, height: full.1) { _ in
        GlobeCamera(latitude: -45, longitude: -73, distance: GlobeGeometry.nearestDistance) },
    Shot(name: "farthest", style: .globe, width: card.0, height: card.1) { _ in
        GlobeCamera(latitude: 20, longitude: -100, distance: GlobeGeometry.farthestDistance) },
    Shot(name: "card-flat", style: .flat, width: card.0, height: card.1) { viewport in
        GlobeCamera(latitude: 0, longitude: 0, distance: GlobeGeometry.flatFitDistance(viewport)) },
    Shot(name: "full-flat", style: .flat, width: full.0, height: full.1) { viewport in
        GlobeCamera(latitude: 0, longitude: 0, distance: GlobeGeometry.flatFitDistance(viewport)) },
    Shot(name: "zoom-flat", style: .flat, width: full.0, height: full.1) { _ in
        GlobeCamera(latitude: 18, longitude: -72, distance: GlobeGeometry.nearestDistance) },
]

// Camera math: a pinch keeps the place under the fingers, and a flat view
// converts and clamps without leaving the map.
do {
    let viewport = GlobeViewport(width: 1206, height: 2622)
    var worst = 0.0
    var camera = GlobeCamera.initial
    for step in 0..<40 {
        let anchor = CGPoint(x: 300 + Double(step % 7) * 90, y: 900 + Double(step % 5) * 160)
        guard let before = camera.place(atX: anchor.x, y: anchor.y, in: viewport, style: .globe) else { continue }
        camera = camera.zoomed(to: 1 + (camera.distance - 1) / 1.15, anchor: anchor, in: viewport, style: .globe)
        guard let after = camera.place(atX: anchor.x, y: anchor.y, in: viewport, style: .globe) else { continue }
        let km = acos(min(1, simd_dot(GlobeGeometry.point(latitude: before.latitude, longitude: before.longitude),
                                     GlobeGeometry.point(latitude: after.latitude, longitude: after.longitude)))) * GlobeGeometry.earthRadiusKm
        worst = max(worst, km * camera.pixelsPerRadian(in: viewport) / GlobeGeometry.earthRadiusKm)
    }
    let flat = GlobeCamera.initial.converted(from: .globe, to: .flat, in: viewport)
    print(String(format: "pinch anchor drift: worst %.2f px over 40 steps; nearest distance %.3f; flat fit distance %.2f (camera %.1f, %.1f)",
                 worst, GlobeGeometry.nearestDistance, flat.distance, flat.latitude, flat.longitude))
}

let polygons = await CountryPolygonProvider.polygons(for: codes)
let countries = GlobeCountries(generation: 1, rings: GlobeCountries.rings(from: polygons))
print("countries \(codes.sorted().joined(separator: ",")): \(polygons.count) polygons, footprint \(String(format: "%.1f", footprintMB())) MB")

let device = MTLCreateSystemDefaultDevice()!
let baseline = footprintMB()
print(String(format: "baseline footprint (device, polygons): %.1f MB", baseline))
var report: [String] = []

for isDark in [true, false] {
    let scheme = isDark ? "dark" : "light"
    let accent = isDark ? GlobePalette.rgb(0x6E8BFF) : GlobePalette.rgb(0x2F4BE0)
    for shot in shots where only == nil || only == "\(scheme)-\(shot.name)" {
        if only != nil {
            print(String(format: "before the renderer: footprint %.1f MB", footprintMB()))
        }
        autoreleasepool {}
        guard let renderer = GlobeRenderer(device: device, appearance: .standard(isDark: isDark, accent: accent)) else {
            fatalError("no renderer")
        }
        let viewport = GlobeViewport(width: Double(shot.width), height: Double(shot.height))
        renderer.style = shot.style
        renderer.camera = shot.camera(viewport).clamped(shot.style, in: viewport)
        renderer.setCountries(countries)
        renderer.updateTextures(for: viewport, settled: true)
        await renderer.settle()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: GlobePipelines.colorFormat, width: shot.width, height: shot.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = device.makeTexture(descriptor: descriptor)!
        let commands = renderer.commandQueue.makeCommandBuffer()!
        let start = Date()
        guard renderer.encode(into: commands, target: target) else { fatalError("not ready: \(shot.name)") }
        commands.commit()
        await commands.completed()
        let gpu = (commands.gpuEndTime - commands.gpuStartTime) * 1000
        let name = "harness-\(scheme)-\(shot.name).png"
        writePNG(target, to: output.appendingPathComponent(name))
        let line = String(format: "%@ %@: earth %d px, resident textures %.1f MB, footprint %.1f MB, gpu %.1f ms (wall %.0f ms)",
                          scheme, shot.name, renderer.earthWidth,
                          Double(renderer.residentTextureBytes) / 1_048_576, footprintMB(), gpu,
                          Date().timeIntervalSince(start) * 1000)
        print(line)
        report.append(line)
        // GLOBE_HARNESS_HOLD=<shot> pauses there, renderer alive, for `footprint`.
        if ProcessInfo.processInfo.environment["GLOBE_HARNESS_HOLD"] == "\(scheme)-\(shot.name)" {
            print("holding pid \(getpid())")
            fflush(stdout)
            sleep(25)
        }
    }
}
print(String(format: "after all renderers released: footprint %.1f MB", footprintMB()))
try report.joined(separator: "\n").write(to: output.appendingPathComponent("harness-report.txt"), atomically: true, encoding: .utf8)
