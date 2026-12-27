import AVFoundation
import CoreLocation
import Observation
import os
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
    /// Rides waiting for a version with the overlay or in 3D; the first is being made.
    private(set) var exporting: [Clip] = []
    private(set) var exportProgress = 0.0
    private(set) var exportTimeLeft = TimeLeft()
    private(set) var thumbnail: UIImage?
    var message: String?

    let tracker: RideTracker
    /// Films with both cameras at once, each to its own video.
    private(set) var isDual = false
    /// Preferred stabilization for Steep (`S`) mode; persisted across launches, defaulting to `.standard`.
    private(set) var steepStabilization: SteepStabilization
    @ObservationIgnored private(set) var source: CameraSource
    /// The cameras are being handed from one source to the next.
    @ObservationIgnored private var isChangingSource = false
    @ObservationIgnored let hud = HUDEngine()
    @ObservationIgnored private let recorder: RecorderBox
    @ObservationIgnored private var overlayTask: Task<Void, Never>?
    @ObservationIgnored private var moveTask: Task<Void, Never>?
    /// Reuses an already-fetched `RideVideo` when exporting directly from `ClipPlayer` (skips redundant Photos fetch).
    @ObservationIgnored private var pendingExportVideos: [Clip.ID: RideVideo] = [:]
    @ObservationIgnored private let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)
    @ObservationIgnored private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored private let lightImpact = UIImpactFeedbackGenerator(style: .light)

    /// Read and written on the media queue only.
    private final class RecorderBox: @unchecked Sendable {
        var current: RideRecorder?
        /// One for each camera that films.
        var movies: [MovieRide] = []
    }

    private nonisolated static let qualityKey = "quality"
    private nonisolated static let steepStabilizationKey = "steepStabilization"

    init(source: CameraSource? = nil) {
        let savedStab = UserDefaults.standard.string(forKey: Self.steepStabilizationKey)
            .flatMap(SteepStabilization.init(rawValue:)) ?? .standard
        steepStabilization = savedStab
        self.source = source ?? Self.makeSource(dual: false, front: false)
        tracker = RideTracker(hud: hud)
        recorder = RecorderBox()
        camera.steepStabilization = savedStab
        connectSource()
    }

    private static func makeSource(dual: Bool, front: Bool) -> CameraSource {
        let quality = UserDefaults.standard.data(forKey: Self.qualityKey)
            .flatMap { try? JSONDecoder().decode(VideoQuality.self, from: $0) } ?? VideoQuality()
        #if targetEnvironment(simulator)
        return SimulatedCamera(quality: quality, front: front, dual: dual)
        #else
        return dual ? DualCamera(quality: quality) : DeviceCamera(quality: quality, front: front)
        #endif
    }

    private func connectSource() {
        let box = recorder
        source.onVideo = { [hud, weak self] pixels, time in
            guard let recorder = box.current else { return }
            recorder.append(pixels, at: time, data: hud.currentData)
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
        isActive = true
        startCamera()
        tracker.start()
        Task {
            await moveToPhotos(quietly: true)
            let wanted = await Task.detached(priority: .utility) { Clip.all().filter { $0.wantedExport != nil } }.value
            exporting += wanted.reversed().filter { !exporting.contains($0) }
            makeOverlays()
        }
    }

    private var isActive = false
    /// Filming behind Rides and History would only heat the phone and slow down exports. The tracker goes on: it keeps the day's history.
    var isCameraCovered = false {
        didSet {
            guard isActive, !isRecording, isCameraCovered != oldValue else { return }
            if isCameraCovered { source.stop() } else { startCamera() }
        }
    }

    private func startCamera() {
        if isActive, !isCameraCovered, !isChangingSource { source.start() }
    }

    func disappear() {
        isActive = false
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
        if camera.quality.isHD { return videoSize }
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
        guard !(isRecording && camera.isSteep) else { return }
        lightImpact.impactOccurred()
        if camera.isSteep {
            camera.isSteep = false
            source.setSteep(false, stabilization: steepStabilization)
        }
        zoom = option.factor
        source.setZoom(option.factor, animated: true)
    }

    func selectSteep() {
        guard !isRecording, !isSaving, !isDual, !camera.isFront else { return }
        lightImpact.impactOccurred()
        camera.isSteep = true
        camera.steepStabilization = steepStabilization
        zoom = 1
        source.setSteep(true, stabilization: steepStabilization)
    }

    func selectSteepStabilization(_ stabilization: SteepStabilization) {
        guard !isRecording, !isSaving, !isDual, !camera.isFront, camera.isSteep else { return }
        guard steepStabilization != stabilization else { return }
        lightImpact.impactOccurred()
        steepStabilization = stabilization
        camera.steepStabilization = stabilization
        UserDefaults.standard.set(stabilization.rawValue, forKey: Self.steepStabilizationKey)
        source.setSteep(true, stabilization: stabilization)
    }

    func pinchZoom(_ factor: CGFloat) {
        guard !(isRecording && camera.isSteep) else { return }
        if camera.isSteep {
            camera.isSteep = false
            source.setSteep(false, stabilization: steepStabilization)
        }
        let clamped = max(1, min(factor, max(camera.maxZoom, 1)))
        zoom = clamped
        source.setZoom(clamped, animated: false)
    }

    /// With both cameras on, the other one becomes the main one, also while recording.
    func flip() {
        guard !isRecording || isDual else { return }
        lightImpact.impactOccurred()
        if camera.isSteep { camera.isSteep = false }
        source.flip()
    }

    #if targetEnvironment(simulator)
    static let canFilmWithBoth = true
    #else
    static let canFilmWithBoth = DualCamera.isSupported
    #endif

    /// Both cameras start with the back one as the main one. A single camera goes on with the one that was.
    func toggleDual() {
        guard Self.canFilmWithBoth, !isRecording, !isSaving, !isChangingSource else { return }
        lightImpact.impactOccurred()
        let old = source
        if camera.isSteep {
            camera.isSteep = false
            old.setSteep(false, stabilization: steepStabilization)
        }
        old.onState = nil
        old.onZoom = nil
        old.onInterruption = nil
        let front = isDual && camera.isFront
        source = Self.makeSource(dual: !isDual, front: front)
        connectSource()
        isDual.toggle()
        camera.isFront = front
        // Two sessions can't share a camera, so the next one waits for the last one.
        isChangingSource = true
        old.stop {
            Task { @MainActor in
                self.isChangingSource = false
                self.startCamera()
            }
        }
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
        if !camera.supportedQualities.contains(quality) {
            // 4K with both cameras is slower than HD.
            if quality.resolution != camera.quality.resolution, let closest = quality.closest(in: camera.supportedQualities) {
                quality = closest
            } else if isDual {
                message = "With both cameras, this iPhone films \(quality.resolution.rawValue) at \(camera.quality.fps) frames per second only."
            }
        }
        guard camera.supportedQualities.contains(quality), quality != camera.quality else { return }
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
        guard !isRecording, !isSaving, !isChangingSource, camera.problem == nil else { return }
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
        let recorderBox = recorder
        let hud = hud
        let usesMovieRecorder = source.usesMovieRecorder(for: quality)
        let cameras = isDual ? [false, true] : [camera.isFront]

        source.mediaQueue.async {
            do {
                if usesMovieRecorder {
                    let now = Date.now
                    let clips = try cameras.map { front in
                        (front, try Clip.create(at: now, camera: cameras.count == 1 ? nil : front ? "front" : "back"))
                    }
                    recorderBox.movies = clips.map { front, clip in
                        MovieRide(clip: clip, source: source, front: front, location: location, hud: hud,
                                  endedEarly: { Task { @MainActor [weak self] in self?.stopRecording() } })
                    }
                    return
                }
                let settings = source.recordingSettings
                let new = try RideRecorder(
                    clip: Clip.create(), size: size, fps: quality.fps,
                    videoSettings: settings.video, audioSettings: settings.audio,
                    location: location)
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
        let background = BackgroundTime()
        source.mediaQueue.async { [recorder] in
            let finished = recorder.current
            recorder.current = nil
            let movies = recorder.movies
            recorder.movies = []
            let handle: ([Result<Clip, Error>]) -> Void = { results in
                Task { @MainActor in
                    await self.handleFinished(results)
                    background.end()
                }
            }
            if !movies.isEmpty { return MovieRide.finish(movies, completion: handle) }
            guard let finished else {
                Task { @MainActor in
                    self.isSaving = false
                    self.makeOverlays()
                    background.end()
                }
                return
            }
            finished.finish { handle([$0]) }
        }
        source.setOrientationLocked(false)
        hud.setSize(previewHUDSize)
    }

    /// Re-enables recording as soon as the file is closed; thumbnail generation and Photos transfer continue in the background.
    private func handleFinished(_ results: [Result<Clip, Error>]) async {
        let clips = results.compactMap { try? $0.get() }
        for clip in clips { clip.isPending = true }
        for case .failure(let error) in results {
            message = (clips.isEmpty ? "Recording failed: " : "One of the two videos failed: ") + error.localizedDescription
        }
        if let cached = clips.first?.cachedThumbnail() { thumbnail = cached }
        // Unlock the shutter button immediately instead of blocking on 4K HEVC thumbnail decoding.
        isSaving = false
        makeOverlays()
        guard let clip = clips.first else { return }
        if clip.cachedThumbnail() == nil { thumbnail = await clip.thumbnail() }
        await moveToPhotos()
    }

    // MARK: Photos

    /// Hands every new video over to Photos, one after another. What fails stays in the app and is tried again next time.
    private func moveToPhotos(quietly: Bool = false) async {
        let previous = moveTask
        let task = Task {
            await previous?.value
            let clips = await Task.detached(priority: .userInitiated) { Clip.all().filter(\.isPending) }.value
            var problem: Error?
            for clip in clips.reversed() {
                do { try await clip.moveToPhotos() } catch { problem = error }
            }
            if let problem, !quietly { message = "The video is safe under Rides, but it isn't in Photos. \(problem.localizedDescription)" }
        }
        moveTask = task
        await task.value
    }

    /// Makes a version with the overlay, in 3D or both, and adds it to Photos, next to the original.
    func export(_ clip: Clip, _ style: ExportStyle, video: RideVideo? = nil) {
        guard !exporting.contains(clip) else { return }
        clip.wantedExport = style
        if let video { pendingExportVideos[clip.id] = video }
        exporting.append(clip)
        makeOverlays()
    }

    /// Works through `exporting` while nothing is recording.
    private func makeOverlays() {
        guard !isRecording, !exporting.isEmpty, overlayTask?.isCancelled ?? true else { return }
        let previous = overlayTask
        overlayTask = Task {
            await previous?.value
            await moveTask?.value
            while !Task.isCancelled, let clip = exporting.first, await makeOverlay(clip) {
                clip.wantedExport = nil
                pendingExportVideos.removeValue(forKey: clip.id)
                exporting.removeAll { $0 == clip }
            }
            if !Task.isCancelled { overlayTask = nil }
        }
    }

    /// False if it was interrupted and has to be made later.
    private func makeOverlay(_ clip: Clip) async -> Bool {
        exportProgress = 0
        exportTimeLeft = TimeLeft()
        guard FileManager.default.fileExists(atPath: clip.folder.path) else { return true }  // deleted meanwhile
        let style = clip.wantedExport ?? ExportStyle()
        let cachedVideo: RideVideo? = pendingExportVideos[clip.id].flatMap { video in
            if let urlAsset = video.asset as? AVURLAsset, urlAsset.url == clip.cleanVideo, !clip.hasLocalVideo {
                return nil  // cleanVideo moved to Photos since Export was tapped
            }
            return video
        }
        do {
            if !FileManager.default.fileExists(atPath: clip.overlayVideo.path) {
                let lastPercent = OSAllocatedUnfairLock(initialState: -1)
                try await OverlayExporter.export(clip, video: cachedVideo, style: style) { progress in
                    let percent = Int((progress * 100).rounded(.down))
                    let shouldPublish = lastPercent.withLock { last -> Bool in
                        guard percent != last else { return false }
                        last = percent
                        return true
                    }
                    if shouldPublish {
                        Task { @MainActor [weak self] in
                            self?.exportProgress = progress
                            self?.exportTimeLeft.update(progress)
                        }
                    }
                }
            }
        } catch {
            // Stopped by a new recording or by leaving the app. Anything else won't fix itself.
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return false }
            if FileManager.default.fileExists(atPath: clip.folder.path) {
                message = "Couldn't export \(clip.title). \(error.localizedDescription)"
            }
            return true
        }
        do {
            try await PhotoLibrary.move(clip.overlayVideo, name: clip.title + style.name, besides: clip.photoID)
            try? FileManager.default.removeItem(at: clip.overlayVideo)
        } catch {
            message = "Couldn't add the video to Photos. It is in the Files app, under On My iPhone → FreerideCam. \(error.localizedDescription)"
        }
        return true
    }

    func refreshThumbnail() async {
        let latest = await Clip.loadAll().first
        thumbnail = await latest?.thumbnail()
    }
}

/// Keeps the app running for a moment after the user leaves it.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
