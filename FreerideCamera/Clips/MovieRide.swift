import AVFoundation
import CoreLocation
import os

/// Records one ride with the system's movie recorder and logs HUD data on an event-driven listener.
/// `OverlayExporter` adds the overlay afterwards.
final class MovieRide: @unchecked Sendable {
    let clip: Clip
    private let source: CameraSource
    private let hud: HUDEngine
    private let front: Bool
    private let queue = DispatchQueue(label: "ride.log", qos: .userInitiated)
    // Touched only on `queue`.
    private var timeline = RideTimeline()
    private var result: Result<Clip, Error>?
    private var completion: ((Result<Clip, Error>) -> Void)?

    /// `endedEarly` is called when the recording stops by itself, for example when storage is full.
    init(clip: Clip, source: CameraSource, front: Bool, location: CLLocation?, hud: HUDEngine,
         endedEarly: @escaping @Sendable () -> Void) {
        self.clip = clip
        self.source = source
        self.hud = hud
        self.front = front
        source.startMovie(front: front, to: clip.cleanVideo, metadata: VideoRecorder.metadata(location)) { [self] start in
            queue.async { self.startLogging(from: start) }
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
            self.source.stopMovie(front: self.front)
        }
    }

    /// Stops all of them together. The results are in the same order.
    static func finish(_ rides: [MovieRide], completion: @escaping ([Result<Clip, Error>]) -> Void) {
        let results = OSAllocatedUnfairLock(uncheckedState: [Result<Clip, Error>?](repeating: nil, count: rides.count))
        for (index, ride) in rides.enumerated() {
            ride.finish { result in
                let all = results.withLockUnchecked { results in
                    results[index] = result
                    return results.compactMap { $0 }
                }
                if all.count == rides.count { completion(all) }
            }
        }
    }

    private func startLogging(from start: CMTime) {
        guard result == nil else { return }
        // Event-driven listener eliminates the 30 Hz polling timer and aligns timestamps immediately on change.
        hud.setDataListener(for: self) { [weak self] data in
            guard let self else { return }
            let elapsed = max(0, (CMClockGetTime(CMClockGetHostTimeClock()) - start).seconds)
            self.queue.async {
                guard self.result == nil else { return }
                self.timeline.record(data.seen(byFront: self.front), at: elapsed)
            }
        }
        // Read after listening, so no change falls in between. Changes from now on wait in `queue`.
        timeline.record(hud.currentData.seen(byFront: front), at: 0)
    }

    private func ended(_ error: Error?) {
        hud.setDataListener(for: self, nil)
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
