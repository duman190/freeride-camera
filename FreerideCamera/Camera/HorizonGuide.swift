import CoreGraphics
import QuartzCore
import UIKit

/// Pure geometry and alignment state for the pre-recording `S`-mode projected-horizon aiming guide (`F5`, `F6`, `F7`).
enum HorizonGuide {
    /// Target band in recorded-frame vertical coordinates (fraction from top).
    static let targetTopRecorded = 0.25
    static let targetBottomRecorded = 0.30
    /// Hysteresis release thresholds (`F7`): stays green until leaving 22%–33%.
    static let releaseTopRecorded = 0.22
    static let releaseBottomRecorded = 0.33
    /// Minimum time between alignment haptic ticks (`F7`).
    static let buzzCooldown: TimeInterval = 2.0
    /// Horizontal span of the guide in upright coordinates (free middle third clearing portrait and landscape HUD tiles, `F7`).
    static let middleMinX = 0.34
    static let middleMaxX = 0.66
    /// Minimum horizontal gravity component squared before hiding the horizon line (`F5`).
    static let minPlanarGravitySquared = 0.05

    struct Gravity: Equatable, Sendable {
        let x: Double
        let y: Double
        let z: Double
    }

    struct Projection: Equatable, Sendable {
        /// Roll in radians (`0` when upright/level for `screenRotation`, positive clockwise).
        let roll: Double
        /// Downward pitch in radians (`0` when horizontal, positive when rear camera aims down).
        let pitch: Double
        /// Horizon's vertical position at the center column of the **recorded** frame (`0` = top, `1` = bottom), or `nil` when aimed straight down/inverted.
        let yRecorded: Double?
        /// Preview-space vertical coordinates (`0` = top, `1` = bottom) of the recorded 25%–30% target band (`F6`).
        let bandTopPreview: Double
        let bandBottomPreview: Double
        /// Projected horizon segment in upright preview coordinates, clipped to the free middle third (`F5`, `F7`).
        let lineSegment: (CGPoint, CGPoint)?

        static func == (lhs: Projection, rhs: Projection) -> Bool {
            lhs.roll == rhs.roll && lhs.pitch == rhs.pitch && lhs.yRecorded == rhs.yRecorded
                && lhs.bandTopPreview == rhs.bandTopPreview && lhs.bandBottomPreview == rhs.bandBottomPreview
                && lhs.lineSegment?.0 == rhs.lineSegment?.0 && lhs.lineSegment?.1 == rhs.lineSegment?.1
        }
    }

    /// Hysteresis + cooldown tracker for amber/green alignment feedback (`F7`).
    struct AlignmentState: Equatable, Sendable {
        private(set) var isAligned = false
        private(set) var lastBuzzTime: TimeInterval = -.infinity

        mutating func reset() {
            isAligned = false
        }

        /// Updates alignment from `yRecorded` and returns `true` when a single haptic tick should fire.
        mutating func update(yRecorded: Double?, now: TimeInterval) -> Bool {
            guard let y = yRecorded else {
                isAligned = false
                return false
            }
            let wasAligned = isAligned
            if wasAligned {
                isAligned = y >= HorizonGuide.releaseTopRecorded && y <= HorizonGuide.releaseBottomRecorded
            } else {
                isAligned = y >= HorizonGuide.targetTopRecorded && y <= HorizonGuide.targetBottomRecorded
            }
            if !wasAligned && isAligned && (now - lastBuzzTime) >= HorizonGuide.buzzCooldown {
                lastBuzzTime = now
                return true
            }
            return false
        }
    }

    /// Maps a recorded-frame target band edge `recordedEdge` onto preview vertical coordinates using separate preview and recording FOVs (`F6`).
    static func previewBandEdge(recordedEdge: Double, previewHalfVFOVTan: Double, recordedHalfVFOVTan: Double) -> Double {
        0.5 - (0.5 - recordedEdge) * (recordedHalfVFOVTan / previewHalfVFOVTan)
    }

