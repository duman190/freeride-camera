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
    let isDual: Bool
    private let previewLayers = [CALayer(), CALayer()]
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onState: ((CameraState) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onInterruption: (() -> Void)?
    let recordingSettings = RecordingSettings(video: nil, audio: nil)
    /// One for each camera, touched on `mediaQueue`. Only used in dual mode.
    private var movies: [Bool: (recorder: VideoRecorder, onStart: (CMTime) -> Void, onEnd: (Error?) -> Void)] = [:]

    func previewLayer(front: Bool) -> CALayer { previewLayers[isDual && front ? 1 : 0] }
    func usesMovieRecorder(for quality: VideoQuality) -> Bool { isDual }
    func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
        mediaQueue.async {
            guard self.movies[front] == nil, let frame = self.frames[front] else { return onEnd(VideoRecorder.Failure.cannotWrite) }
            do {
                let size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
                self.movies[front] = (try VideoRecorder(url: url, size: size, fps: self.state.quality.fps, audioSettings: nil,
                                                        location: nil, compositor: nil), onStart, onEnd)
            } catch {
                onEnd(error)
            }
        }
    }
    func stopMovie(front: Bool) {
        mediaQueue.async {
            guard let movie = self.movies.removeValue(forKey: front) else { return }
            movie.recorder.finish { result in
                if case .failure(let error) = result { movie.onEnd(error) } else { movie.onEnd(nil) }
            }
        }
    }

    private let context = CIContext()
    private let picture: CIImage
    private var state: CameraState
    private var timer: DispatchSourceTimer?
    private var frames: [Bool: CVPixelBuffer] = [:]

    init(quality: VideoQuality, front: Bool = false, dual: Bool = false) {
        isDual = dual
        if let path = Self.environment["SIM_CAMERA_IMAGE"], let image = CIImage(contentsOf: URL(fileURLWithPath: path)) {
            picture = image
        } else {
            picture = CIImage(color: CIColor(red: 0.93, green: 0.95, blue: 0.98))
                .cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920))
        }
        let factors: [CGFloat] = [1, 2, 4, 10]
        state = CameraState(
            isFront: front, zoomOptions: factors.map { ZoomOption(display: $0 / 2, factor: $0) }, zoom: 2, maxZoom: 30,
            displayMultiplier: 0.5, quality: quality,
            supportedQualities: [true, false].flatMap { hdr in
                [VideoQuality.Resolution.hd, .uhd].flatMap { size in (dual && size == .uhd ? [30] : [30, 60]).map { VideoQuality(resolution: size, fps: $0, hdr: hdr) } }
            },
            screenRotation: Self.environment["SIM_ROTATION"].flatMap(Int.init) ?? 0)
        if let best = quality.closest(in: state.supportedQualities) { state.quality = best }
        for layer in previewLayers {
            layer.contentsGravity = .resizeAspectFill
            layer.masksToBounds = true
        }
    }

    func start() {
        mediaQueue.async {
            self.redraw()
            let timer = DispatchSource.makeTimerSource(queue: self.mediaQueue)
            timer.schedule(deadline: .now(), repeating: 1 / Double(self.state.quality.fps))
            timer.setEventHandler { [weak self] in
                guard let self, let frame = self.frames[self.isDual && self.state.isFront] else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                self.onVideo?(frame, now)
                for (front, movie) in self.movies {
                    guard let frame = self.frames[front] else { continue }
                    let isFirst = movie.recorder.startTime == nil
                    movie.recorder.append(frame, at: now, hud: nil)
                    if isFirst, movie.recorder.startTime != nil { movie.onStart(now) }
                }
            }
            timer.resume()
            self.timer = timer
        }
    }

    func stop(then done: (@Sendable () -> Void)?) { mediaQueue.async { self.timer?.cancel(); self.timer = nil; done?() } }

    func flip() {
        change {
            $0.isSteep = false
            $0.isFront.toggle()
        }
    }
    func setQuality(_ quality: VideoQuality) { change { $0.quality = quality } }
    func setZoom(_ factor: CGFloat, animated: Bool) {
        mediaQueue.async {
            self.state.zoom = max(1, min(factor, self.state.maxZoom))
            self.redraw(zoomOnly: true)
        }
    }
    func focus(at point: CGPoint) {}
    func setOrientationLocked(_ locked: Bool) {}
    func setSteep(_ enabled: Bool, stabilization: SteepStabilization) {
        change { state in
            state.steepStabilization = stabilization
            state.isSteep = enabled && !state.isFront
            if state.isSteep { state.zoom = 1 }
        }
    }

    private func change(_ body: @escaping (inout CameraState) -> Void) {
        mediaQueue.async {
            body(&self.state)
            self.redraw(zoomOnly: false)
        }
    }

    /// Renders the picture, cropped for the zoom, as the frame and the preview.
    private func redraw(zoomOnly: Bool = false) {
        render(front: false)
        if isDual { render(front: true) }
        let state = state
        DispatchQueue.main.async {
            if zoomOnly { self.onZoom?(state.zoom) } else { self.onState?(state) }
        }
    }

    private func render(front: Bool) {
        let landscape = state.screenRotation % 180 != 0
        let width = landscape ? state.quality.longSide : state.quality.shortSide
        let height = landscape ? state.quality.shortSide : state.quality.longSide
        // The other camera sees the same place in warm light, mirrored and closer.
        let picture = front ? picture.oriented(.upMirrored).applyingFilter("CISepiaTone") : picture
        let extent = picture.extent
        let zoom = !isDual || front == state.isFront ? state.zoom : 2
        let scale = max(CGFloat(width) / extent.width, CGFloat(height) / extent.height) * max(1, zoom / 2) * (front ? 1.5 : 1)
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
            frames[front] = buffer
        }
        let turned = image.oriented([90: .right, 180: .down, 270: .left][state.screenRotation] ?? .up)
        let still = context.createCGImage(turned, from: turned.extent)
        let layer = previewLayer(front: front)
        DispatchQueue.main.async { layer.contents = still }
    }
}
#endif
