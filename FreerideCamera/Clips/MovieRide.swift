import AVFoundation
import CoreLocation

/// Records one 4K ride with the system's movie recorder and logs the ride data beside it.
/// `OverlayExporter` adds the overlay afterwards.
final class MovieRide: @unchecked Sendable {
    let clip: Clip
    private let source: CameraSource
    private let queue = DispatchQueue(label: "ride.log", qos: .userInitiated)
    // Touched only on `queue`.
    private var timeline = RideTimeline()
    private var timer: DispatchSourceTimer?
    private var result: Result<Clip, Error>?
    private var completion: ((Result<Clip, Error>) -> Void)?

    /// `endedEarly` is called when the recording stops by itself, for example when storage is full.
    init(clip: Clip, source: CameraSource, location: CLLocation?, data: @escaping @Sendable () -> HUDData,
         endedEarly: @escaping @Sendable () -> Void) {
        self.clip = clip
        self.source = source
        source.startMovie(to: clip.cleanVideo, metadata: VideoRecorder.metadata(location)) { [self] start in
            queue.async { self.log(data, from: start) }
        } onEnd: { [self] error in
            queue.async {
                self.ended(error)
                if self.completion == nil { endedEarly() }
            }
        }
    }

    func finish(completion: @escaping (Result<Clip, Error>) -> Void) {
        queue.async {
            if let result = self.result { return completion(result) }
            self.completion = completion
            self.source.stopMovie()
        }
    }

    private func log(_ data: @escaping @Sendable () -> HUDData, from start: CMTime) {
        guard result == nil else { return }
        timeline.record(data(), at: 0)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in
            self?.timeline.record(data(), at: (CMClockGetTime(CMClockGetHostTimeClock()) - start).seconds)
        }
        timer.resume()
        self.timer = timer
    }

    private func ended(_ error: Error?) {
        timer?.cancel()
        timer = nil
        if let error {
            try? FileManager.default.removeItem(at: clip.folder)
            result = .failure(error)
        } else {
            try? JSONEncoder().encode(timeline).write(to: clip.timelineFile, options: .atomic)
            result = .success(clip)
        }
        completion?(result!)
    }
}