    /// Projects `gravity` onto the upright preview frame for `screenRotation` (`0`, `90`, `180`, `270`, `F5`),
    /// using `previewLongSideFOVDegrees` for the live line and `recordingCropFactor` for the target band and alignment (`F6`).
    static func project(
        gravity g: Gravity,
        screenRotation: Int,
        previewSize: CGSize,
        previewLongSideFOVDegrees: Double,
        recordingCropFactor: Double
    ) -> Projection {
        let theta = Double(screenRotation) * .pi / 180
        // Upright image axes: +u_x = right, +u_y = down (`F5`: theta is strictly CameraState.screenRotation).
        let ux = cos(theta) * g.x - sin(theta) * g.y
        let uy = -sin(theta) * g.x - cos(theta) * g.y
        let roll = atan2(ux, uy)
        let pitch = asin(max(-1, min(1, -g.z)))

        let longSide = max(previewSize.width, previewSize.height)
        let shortSide = min(previewSize.width, previewSize.height)
        let aspect = longSide > 0 ? Double(shortSide / longSide) : (9.0 / 16.0)
        let landscape = screenRotation % 180 != 0
        let tanHalfLong = tan(previewLongSideFOVDegrees * .pi / 360)
        let tanHalfVFOVPreview = landscape ? tanHalfLong * aspect : tanHalfLong
        let tanHalfVFOVRecorded = tanHalfVFOVPreview / max(1, recordingCropFactor)

        let bandTopPreview = previewBandEdge(
            recordedEdge: targetTopRecorded,
            previewHalfVFOVTan: tanHalfVFOVPreview,
            recordedHalfVFOVTan: tanHalfVFOVRecorded
        )
        let bandBottomPreview = previewBandEdge(
            recordedEdge: targetBottomRecorded,
            previewHalfVFOVTan: tanHalfVFOVPreview,
            recordedHalfVFOVTan: tanHalfVFOVRecorded
        )

        let r2 = g.x * g.x + g.y * g.y
        let yRecorded: Double? = (r2 >= minPlanarGravitySquared && uy > 0.2)
            ? (0.5 + g.z / (2 * uy * tanHalfVFOVRecorded))
            : nil

        let uprightSize = landscape
            ? CGSize(width: longSide, height: shortSide)
            : CGSize(width: shortSide, height: longSide)

        let segment = horizonSegment(
            gravity: g,
            r2: r2,
            theta: theta,
            longSide: Double(longSide),
            uprightSize: uprightSize,
            tanHalfLong: tanHalfLong
        )

        return Projection(
            roll: roll,
            pitch: pitch,
            yRecorded: yRecorded,
            bandTopPreview: bandTopPreview,
            bandBottomPreview: bandBottomPreview,
            lineSegment: segment
        )
    }

    /// Computes the tilted projected horizon line using `F5`'s portrait-space equation, then rotates into upright space
    /// and clips to the free middle third (`F7`).
    private static func horizonSegment(
        gravity g: Gravity,
        r2: Double,
        theta: Double,
        longSide: Double,
        uprightSize: CGSize,
        tanHalfLong: Double
    ) -> (CGPoint, CGPoint)? {
        guard r2 >= minPlanarGravitySquared, longSide > 0, uprightSize.width > 0, uprightSize.height > 0 else { return nil }
        let f = 0.5 / tanHalfLong
        let k = f * g.z / r2
        let nearestX = k * g.x
        let nearestY = k * g.y
        let invR = 1.0 / sqrt(r2)
        let alongX = -g.y * invR
        let alongY = g.x * invR

        // Portrait UIKit centered offsets (+x right, +y down).
        let p0x = nearestX * longSide
        let p0y = -nearestY * longSide
        let dx = alongX
        let dy = -alongY

        // Inverse rotation (-theta) into upright contentLayer coordinates.
        let c = cos(-theta)
        let s = sin(-theta)
        let q0 = CGPoint(
            x: Double(uprightSize.width) * 0.5 + p0x * c - p0y * s,
            y: Double(uprightSize.height) * 0.5 + p0x * s + p0y * c
        )
        let qDir = CGPoint(
            x: dx * c - dy * s,
            y: dx * s + dy * c
        )

        let clipRect = CGRect(
            x: uprightSize.width * middleMinX,
            y: 0,
            width: uprightSize.width * (middleMaxX - middleMinX),
            height: uprightSize.height
        )
        return clipLine(point: q0, direction: qDir, to: clipRect)
    }

