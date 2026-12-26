import QuartzCore
import SwiftUI

/// Shows a rendered HUD scaled over a picture, in the preview and in playback.
final class HUDLayer: CALayer {
    private var shown: HUDFrame?
    private var lastArea: CGRect = .zero
    private var lastRotation: Int = -1
    private var lastShownSize: CGSize = .zero

    func show(_ frame: HUDFrame) {
        let sizeChanged = shown?.size != frame.size
        shown = frame
        if lastArea.width > 0 {
            if sizeChanged {
                arrange(in: lastArea, rotation: max(0, lastRotation))
            } else {
                updateTiles(frame)
            }
        }
    }

    /// Fills `area`. `rotation` is the clockwise turn of the picture on screen, in degrees.
    func arrange(in area: CGRect, rotation: Int = 0) {
        lastArea = area
        lastRotation = rotation
        guard let shown, area.width > 0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let turned = rotation % 180 != 0
        let upright = turned ? CGSize(width: area.height, height: area.width) : area.size
        // Hide a HUD made for the other orientation until the right one arrives.
        isHidden = (shown.size.width > shown.size.height) != (upright.width > upright.height)
        let scale = upright.width / shown.size.width
        bounds = CGRect(origin: .zero, size: shown.size)
        position = CGPoint(x: area.midX, y: area.midY)
        setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180).scaledBy(x: scale, y: scale))
        lastShownSize = shown.size

        applyTiles(shown)
    }

    private func updateTiles(_ frame: HUDFrame) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyTiles(frame)
        CATransaction.commit()
    }

    private func applyTiles(_ frame: HUDFrame) {
        while (sublayers?.count ?? 0) < frame.tiles.count {
            let tile = CALayer()
            tile.minificationFilter = .trilinear
            addSublayer(tile)
        }
        for (index, layer) in (sublayers ?? []).enumerated() {
            guard frame.tiles.indices.contains(index) else {
                if layer.contents != nil { layer.contents = nil }
                continue
            }
            let tile = frame.tiles[index]
            // Identity check avoids redundant GPU texture re-binds for unchanged corners (e.g. speed & resort).
            if (layer.contents as AnyObject?) !== tile.image {
                layer.contents = tile.image
            }
            if layer.frame != tile.frame {
                layer.frame = tile.frame
            }
        }
    }
}

/// A HUD fed by its own engine, for playback.
struct HUDView: UIViewRepresentable {
    let engine: HUDEngine

    final class Host: UIView {
        let hud = HUDLayer()
        override func layoutSubviews() {
            super.layoutSubviews()
            hud.arrange(in: bounds)
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.isUserInteractionEnabled = false
        host.layer.addSublayer(host.hud)
        engine.setHandler { [weak host] frame in
            MainActor.assumeIsolated {
                host?.hud.show(frame)
            }
        }
        return host
    }

    func updateUIView(_ host: Host, context: Context) {}
}
