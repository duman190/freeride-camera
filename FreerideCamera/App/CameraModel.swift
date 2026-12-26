import AVFoundation
import CoreLocation
import Observation
import UIKit

/// Connects the camera, the HUD and the recorder to the screen.
@MainActor @Observable
final class CameraModel {
    private(set) var camera = CameraState()
    /// Observed independently from `camera` so pinch-zooming only redraws the zoom bar, not the entire screen.
    private(set) var zoom: CGFloat = 1
    private(set) var isRecording = false
    private(set) var isSaving = false
    private(set) var recordingStart: Date?
    /// Overlay versions still being made from 4K recordings.
    private(set) var pendingOverlays = 0
    private(set) var thumbnail: UIImage?
    var message: String?

    let tracker: RideTracker
    @ObservationIgnored let source: CameraSource
    @ObservationIgnored let hud = HUDEngine()
    @ObservationIgnored private let compositor = HUDCompositor()
    @ObservationIgnored private let recorder: RecorderBox
    @ObservationIgnored private var overlayTask: Task<Void, Never>?
    @ObservationIgnored private let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)
    @ObservationIgnored private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private let lightImpact = UIImpactFeedbackGenerator(style: .light)

    /// Read and written on the media queue only.
    private final class RecorderBox: @unchecked Sendable {
        var current: RideRecorder?
        var movie: MovieRide?
    }

    private nonisolated static let qualityKey = "quality"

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
            recorder.append(pixels, at: time, hud: hud.frame(for: size), hudData: hud.currentData)
            if !recorder.isHealthy { DispatchQueue.main.async { self?.stopRecording() } }
        }
        source.onAudio = { box.current?.append(audio: $0) }
        source.onState = { [weak self] state in MainActor.assumeIsolated { self?.cameraChanged(state) } }
        source.onZoom = { [weak self] zoom in MainActor.assumeIsolated { self?.zoom = zoom } }
        source.onInterruption = { [weak self] in MainActor.assumeIsolated { self?.stopRecording() } }
    }

    func appear() {
        UIApplication.shared.isIdleTimerDisabled = true
        heavyImpact.prepare()
        mediumImpact.prepare()
        lightImpact.prepare()
        source.start()
        tracker.start()
        makePendingOverlays()
    }

    func disappear() {
        stopRecording()
        overlayTask?.cancel()  // it needs the screen on; it starts again next time
        source.stop()
        tracker.stop()
    }

    private var videoSize: CGSize {
        let long = CGFloat(camera.quality.longSide), short = CGFloat(camera.quality.shortSide)
        return camera.screenRotation % 180 == 0 ? CGSize(width: short, height: long) : CGSize(width: long, height: short)
    }

    /// Live preview never needs 4K HUD bitmaps: in 4K mode only the clean video records live, so 1080p HUD
    /// matches Retina display density with 4x fewer pixels; in HD mode it matches the recorded video 1:1.
    private var previewHUDSize: CGSize {
        if camera.quality.canRecordTwice { return videoSize }
        return camera.screenRotation % 180 == 0 ? CGSize(width: 1080, height: 1920) : CGSize(width: 1920, height: 1080)
    }

    private func cameraChanged(_ state: CameraState) {
        camera = state
        zoom = state.zoom
        tracker.facingFront = state.isFront
        if !isRecording { hud.setSize(previewHUDSize) }
    }

    // MARK: Controls

    func select(_ option: ZoomOption) {
        lightImpact.impactOccurred()
        zoom = option.factor
        source.setZoom(option.factor, animated: true)
    }

    func pinchZoom(_ factor: CGFloat) {
        let clamped = max(1, min(factor, max(camera.maxZoom, 1)))
        zoom = clamped
        source.setZoom(clamped, animated: false)
    }

    func flip() {
        guard !isRecording else { return }
        lightImpact.impactOccurred()
        source.flip()
    }

    func toggleResolution() { change { $0.resolution = $0.resolution == .hd ? .uhd : .hd } }
    func toggleHDR() { change { $0.hdr.toggle() } }
    func toggleFrameRate() { change { $0.fps = $0.fps == 30 ? 60 : 30 } }

    private func change(_ edit: (inout VideoQuality) -> Void) {
        guard !isRecording else { return }
        var quality = camera.quality
        edit(&quality)
        // A camera without HDR still films in 4K.
        if !camera.supportedQualities.contains(quality), quality.recordsHDR { quality.hdr = false }
        guard camera.supportedQualities.contains(quality) else { return }
        lightImpact.impactOccurred()
        // Optimistic UI update so the resolution/fps label reacts on the very next frame.
        camera.quality = quality
        hud.setSize(previewHUDSize)
        source.setQuality(quality)
        Task.detached(priority: .utility) {
            UserDefaults.standard.set(try? JSONEncoder().encode(quality), forKey: Self.qualityKey)
        }
    }

    // MARK: Recording

    func toggleRecording() { isRecording ? stopRecording() : startRecording() }

    private func startRecording() {
        guard !isRecording, !isSaving, camera.problem == nil else { return }
        overlayTask?.cancel()  // recording needs the whole encoder
        // Flip UI state & haptic immediately (< 1 ms) and construct AVAssetWriters off the main thread.
        isRecording = true
        recordingStart = .now
        heavyImpact.impactOccurred()
        mediumImpact.prepare()
        source.setOrientationLocked(true)

        let size = videoSize
        let quality = camera.quality
        let location = tracker.lastLocation
        let source = source
        let compositor = compositor
        let recorderBox = recorder
        let hud = hud
        let usesMovieRecorder = source.hasMovieRecorder && !quality.canRecordTwice

        source.mediaQueue.async {
            do {
                if usesMovieRecorder {
                    recorderBox.movie = MovieRide(
                        clip: try Clip.create(), source: source, location: location, data: { hud.currentData },
                        endedEarly: { Task { @MainActor [weak self] in self?.stopRecording() } })
                    return
                }
                let settings = source.recordingSettings
                let new = try RideRecorder(
                    clip: Clip.create(), size: size, fps: quality.fps,
                    withOverlay: quality.canRecordTwice,
                    videoSettings: settings.video, audioSettings: settings.audio,
                    location: location, compositor: compositor)
                recorderBox.current = new
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isRecording = false
                    self.recordingStart = nil
                    self.source.setOrientationLocked(false)
                    self.message = error.localizedDescription
                }
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        isSaving = true
        recordingStart = nil
        mediumImpact.impactOccurred()
        heavyImpact.prepare()
        // Finishing can outlast a switch to another app.
        let background = UIApplication.shared.beginBackgroundTask()
        let location = tracker.lastLocation
        source.mediaQueue.async { [recorder] in
            let finished = recorder.current
            recorder.current = nil
            let movie = recorder.movie
            recorder.movie = nil
            let handle: (Result<Clip, Error>) -> Void = { result in
                Task { @MainActor in
                    await self.handleFinished(result, location: location, background: background)
                }
            }
            if let movie { return movie.finish(completion: handle) }
            guard let finished else {
                Task { @MainActor in
                    self.isSaving = false
                    self.makePendingOverlays()
                    UIApplication.shared.endBackgroundTask(background)
                }
                return
            }
            finished.finish(completion: handle)
        }
        source.setOrientationLocked(false)
        hud.setSize(previewHUDSize)
    }

    /// Re-enables recording immediately after the file closes; Photos import runs asynchronously in the background.
    private func handleFinished(_ result: Result<Clip, Error>, location: CLLocation?, background: UIBackgroundTaskIdentifier) async {
        switch result {
        case .failure(let error):
            isSaving = false
            message = "Recording failed: \(error.localizedDescription)"
            makePendingOverlays()
            UIApplication.shared.endBackgroundTask(background)
        case .success(let clip):
            thumbnail = await clip.thumbnail()
            let hasOverlay = FileManager.default.fileExists(atPath: clip.overlayVideo.path)
            if !hasOverlay {
                clip.isPending = true
                isSaving = false
                makePendingOverlays()
                UIApplication.shared.endBackgroundTask(background)
                return
            }
            // Unlock controls immediately while Photos copies the finished HD clip asynchronously.
            isSaving = false
            makePendingOverlays()
            Task {
                do {
                    try await PhotoSaver.save(clip.overlayVideo, location: location)
                    try? FileManager.default.removeItem(at: clip.overlayVideo)
                } catch {
                    message = "Couldn't add the video to Photos. It is in the Files app, under On My iPhone → FreerideCam."
                }
                UIApplication.shared.endBackgroundTask(background)
            }
        }
    }

    /// Makes overlay versions one by one while nothing is recording.
    private func makePendingOverlays() {
        let previous = overlayTask
        previous?.cancel()
        overlayTask = Task {
            await previous?.value
            let clips = await Task.detached(priority: .utility) { Clip.all().filter(\.isPending) }.value
            guard !Task.isCancelled else { return }
            pendingOverlays = clips.count
            guard !clips.isEmpty, !isRecording else { return }
            for clip in clips.reversed() {
                guard !Task.isCancelled else { return }
                do {
                    if !FileManager.default.fileExists(atPath: clip.overlayVideo.path) { try await OverlayExporter.export(clip) }
                    clip.isPending = false
                    pendingOverlays -= 1
                } catch {
                    // Stopped by a new recording or by leaving the app: it stays pending. Anything else won't fix itself.
                    guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                    clip.isPending = false
                    pendingOverlays -= 1
                    guard FileManager.default.fileExists(atPath: clip.folder.path) else { continue }  // deleted meanwhile
                    message = "Couldn't add the overlay to \(clip.title). The video without it is safe under Rides."
                    continue
                }
                do {
                    try await PhotoSaver.save(clip.overlayVideo)
                    try? FileManager.default.removeItem(at: clip.overlayVideo)
                } catch {
                    message = "Couldn't add the video to Photos. It is in the Files app, under On My iPhone → FreerideCam."
                }
            }
        }
    }

    func refreshThumbnail() async {
        let latest = await Clip.loadAll().first
        thumbnail = await latest?.thumbnail()
    }
}