    /// Clips the infinite line `point + t * direction` to `rect`.
    private static func clipLine(point p: CGPoint, direction d: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        var tMin = -Double.infinity
        var tMax = Double.infinity
        let axes: [(Double, Double, Double, Double)] = [
            (Double(p.x), Double(d.x), Double(rect.minX), Double(rect.maxX)),
            (Double(p.y), Double(d.y), Double(rect.minY), Double(rect.maxY)),
        ]
        for (origin, dir, lo, hi) in axes {
            if abs(dir) < 1e-9 {
                if origin < lo || origin > hi { return nil }
            } else {
                var t1 = (lo - origin) / dir
                var t2 = (hi - origin) / dir
                if t1 > t2 { swap(&t1, &t2) }
                tMin = max(tMin, t1)
                tMax = min(tMax, t2)
                if tMin > tMax { return nil }
            }
        }
        guard tMin.isFinite, tMax.isFinite else { return nil }
        return (
            CGPoint(x: Double(p.x) + tMin * Double(d.x), y: Double(p.y) + tMin * Double(d.y)),
            CGPoint(x: Double(p.x) + tMax * Double(d.x), y: Double(p.y) + tMax * Double(d.y))
        )
    }

    #if targetEnvironment(simulator)
    /// Synthetic aimed-down gravity vector so the guide can be inspected in the iOS Simulator (`F9`).
    static func simulatedGravity(screenRotation: Int, pitchDegrees: Double = 30) -> Gravity {
        let p = pitchDegrees * .pi / 180
        let c = cos(p), s = sin(p)
        switch ((screenRotation % 360) + 360) % 360 {
        case 90:  return Gravity(x: -c, y: 0, z: -s)
        case 180: return Gravity(x: 0, y: c, z: -s)
        case 270: return Gravity(x: c, y: 0, z: -s)
        default:  return Gravity(x: 0, y: -c, z: -s)
        }
    }
    #endif
}

/// Lightweight Core Animation overlay rendered directly in `PreviewUIView` (outside SwiftUI state so 15 Hz motion never re-renders the screen).
final class HorizonGuideLayer: CALayer {
    private let contentLayer = CALayer()
    private let bandFillLayer = CAShapeLayer()
    private let bandEdgeLayer = CAShapeLayer()
    private let lineCasingLayer = CAShapeLayer()
    private let lineLayer = CAShapeLayer()

    private var area: CGRect = .zero
    private var rotation = 0
    private var previewLongSideFOV = 106.2
    private var recordingCropFactor = SteepStabilization.standard.recordingCropFactor
    private var lastGravity: HorizonGuide.Gravity?
    private var alignment = HorizonGuide.AlignmentState()
    private var active = false

    private static let amber = UIColor(red: 1.0, green: 0.80, blue: 0.0, alpha: 1.0)
    private static let green = UIColor(red: 0.19, green: 0.82, blue: 0.35, alpha: 1.0)

    override init() {
        super.init()
        setup()
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    private func setup() {
        isHidden = true
        addSublayer(contentLayer)

        bandFillLayer.strokeColor = nil
        bandEdgeLayer.fillColor = nil
        bandEdgeLayer.lineWidth = 1.5
        bandEdgeLayer.lineCap = .round
        bandEdgeLayer.shadowColor = UIColor.black.cgColor
        bandEdgeLayer.shadowOpacity = 0.65
        bandEdgeLayer.shadowRadius = 2
        bandEdgeLayer.shadowOffset = .zero

        lineCasingLayer.fillColor = nil
        lineCasingLayer.strokeColor = UIColor.black.withAlphaComponent(0.5).cgColor
        lineCasingLayer.lineWidth = 4.5
        lineCasingLayer.lineCap = .round

        lineLayer.fillColor = nil
        lineLayer.lineWidth = 2.2
        lineLayer.lineCap = .round

        contentLayer.addSublayer(bandFillLayer)
        contentLayer.addSublayer(bandEdgeLayer)
        contentLayer.addSublayer(lineCasingLayer)
        contentLayer.addSublayer(lineLayer)
    }

    func configure(active: Bool, in area: CGRect, rotation: Int, previewLongSideFOV: Double, recordingCropFactor: Double) {
        let wasActive = self.active
        self.active = active
        self.area = area
        self.rotation = rotation
        self.previewLongSideFOV = previewLongSideFOV
        self.recordingCropFactor = recordingCropFactor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        isHidden = !active
        if !active {
            if wasActive {
                alignment.reset()
                lastGravity = nil
                lineCasingLayer.path = nil
                lineLayer.path = nil
            }
            return
        }

        frame = area
        let turned = rotation % 180 != 0
        let upright = turned ? CGSize(width: area.height, height: area.width) : area.size
        contentLayer.bounds = CGRect(origin: .zero, size: upright)
        contentLayer.position = CGPoint(x: area.midX, y: area.midY)
        contentLayer.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))

