import QuartzCore
import SwiftUI

/// Shows a rendered HUD scaled over a picture, in the preview and in playback.
final class HUDLayer: CALayer {
    private var shown: HUDFrame?

    func show(_ frame: HUDFrame) { shown = frame }

    /// Fills `area`. `rotation` is the clockwise turn of the picture on screen, in degrees.
    func arrange(in area: CGRect, rotation: Int = 0) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let shown, area.width > 0 else { return }
        let turned = rotation % 180 != 0
        let upright = turned ? CGSize(width: area.height, height: area.width) : area.size
        // Hide a HUD made for the other orientation until the right one arrives.
        isHidden = (shown.size.width > shown.size.height) != (upright.width > upright.height)
        let scale = upright.width / shown.size.width
        bounds = CGRect(origin: .zero, size: shown.size)
        position = CGPoint(x: area.midX, y: area.midY)
        setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180).scaledBy(x: scale, y: scale))

        while (sublayers?.count ?? 0) < shown.tiles.count {
            let tile = CALayer()
            tile.minificationFilter = .trilinear
            addSublayer(tile)
        }
        for (index, layer) in (sublayers ?? []).enumerated() {
            guard shown.tiles.indices.contains(index) else { layer.contents = nil; continue }
            layer.contents = shown.tiles[index].image
            layer.frame = shown.tiles[index].frame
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
                host?.setNeedsLayout()
            }
        }
        return host
    }

    func updateUIView(_ host: Host, context: Context) {}
}
