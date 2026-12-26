import SwiftUI

/// The live picture with the HUD on top, laid out exactly as it is recorded.
struct PreviewView: UIViewRepresentable {
    let model: CameraModel

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView(model: model)
        model.hud.setHandler { [weak view] frame in
            MainActor.assumeIsolated { view?.show(frame) }
        }
        return view
    }

    func updateUIView(_ view: PreviewUIView, context: Context) {
        view.rotation = model.camera.screenRotation
    }
}

final class PreviewUIView: UIView {
    var rotation = 0 { didSet { if rotation != oldValue { setNeedsLayout() } } }
    private let model: CameraModel
    private let hudLayer = HUDLayer()
    private var pinchStart: CGFloat = 1

    init(model: CameraModel) {
        self.model = model
        super.init(frame: .zero)
        clipsToBounds = true
        layer.addSublayer(model.source.previewLayer)
        layer.addSublayer(hudLayer)
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        isAccessibilityElement = true
        accessibilityLabel = "Camera preview"
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    func show(_ frame: HUDFrame) {
        hudLayer.show(frame)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.source.previewLayer.frame = bounds
        CATransaction.commit()
        // The HUD canvas is upright for the viewer, so turn it with the phone.
        hudLayer.arrange(in: bounds, rotation: rotation)
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { pinchStart = model.camera.zoom }
        model.source.setZoom(pinchStart * gesture.scale, animated: false)
    }

    @objc private func tap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        model.source.focus(at: point)
        let ring = UIView(frame: CGRect(x: point.x - 36, y: point.y - 36, width: 72, height: 72))
        ring.layer.borderColor = UIColor.systemYellow.cgColor
        ring.layer.borderWidth = 1.5
        ring.isUserInteractionEnabled = false
        addSubview(ring)
        ring.transform = CGAffineTransform(scaleX: 1.4, y: 1.4)
        UIView.animate(withDuration: 0.2) { ring.transform = .identity }
        UIView.animate(withDuration: 0.3, delay: 0.9, animations: { ring.alpha = 0 }) { _ in ring.removeFromSuperview() }
    }
}
