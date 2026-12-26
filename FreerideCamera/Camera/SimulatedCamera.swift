#if targetEnvironment(simulator)
import AVFoundation
import CoreImage
import UIKit

/// The simulator has no camera, so this films a still picture. Launch environment:
/// - `SIM_CAMERA_IMAGE`: path of a picture on the Mac
/// - `SIM_ALTITUDE_M`: altitude in metres, which simulated locations lack
/// - `SIM_ROTATION`: 0, 90, 180 or 270, to stand in for turning the phone
final class SimulatedCamera: CameraSource, @unchecked Sendable {
    static var altitude: Double? { environment["SIM_ALTITUDE_M"].flatMap(Double.init) }
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    let mediaQueue = DispatchQueue(label: "camera.media", qos: .userInteractive)
    let previewLayer = CALayer()
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onState: ((CameraState) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onInterruption: (() -> Void)?
    let recordingSettings = RecordingSettings(video: nil, audio: nil)
    let hasMovieRecorder = false
    func startMovie(to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
        onEnd(VideoRecorder.Failure.cannotWrite)
    }
    func stopMovie() {}

    private let context = CIContext()
    private let picture: CIImage
    private var state: CameraState
    private var timer: DispatchSourceTimer?
    private var frame: CVPixelBuffer?

    init(quality: VideoQuality) {
        if let path = Self.environment["SIM_CAMERA_IMAGE"], let image = CIImage(contentsOf: URL(fileURLWithPath: path)) {
            picture = image
        } else {
            picture = CIImage(color: CIColor(red: 0.93, green: 0.95, blue: 0.98))
                .cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920))
        }
        let factors: [CGFloat] = [1, 2, 4, 10]
        state = CameraState(
            zoomOptions: factors.map { ZoomOption(display: $0 / 2, factor: $0) }, zoom: 2, maxZoom: 30,
            displayMultiplier: 0.5, quality: quality,
            supportedQualities: [true, false].flatMap { hdr in
                [VideoQuality.Resolution.hd, .uhd].flatMap { size in [30, 60].map { VideoQuality(resolution: size, fps: $0, hdr: hdr) } }
            },
            screenRotation: Self.environment["SIM_ROTATION"].flatMap(Int.init) ?? 0)
        previewLayer.contentsGravity = .resizeAspectFill
        previewLayer.masksToBounds = true
    }

    func start() {
        mediaQueue.async {
            self.redraw()
            let timer = DispatchSource.makeTimerSource(queue: self.mediaQueue)
            timer.schedule(deadline: .now(), repeating: 1 / Double(self.state.quality.fps))
            timer.setEventHandler { [weak self] in
                guard let self, let frame = self.frame else { return }
                self.onVideo?(frame, CMClockGetTime(CMClockGetHostTimeClock()))
            }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() { mediaQueue.async { self.timer?.cancel(); self.timer = nil } }

    func flip() { change { $0.isFront.toggle() } }
    func setQuality(_ quality: VideoQuality) { change { $0.quality = quality } }
    func setZoom(_ factor: CGFloat, animated: Bool) {
        mediaQueue.async {
            self.state.zoom = max(1, min(factor, self.state.maxZoom))
            self.redraw(zoomOnly: true)
        }
    }
    func focus(at point: CGPoint) {}
    func setOrientationLocked(_ locked: Bool) {}

    private func change(_ body: @escaping (inout CameraState) -> Void) {
        mediaQueue.async {
            body(&self.state)
            self.redraw(zoomOnly: false)
        }
    }

    /// Renders the picture, cropped for the zoom, as the frame and the preview.
    private func redraw(zoomOnly: Bool = false) {
        let landscape = state.screenRotation % 180 != 0
        let width = landscape ? state.quality.longSide : state.quality.shortSide
        let height = landscape ? state.quality.shortSide : state.quality.longSide
        let extent = picture.extent
        let scale = max(CGFloat(width) / extent.width, CGFloat(height) / extent.height) * max(1, state.zoom / 2)
        let scaled = picture.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let image = scaled
            .transformed(by: CGAffineTransform(translationX: CGFloat(width) / 2 - scaled.extent.midX,
                                               y: CGFloat(height) / 2 - scaled.extent.midY))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        if let buffer {
            context.render(image, to: buffer, bounds: image.extent, colorSpace: CGColorSpace(name: CGColorSpace.itur_709))
            frame = buffer
        }
        let turned = image.oriented([90: .right, 180: .down, 270: .left][state.screenRotation] ?? .up)
        let still = context.createCGImage(turned, from: turned.extent)
        let state = state
        DispatchQueue.main.async {
            self.previewLayer.contents = still
            if zoomOnly {
                self.onZoom?(state.zoom)
            } else {
                self.onState?(state)
            }
        }
    }
}
#endif
