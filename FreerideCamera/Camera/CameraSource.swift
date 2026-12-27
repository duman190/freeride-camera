import AVFoundation
import QuartzCore

struct VideoQuality: Hashable, Codable {
    enum Resolution: String, Codable { case hd = "HD", uhd = "4K" }
    var resolution = Resolution.uhd
    var fps = 30
    /// Films 4K in 10-bit HDR rather than 8-bit standard color. HD has no HDR but remembers the choice.
    var hdr = true

    var recordsHDR: Bool { hdr && resolution == .uhd }

    var longSide: Int { resolution == .hd ? 1920 : 3840 }
    var shortSide: Int { resolution == .hd ? 1080 : 2160 }
    /// 4K is written by the system's movie recorder, in HDR: compressing 4K 60 frame by frame in the app loses about 1 in 20.
    var isHD: Bool { resolution == .hd }
}

extension VideoQuality {
    /// Itself if supported. Otherwise it gives up HDR first, then the frame rate, then the resolution.
    func closest(in supported: [VideoQuality]) -> VideoQuality? {
        func distance(_ other: VideoQuality) -> Int {
            (other.resolution == resolution ? 0 : 4) + (other.fps == fps ? 0 : 2) + (other.hdr == hdr ? 0 : 1)
        }
        return supported.min { distance($0) < distance($1) }
    }

    /// Settings saved before HDR existed lack it.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(resolution: try values.decode(Resolution.self, forKey: .resolution), fps: try values.decode(Int.self, forKey: .fps),
                  hdr: try values.decodeIfPresent(Bool.self, forKey: .hdr) ?? true)
    }
}

/// Stabilization option used while filming in Steep (`S`) mode (`0.5x`, lens distortion correction ON).
enum SteepStabilization: String, CaseIterable, Codable, Equatable, Sendable {
    case standard
    case cinematic

    var label: String {
        switch self {
        case .standard: "Std"
        case .cinematic: "Cin"
        }
    }

    /// Linear EIS crop factor of the recorded video relative to the live preview (`F6`).
    var recordingCropFactor: Double {
        switch self {
        case .standard: 1.05
        case .cinematic: 1.10
        }
    }
}

/// What the UI needs to know about the active camera.
struct CameraState: Equatable {
    enum Problem: Equatable { case cameraDenied, unavailable(String) }
    var isFront = false
    var zoomOptions: [ZoomOption] = []
    var zoom: CGFloat = 1
    var maxZoom: CGFloat = 1
    var displayMultiplier: CGFloat = 1
    var quality = VideoQuality()
    var supportedQualities: [VideoQuality] = []
    /// Clockwise degrees that turn an upright video frame into the portrait screen: 0, 90, 180 or 270.
    var screenRotation = 0
    var isSteep = false
    var steepStabilization: SteepStabilization = .standard
    /// Active format's long-side field of view in degrees, used by the pre-recording S-mode aiming guide.
    var previewLongSideFOV: Double = 106.2
    var problem: Problem?
}

/// Recommended encoding dictionaries queried directly from the capture pipeline so recordings match the iPhone Camera app.
struct RecordingSettings: @unchecked Sendable {
    let video: [String: Any]?
    let audio: [String: Any]?
}

/// A camera that delivers upright frames, or a pair of cameras of which one is the main one. The device cameras and their simulator stand-in conform.
protocol CameraSource: AnyObject, Sendable {
    /// Films with the back and the front camera at once. `flip` then makes the other one the main one.
    var isDual: Bool { get }
    /// The live picture. A single camera has one for both sides.
    func previewLayer(front: Bool) -> CALayer
    /// Audio and video arrive here, in order.
    var mediaQueue: DispatchQueue { get }
    /// Called on `mediaQueue`.
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)? { get set }
    var onAudio: ((CMSampleBuffer) -> Void)? { get set }
    /// Called on the main queue.
    var onState: ((CameraState) -> Void)? { get set }
    /// High-frequency zoom updates delivered separately so zooming doesn't rebuild the whole screen.
    var onZoom: ((CGFloat) -> Void)? { get set }
    var onInterruption: (() -> Void)? { get set }
    /// Safe to read from any queue (e.g. `mediaQueue` when preparing a recording).
    var recordingSettings: RecordingSettings { get }

    /// Whether videos go through `startMovie` instead of `onVideo` and `onAudio`.
    func usesMovieRecorder(for quality: VideoQuality) -> Bool
    /// `front` picks one of two cameras; a single one ignores it.
    /// `onStart` gets the host time of the first frame. `onEnd` is called exactly once, also when the recording
    /// ends by itself, with an error only if there is no usable file.
    func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void)
    func stopMovie(front: Bool)

    func start()
    /// `done` runs on any queue, once the camera is free for others.
    func stop(then done: (@Sendable () -> Void)?)
    func flip()
    func setQuality(_ quality: VideoQuality)
    func setZoom(_ factor: CGFloat, animated: Bool)
    /// `point` is in preview layer coordinates.
    func focus(at point: CGPoint)
    /// While locked, turning the phone no longer turns the video.
    func setOrientationLocked(_ locked: Bool)
    /// Enables or disables Steep (`S`) capture mode (`0.5x` + chosen stabilization).
    func setSteep(_ enabled: Bool, stabilization: SteepStabilization)
}

extension CameraSource {
    var isDual: Bool { false }
    func stop() { stop(then: nil) }
    func setSteep(_ enabled: Bool, stabilization: SteepStabilization) {}
}
