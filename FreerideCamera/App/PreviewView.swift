import SwiftUI

/// The live picture with the HUD on top, laid out exactly as it is recorded.
struct PreviewView: UIViewRepresentable {
    let model: CameraModel
    let rotation: Int
    /// Which cameras to show. The other one of a pair is in a small window.
    let isDual: Bool
    let isFront: Bool

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView(model: model)
        model.hud.setHandler { [weak view] frame in
            MainActor.assumeIsolated { view?.show(frame) }
        }
        return view
    }

    func updateUIView(_ view: PreviewUIView, context: Context) {
        view.rotation = rotation
        view.showCameras(main: model.source.previewLayer(front: isFront), other: isDual ? model.source.previewLayer(front: !isFront) : nil)
        view.otherCamera.accessibilityLabel = isFront ? "Show back camera" : "Show front camera"
    }
}

final class PreviewUIView: UIView {
    var rotation = 0 { didSet { if rotation != oldValue { setNeedsLayout() } } }
    private let model: CameraModel
    private let picture = UIView()
    private let hudLayer = HUDLayer()
    /// The other camera. A tap swaps the two.
    let otherCamera = UIButton()
    private var mainLayer: CALayer?
    private var otherLayer: CALayer?
    private var pinchStart: CGFloat = 1

    init(model: CameraModel) {
        self.model = model
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(picture)
        picture.layer.addSublayer(hudLayer)
        picture.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        picture.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        picture.isAccessibilityElement = true
        picture.accessibilityLabel = "Camera preview"

        otherCamera.isHidden = true
        otherCamera.clipsToBounds = true
        otherCamera.backgroundColor = .black
        otherCamera.layer.cornerRadius = 12
        otherCamera.layer.cornerCurve = .continuous
        otherCamera.layer.borderWidth = 1.5
        otherCamera.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
        otherCamera.addAction(UIAction { [weak model] _ in model?.flip() }, for: .touchUpInside)
        addSubview(otherCamera)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    func show(_ frame: HUDFrame) {
        hudLayer.show(frame)
    }

    func showCameras(main: CALayer, other: CALayer?) {
        guard main !== mainLayer || other !== otherLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [mainLayer, otherLayer] where layer !== main && layer !== other { layer?.removeFromSuperlayer() }
        picture.layer.insertSublayer(main, at: 0)
        if let other { otherCamera.layer.insertSublayer(other, at: 0) }
        (mainLayer, otherLayer) = (main, other)
        otherCamera.isHidden = other == nil
        arrange()
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrange()
        CATransaction.commit()
        // The HUD canvas is upright for the viewer, so turn it with the phone.
        hudLayer.arrange(in: bounds, rotation: rotation)
    }

    private func arrange() {
        picture.frame = bounds
        mainLayer?.frame = bounds
        otherCamera.frame = Self.otherCameraFrame(in: bounds, rotation: rotation)
        otherLayer?.frame = otherCamera.bounds
    }

    /// Just under the weather, wherever turning the phone puts that. The picture itself is always turned right.
    static func otherCameraFrame(in area: CGRect, rotation: Int) -> CGRect {
        let turned = rotation % 180 != 0
        let scale = min(area.width, area.height) / HUDRenderer.canvasWidth
        let upright = turned ? CGSize(width: area.height, height: area.width) : area.size
        let size = turned ? CGSize(width: 146, height: 82) : CGSize(width: 110, height: 196)
        let weather = HUDRenderer.weatherCorner(portrait: !turned)
        // From the middle, where the turn leaves everything in place.
        let frame = CGRect(x: upright.width / 2 - (weather.x + size.width) * scale, y: (weather.y + 6) * scale - upright.height / 2,
                           width: size.width * scale, height: size.height * scale)
        return frame.applying(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
            .offsetBy(dx: area.midX, dy: area.midY)
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { pinchStart = model.zoom }
        model.pinchZoom(pinchStart * gesture.scale)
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
