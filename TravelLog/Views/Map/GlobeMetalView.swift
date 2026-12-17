//
//  GlobeMetalView.swift
//  TravelLog
//
//  The Stats globe on screen: a Metal view drawing `GlobeRenderer` on
//  demand (no frames while still), with drag rotation and inertia, pinch
//  zoom around the fingers, double-tap zoom in and an optional single tap.
//

import MetalKit
import SwiftUI
import UIKit
import simd

struct GlobeMetalView: UIViewRepresentable {
    let style: GlobeStyle
    let appearance: GlobeAppearance
    let countries: GlobeCountries
    let startCamera: GlobeCamera
    /// A single tap (double taps still zoom); nil leaves taps to the globe.
    let onTap: (() -> Void)?
    /// Called once the globe comes to rest after a gesture or animation.
    let onCameraChange: (GlobeCamera) -> Void
    /// Called once, when the first frame with the Earth is on screen.
    let onReady: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = GlobePipelines.colorFormat
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = true
        view.preferredFramesPerSecond = 120
        view.isOpaque = true
        view.backgroundColor = .clear
        // Hidden until the first frame with the Earth, over SwiftUI's matching stand-in.
        view.alpha = 0
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.update(from: self)
    }

    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
        private var parent: GlobeMetalView
        private var renderer: GlobeRenderer?
        private weak var view: MTKView?
        private var hasShownEarth = false

        private var velocity = SIMD2<Double>.zero
        private var animation: (from: GlobeCamera, to: GlobeCamera, anchor: CGPoint?, start: CFTimeInterval, duration: Double)?
        private var lastFrame: CFTimeInterval?
        private var activeGestures = 0
        private var lastPinchScale: CGFloat = 1
        private var singleTap: UITapGestureRecognizer?

        init(parent: GlobeMetalView) {
            self.parent = parent
        }

        func attach(to view: MTKView) {
            self.view = view
            view.delegate = self
            let renderer = GlobeRenderer(device: view.device, appearance: parent.appearance)
            renderer?.style = parent.style
            renderer?.camera = parent.startCamera
            renderer?.setCountries(parent.countries)
            renderer?.onResourcesChange = { [weak self] in self?.redraw() }
            self.renderer = renderer

            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.maximumNumberOfTouches = 2
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
            doubleTap.numberOfTapsRequired = 2
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: doubleTap)
            tap.isEnabled = parent.onTap != nil
            singleTap = tap
            for recognizer in [pan, pinch, doubleTap, tap] as [UIGestureRecognizer] {
                recognizer.delegate = self
                view.addGestureRecognizer(recognizer)
            }
        }

        func detach() {
            view?.delegate = nil
            view?.isPaused = true
            renderer = nil
        }

        func update(from next: GlobeMetalView) {
            let previous = parent
            parent = next
            singleTap?.isEnabled = next.onTap != nil
            guard let renderer, let view else { return }
            if next.style != previous.style {
                stopMotion()
                renderer.camera = renderer.camera.converted(from: previous.style, to: next.style, in: viewport(of: view))
                renderer.style = next.style
                // Not during this view update: the camera lands in the
                // caller's @State, which SwiftUI must not see changed here.
                Task { @MainActor [weak self] in self?.publishCamera() }
            }
            renderer.appearance = next.appearance
            renderer.setCountries(next.countries)
            redraw()
        }

        // MARK: Drawing

        private func viewport(of view: MTKView) -> GlobeViewport {
            GlobeViewport(width: Double(view.drawableSize.width), height: Double(view.drawableSize.height))
        }

        private var isMoving: Bool { activeGestures > 0 || animation != nil || simd_length(velocity) > 0 }

        private func redraw() {
            guard let view else { return }
            if isMoving {
                view.isPaused = false
            } else {
                view.setNeedsDisplay()
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            redraw()
        }

        func draw(in view: MTKView) {
            guard let renderer else { return }
            let now = CACurrentMediaTime()
            let delta = min(now - (lastFrame ?? now), 1.0 / 30)
            lastFrame = isMoving ? now : nil
            let viewport = viewport(of: view)
            step(by: delta, now: now, in: viewport)
            renderer.contentScale = Float(view.contentScaleFactor)
            renderer.updateTextures(for: viewport, settled: !isMoving)
            if !isMoving, !view.isPaused {
                view.isPaused = true
                publishCamera()
            }
            guard let drawable = view.currentDrawable,
                  let commands = renderer.commandQueue.makeCommandBuffer()
            else { return }
            guard renderer.encode(into: commands, target: drawable.texture) else { return }
            commands.present(drawable)
            commands.commit()
            if !hasShownEarth {
                hasShownEarth = true
                UIView.animate(withDuration: 0.25) { view.alpha = 1 }
                parent.onReady()
            }
        }

        /// Inertia and the double-tap zoom, advanced one frame.
        private func step(by delta: Double, now: CFTimeInterval, in viewport: GlobeViewport) {
            guard let renderer else { return }
            if let animation {
                let t = min((now - animation.start) / animation.duration, 1)
                let eased = 1 - pow(1 - t, 3)
                let distance = animation.from.distance + (animation.to.distance - animation.from.distance) * eased
                renderer.camera = animation.from.zoomed(to: distance, anchor: animation.anchor, in: viewport,
                                                        style: renderer.style)
                if t >= 1 { self.animation = nil }
            } else if simd_length(velocity) > 0 {
                renderer.camera = renderer.camera.panned(dx: velocity.x * delta, dy: velocity.y * delta,
                                                         in: viewport, style: renderer.style)
                // UIScrollView's normal deceleration.
                velocity *= pow(0.998, delta * 1000)
                if simd_length(velocity) < 20 { velocity = .zero }
            }
        }

        private func stopMotion() {
            velocity = .zero
            animation = nil
        }

        private func publishCamera() {
            guard let camera = renderer?.camera else { return }
            parent.onCameraChange(camera)
        }

        // MARK: Gestures

        private func pixels(_ point: CGPoint) -> CGPoint {
            let scale = view?.contentScaleFactor ?? 1
            return CGPoint(x: point.x * scale, y: point.y * scale)
        }

        @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
            guard let view, let renderer else { return }
            switch recognizer.state {
            case .began:
                stopMotion()
                activeGestures += 1
            case .changed:
                let move = pixels(recognizer.translation(in: view))
                recognizer.setTranslation(.zero, in: view)
                renderer.camera = renderer.camera.panned(dx: move.x, dy: move.y, in: viewport(of: view),
                                                         style: renderer.style)
            case .ended, .cancelled, .failed:
                activeGestures = max(activeGestures - 1, 0)
                if recognizer.state == .ended {
                    let speed = pixels(recognizer.velocity(in: view))
                    velocity = SIMD2(speed.x, speed.y)
                }
            default:
                break
            }
            redraw()
        }

        @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
            guard let view, let renderer else { return }
            switch recognizer.state {
            case .began:
                stopMotion()
                activeGestures += 1
                lastPinchScale = 1
            case .changed:
                let factor = Double(recognizer.scale / lastPinchScale)
                lastPinchScale = recognizer.scale
                let camera = renderer.camera
                renderer.camera = camera.zoomed(to: 1 + (camera.distance - 1) / max(factor, 0.01),
                                                anchor: pixels(recognizer.location(in: view)),
                                                in: viewport(of: view), style: renderer.style)
            case .ended, .cancelled, .failed:
                activeGestures = max(activeGestures - 1, 0)
            default:
                break
            }
            redraw()
        }

        @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let view, let renderer, recognizer.state == .ended else { return }
            stopMotion()
            let from = renderer.camera
            let to = GlobeCamera(latitude: from.latitude, longitude: from.longitude,
                                 distance: 1 + (from.distance - 1) / 2.2)
            animation = (from, to, pixels(recognizer.location(in: view)), CACurrentMediaTime(), 0.35)
            redraw()
        }

        @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            parent.onTap?()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            // Drag and pinch together; never alongside a scroll view outside.
            other.view === gestureRecognizer.view
        }
    }
}

