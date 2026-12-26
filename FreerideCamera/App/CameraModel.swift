import AVFoundation
import Observation
import UIKit

/// Connects the camera, the HUD and the recorder to the screen.
@MainActor @Observable
final class CameraModel {
    private(set) var camera = CameraState()
    private(set) var isRecording = false
    private(set) var isSaving = false
    private(set) var recordingStart: Date?
    private(set) var thumbnail: UIImage?
    var message: String?

    let tracker: RideTracker
    @ObservationIgnored let source: CameraSource
    @ObservationIgnored let hud = HUDEngine()
    @ObservationIgnored private let compositor = HUDCompositor()
    @ObservationIgnored private let recorder: RecorderBox

    /// Read and written on the media queue only.
    private final class RecorderBox: @unchecked Sendable {
        var current: RideRecorder?
    }

    private static let qualityKey = "quality"

    init() {
        let quality = UserDefaults.standard.data(forKey: Self.qualityKey)
            .flatMap { try? JSONDecoder().decode(VideoQuality.self, from: $0) } ?? VideoQuality()
        #if targetEnvironment(simulator)
        source = SimulatedCamera(quality: quality)
        #else
        source = DeviceCamera(quality: quality)
        #endif
        tracker = RideTracker(hud: hud)
        let box = RecorderBox()
        recorder = box

        source.onVideo = { [hud, weak self] pixels, time in
            guard let recorder = box.current else { return }
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            recorder.append(pixels, at: time, hud: hud.frame(for: size))
            if !recorder.isHealthy { DispatchQueue.main.async { self?.stopRecording() } }
        }
        source.onAudio = { box.current?.append(audio: $0) }
        source.onState = { [weak self] state in MainActor.assumeIsolated { self?.cameraChanged(state) } }
        source.onInterruption = { [weak self] in MainActor.assumeIsolated { self?.stopRecording() } }
    }

    func appear() {
        UIApplication.shared.isIdleTimerDisabled = true
        source.start()
        tracker.start()
    }

    func disappear() {
        stopRecording()
        source.stop()
        tracker.stop()
    }

    private var videoSize: CGSize {
        let long = CGFloat(camera.quality.longSide), short = CGFloat(camera.quality.shortSide)
        return camera.screenRotation % 180 == 0 ? CGSize(width: short, height: long) : CGSize(width: long, height: short)
    }

    private func cameraChanged(_ state: CameraState) {
        camera = state
        tracker.facingFront = state.isFront
        if !isRecording { hud.setSize(videoSize) }
    }

    // MARK: Controls

    func select(_ option: ZoomOption) { source.setZoom(option.factor, animated: true) }

    func flip() {
        guard !isRecording else { return }
        source.flip()
    }

    func toggleResolution() { change { $0.resolution = $0.resolution == .hd ? .uhd : .hd } }
    func toggleFrameRate() { change { $0.fps = $0.fps == 30 ? 60 : 30 } }

    private func change(_ edit: (inout VideoQuality) -> Void) {
        guard !isRecording else { return }
        var quality = camera.quality
        edit(&quality)
        guard camera.supportedQualities.contains(quality) else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(quality), forKey: Self.qualityKey)
        source.setQuality(quality)
    }

    // MARK: Recording

    func toggleRecording() { isRecording ? stopRecording() : startRecording() }

    private func startRecording() {
        guard !isRecording, !isSaving, camera.problem == nil else { return }
        do {
            let new = try RideRecorder(clip: Clip.create(), size: videoSize, fps: camera.quality.fps,
                                       audioSettings: source.audioSettings, location: tracker.lastLocation,
                                       compositor: compositor)
            source.setOrientationLocked(true)
            source.mediaQueue.async { [recorder] in recorder.current = new }
            isRecording = true
            recordingStart = .now
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        } catch {
            message = error.localizedDescription
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isSaving = true
        recordingStart = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // Finishing can outlast a switch to another app.
        let background = UIApplication.shared.beginBackgroundTask()
        source.mediaQueue.async { [recorder] in
            let finished = recorder.current
            recorder.current = nil
            finished?.finish { result in
                Task { @MainActor in
                    await self.save(result)
                    self.isSaving = false
                    UIApplication.shared.endBackgroundTask(background)
                }
            }
        }
        source.setOrientationLocked(false)
        hud.setSize(videoSize)
    }

    /// Sends the overlay version to Photos. The clean copy stays in the app.
    private func save(_ result: Result<Clip, Error>) async {
        switch result {
        case .failure(let error):
            message = "Recording failed: \(error.localizedDescription)"
        case .success(let clip):
            thumbnail = await clip.thumbnail()
            do {
                try await PhotoSaver.save(clip.overlayVideo, location: tracker.lastLocation)
                try? FileManager.default.removeItem(at: clip.overlayVideo)
            } catch {
                message = "Couldn't add the video to Photos. It is in the Files app, under On My iPhone → FreerideCam."
            }
        }
    }

    func refreshThumbnail() async { thumbnail = await Clip.all().first?.thumbnail() }
}
