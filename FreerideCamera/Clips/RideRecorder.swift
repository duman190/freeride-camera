import AVFoundation
import CoreLocation

/// Records one ride twice, with and without the HUD, and logs the ride data.
/// Use it only on the camera's media queue.
final class RideRecorder: @unchecked Sendable {
    let clip: Clip
    private let overlay: VideoRecorder
    private let clean: VideoRecorder
    private var timeline = RideTimeline()

    init(clip: Clip, size: CGSize, fps: Int, audioSettings: [String: Any]?, location: CLLocation?,
         compositor: HUDCompositor) throws {
        self.clip = clip
        overlay = try VideoRecorder(url: clip.overlayVideo, size: size, fps: fps, audioSettings: audioSettings,
                                    location: location, compositor: compositor)
        clean = try VideoRecorder(url: clip.cleanVideo, size: size, fps: fps, audioSettings: audioSettings,
                                  location: location, compositor: nil)
    }

    var isHealthy: Bool { overlay.isHealthy }

    func append(_ pixels: CVPixelBuffer, at time: CMTime, hud: HUDFrame?) {
        overlay.append(pixels, at: time, hud: hud)
        clean.append(pixels, at: time, hud: nil)
        if let hud, let start = overlay.startTime { timeline.record(hud.data, at: (time - start).seconds) }
    }

    func append(audio sample: CMSampleBuffer) {
        overlay.append(audio: sample)
        clean.append(audio: sample)
    }

    /// Succeeds when the overlay video is complete. A failed clean copy only means the overlay can't be hidden.
    func finish(completion: @escaping (Result<Clip, Error>) -> Void) {
        let clip = clip
        try? JSONEncoder().encode(timeline).write(to: clip.timelineFile, options: .atomic)
        clean.finish { [overlay] cleanResult in
            if case .failure = cleanResult { try? FileManager.default.removeItem(at: clip.cleanVideo) }
            overlay.finish { completion($0.map { _ in clip }) }
        }
    }
}