        #if targetEnvironment(simulator)
        let pitch = ProcessInfo.processInfo.environment["SIM_PITCH_DEG"].flatMap(Double.init) ?? 30
        lastGravity = HorizonGuide.simulatedGravity(screenRotation: rotation, pitchDegrees: pitch)
        #endif
        redraw(now: CACurrentMediaTime(), triggerHaptic: false)
    }

    /// Updates from 15 Hz `CMDeviceMotion.gravity`. Returns `true` when alignment enters the sweet spot after cooldown (`F7`).
    @discardableResult
    func update(gravity: HorizonGuide.Gravity, now: TimeInterval = CACurrentMediaTime()) -> Bool {
        guard active else { return false }
        lastGravity = gravity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        return redraw(now: now, triggerHaptic: true)
    }

    @discardableResult
    private func redraw(now: TimeInterval, triggerHaptic: Bool) -> Bool {
        guard area.width > 0, area.height > 0 else { return false }
        let upright = contentLayer.bounds.size
        guard upright.width > 0, upright.height > 0 else { return false }

        let gravity = lastGravity ?? HorizonGuide.Gravity(x: 0, y: -1, z: 0)
        let proj = HorizonGuide.project(
            gravity: gravity,
            screenRotation: rotation,
            previewSize: area.size,
            previewLongSideFOVDegrees: previewLongSideFOV,
            recordingCropFactor: recordingCropFactor
        )

        let shouldBuzz = lastGravity != nil && alignment.update(yRecorded: proj.yRecorded, now: now) && triggerHaptic
        let color = alignment.isAligned ? Self.green : Self.amber

        let x0 = upright.width * HorizonGuide.middleMinX
        let x1 = upright.width * HorizonGuide.middleMaxX
        let yTop = upright.height * proj.bandTopPreview
        let yBot = upright.height * proj.bandBottomPreview
        let bandRect = CGRect(x: x0, y: yTop, width: x1 - x0, height: max(1, yBot - yTop))

        bandFillLayer.fillColor = color.withAlphaComponent(alignment.isAligned ? 0.22 : 0.13).cgColor
        bandFillLayer.path = UIBezierPath(roundedRect: bandRect, cornerRadius: 3).cgPath

        let edges = UIBezierPath()
        edges.move(to: CGPoint(x: x0, y: yTop))
        edges.addLine(to: CGPoint(x: x1, y: yTop))
        edges.move(to: CGPoint(x: x0, y: yBot))
        edges.addLine(to: CGPoint(x: x1, y: yBot))
        bandEdgeLayer.strokeColor = color.withAlphaComponent(alignment.isAligned ? 0.9 : 0.7).cgColor
        bandEdgeLayer.path = edges.cgPath

        if lastGravity != nil, let (a, b) = proj.lineSegment {
            let path = UIBezierPath()
            path.move(to: a)
            path.addLine(to: b)
            lineCasingLayer.path = path.cgPath
            lineLayer.path = path.cgPath
            lineLayer.strokeColor = color.cgColor
        } else {
            lineCasingLayer.path = nil
            lineLayer.path = nil
        }

        return shouldBuzz
    }
}
