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
    /// An iPhone 15 Pro encodes about one 4K 60 video in total, so in 4K only the clean video is written live.
    /// The system's movie recorder writes it, in HDR: compressing 4K 60 frame by frame in the app loses about 1 in 20.
    var canRecordTwice: Bool { resolution == .hd }
}

extension VideoQuality {
    /// Settings saved before HDR existed lack it.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(resolution: try values.decode(Resolution.self, forKey: .resolution), fps: try values.decode(Int.self, forKey: .fps),
                  hdr: try values.decodeIfPresent(Bool.self, forKey: .hdr) ?? true)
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
    var problem: Problem?
}

/// Recommended encoding dictionaries queried directly from the capture pipeline so recordings match the iPhone Camera app.
struct RecordingSettings: @unchecked Sendable {
    let video: [String: Any]?
    let audio: [String: Any]?
}

/// A camera that delivers upright frames. The device camera and its simulator stand-in both conform.
protocol CameraSource: AnyObject, Sendable {
    var previewLayer: CALayer { get }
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

    /// Whether 4K goes through `startMovie` instead of `onVideo` and `onAudio`.
    var hasMovieRecorder: Bool { get }
    /// `onStart` gets the host time of the first frame. `onEnd` is called exactly once, also when the recording
    /// ends by itself, with an error only if there is no usable file.
    func startMovie(to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void)
    func stopMovie()

    func start()
    func stop()
    func flip()
    func setQuality(_ quality: VideoQuality)
    func setZoom(_ factor: CGFloat, animated: Bool)
    /// `point` is in preview layer coordinates.
    func focus(at point: CGPoint)
    /// While locked, turning the phone no longer turns the video.
    func setOrientationLocked(_ locked: Bool)
}
