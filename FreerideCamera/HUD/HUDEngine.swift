import CoreImage
import CoreVideo
import Foundation
import os

/// Renders the HUD off the main thread whenever its data changes and shares the latest result.
final class HUDEngine: Sendable {
    private struct State {
        var data = HUDData()
        var size = CGSize(width: 1080, height: 1920)
        var isScheduled = false
        var frame: HUDFrame?
        var onFrame: (@Sendable (HUDFrame) -> Void)?
    }

    private let queue = DispatchQueue(label: "hud.render", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Touched only on `queue`.
    private nonisolated(unsafe) var renderer: (size: CGSize, renderer: HUDRenderer)?

    /// The newest HUD for frames of `size` pixels, or nil while the first one of that size is being drawn.
    func frame(for size: CGSize) -> HUDFrame? {
        state.withLockUnchecked { $0.frame?.size == size ? $0.frame : nil }
    }

    /// `handler` runs on the main queue.
    func setHandler(_ handler: @escaping @Sendable (HUDFrame) -> Void) {
        state.withLockUnchecked { $0.onFrame = handler }
        schedule()
    }

    func update(_ data: HUDData) {
        state.withLockUnchecked { $0.data = data }
        schedule()
    }

    func setSize(_ size: CGSize) {
        let changed = state.withLockUnchecked { state in
            defer { state.size = size }
            return state.size != size
        }
        if changed { schedule() }
    }

    /// Updates that arrive during a render collapse into one more render.
    private func schedule() {
        let start = state.withLockUnchecked { state in
            defer { state.isScheduled = true }
            return !state.isScheduled
        }
        guard start else { return }
        queue.async { [self] in
            let (data, size) = state.withLockUnchecked { state in
                state.isScheduled = false
                return (state.data, state.size)
            }
            if renderer?.size != size { renderer = (size, HUDRenderer(size: size)) }
            guard let frame = renderer?.renderer.render(data) else { return }
            let handler = state.withLockUnchecked { state in
                state.frame = frame
                return state.onFrame
            }
            DispatchQueue.main.async { handler?(frame) }
        }
    }
}

/// Blends the HUD over camera frames on the GPU.
final class HUDCompositor {
    private let context = CIContext(options: [.cacheIntermediates: false, .name: "hud"])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    func draw(_ hud: HUDFrame?, over source: CVPixelBuffer, into target: CVPixelBuffer) {
        let base = CIImage(cvPixelBuffer: source)
        let image = (hud?.tiles ?? []).reduce(base) { $1.overlay.composited(over: $0) }
        context.render(image, to: target, bounds: base.extent, colorSpace: colorSpace)
    }
}
