import AVFoundation
import CoreLocation
import VideoToolbox

/// Records one ride with and without the HUD, and logs the ride data.
/// When the encoder can't write both, the overlay version is made afterwards by `OverlayExporter`.
/// Use it only on the camera's media queue.
final class RideRecorder: @unchecked Sendable {
    let clip: Clip
    private let overlay: VideoRecorder?
    private let clean: VideoRecorder
    private var timeline = RideTimeline()
    private var capturedThumbnail = false

    init(clip: Clip, size: CGSize, fps: Int, withOverlay: Bool = true, videoSettings: [String: Any]? = nil,
         audioSettings: [String: Any]?, location: CLLocation?, compositor: HUDCompositor) throws {
        self.clip = clip
        overlay = !withOverlay ? nil : try VideoRecorder(url: clip.overlayVideo, size: size, fps: fps,
                                                         videoSettings: videoSettings, audioSettings: audioSettings,
                                                         location: location, compositor: compositor)
        clean = try VideoRecorder(url: clip.cleanVideo, size: size, fps: fps, videoSettings: videoSettings,
                                  audioSettings: audioSettings, location: location, compositor: nil)
    }

    var isHealthy: Bool { (overlay ?? clean).isHealthy }

    func append(_ pixels: CVPixelBuffer, at time: CMTime, hud: HUDFrame?, hudData: HUDData? = nil) {
        overlay?.append(pixels, at: time, hud: hud)
        clean.append(pixels, at: time, hud: nil)
        if !capturedThumbnail, clean.startTime != nil {
            capturedThumbnail = true
            // Grab a CGImage snapshot synchronously (hardware VT conversion, doesn't retain camera buffer pool),
            // then resize + write JPEG completely off the media queue.
            var cgImage: CGImage?
            VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &cgImage)
            if let cgImage {
                let clip = clip
                DispatchQueue.global(qos: .utility).async { clip.saveThumbnail(from: cgImage) }
            }
        }
        if let data = hudData ?? hud?.data, let start = clean.startTime {
            timeline.record(data, at: (time - start).seconds)
        }
    }

    func append(audio sample: CMSampleBuffer) {
        overlay?.append(audio: sample)
        clean.append(audio: sample)
    }

    /// Succeeds when the main video is complete. Beside an overlay video, a failed clean copy only means
    /// that the overlay can't be hidden.
    func finish(completion: @escaping (Result<Clip, Error>) -> Void) {
        let clip = clip
        let timelineSnapshot = timeline
        let group = DispatchGroup()
        var cleanResult: Result<URL, Error> = .failure(VideoRecorder.Failure.noFrames)
        var overlayResult: Result<URL, Error>?

        // Write ride.json and finalize both AVAssetWriters concurrently to cut stop-recording latency in half.
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            try? JSONEncoder().encode(timelineSnapshot).write(to: clip.timelineFile, options: .atomic)
            group.leave()
        }

        group.enter()
        clean.finish { result in
            if case .failure = result { try? FileManager.default.removeItem(at: clip.cleanVideo) }
            cleanResult = result
            group.leave()
        }

        if let overlay {
            group.enter()
            overlay.finish { result in
                overlayResult = result
                group.leave()
            }
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            let primary = overlayResult ?? cleanResult
            completion(primary.map { _ in clip })
        }
    }
}
