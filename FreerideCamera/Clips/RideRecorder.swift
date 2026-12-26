import AVFoundation
import CoreLocation
import VideoToolbox

/// Records one HD ride and logs the ride data. The overlay is added by `OverlayExporter` when the user wants it.
/// Use it only on the camera's media queue.
final class RideRecorder: @unchecked Sendable {
    let clip: Clip
    private let clean: VideoRecorder
    private var timeline = RideTimeline()
    private var capturedThumbnail = false

    init(clip: Clip, size: CGSize, fps: Int, videoSettings: [String: Any]? = nil,
         audioSettings: [String: Any]?, location: CLLocation?) throws {
        self.clip = clip
        clean = try VideoRecorder(url: clip.cleanVideo, size: size, fps: fps, videoSettings: videoSettings,
                                  audioSettings: audioSettings, location: location, compositor: nil)
    }

    var isHealthy: Bool { clean.isHealthy }

    func append(_ pixels: CVPixelBuffer, at time: CMTime, data: HUDData) {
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
        if let start = clean.startTime {
            timeline.record(data, at: (time - start).seconds)
        }
    }

    func append(audio sample: CMSampleBuffer) {
        clean.append(audio: sample)
    }

    func finish(completion: @escaping (Result<Clip, Error>) -> Void) {
        let clip = clip
        let timelineSnapshot = timeline
        let group = DispatchGroup()
        var cleanResult: Result<URL, Error> = .failure(VideoRecorder.Failure.noFrames)

        // Write ride.json and finalize the video concurrently to cut stop-recording latency.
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

        group.notify(queue: .global(qos: .userInitiated)) {
            completion(cleanResult.map { _ in clip })
        }
    }
}
