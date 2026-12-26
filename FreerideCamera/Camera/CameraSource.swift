import AVFoundation
import QuartzCore

struct VideoQuality: Hashable, Codable {
    enum Resolution: String, Codable { case hd = "HD", uhd = "4K" }
    var resolution = Resolution.uhd
    var fps = 30

    var longSide: Int { resolution == .hd ? 1920 : 3840 }
    var shortSide: Int { resolution == .hd ? 1080 : 2160 }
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

/// A camera that delivers upright frames. The device camera and its simulator stand-in both conform.
protocol CameraSource: AnyObject {
    var previewLayer: CALayer { get }
    /// Audio and video arrive here, in order.
    var mediaQueue: DispatchQueue { get }
    /// Called on `mediaQueue`.
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)? { get set }
    var onAudio: ((CMSampleBuffer) -> Void)? { get set }
    /// Called on the main queue.
    var onState: ((CameraState) -> Void)? { get set }
    var onInterruption: (() -> Void)? { get set }
    var audioSettings: [String: Any]? { get }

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
