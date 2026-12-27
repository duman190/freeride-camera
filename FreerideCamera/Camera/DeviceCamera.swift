import AVFoundation
import os

/// The iPhone's cameras. Session work runs on `sessionQueue`; frames arrive on `mediaQueue`.
final class DeviceCamera: NSObject, CameraSource, @unchecked Sendable {
    let mediaQueue = DispatchQueue(label: "camera.media", qos: .userInteractive)
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onState: ((CameraState) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onInterruption: (() -> Void)?
    func previewLayer(front: Bool) -> CALayer { preview }
    func usesMovieRecorder(for quality: VideoQuality) -> Bool { !quality.isHD }

    var recordingSettings: RecordingSettings {
        cachedRecordingSettings.withLock { $0 }
    }

    private struct DeviceCapabilities {
        let formats: [VideoQuality: AVCaptureDevice.Format]
        let supportedQualities: [VideoQuality]
        let displayMultiplier: CGFloat
        let zoomOptions: [ZoomOption]
        let maxZoom: CGFloat
    }

    private let log = Logger(subsystem: "FreerideCamera", category: "camera")
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInteractive)
    private let session = AVCaptureSession()
    private let preview: AVCaptureVideoPreviewLayer
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    /// Records 4K. The other two outputs serve HD, where the overlay is drawn while recording.
    private let movieOutput = AVCaptureMovieFileOutput()
    private var movieHandlers: (onStart: @Sendable (CMTime) -> Void, onEnd: @Sendable (Error?) -> Void)?
    private var videoInput: AVCaptureDeviceInput?
    private var cachedInputs: [Bool: AVCaptureDeviceInput] = [:]
    private var cachedCapabilities: [String: DeviceCapabilities] = [:]
    private var configured = false
    private var wantsRunning = false
    private var orientationLocked = false
    private var state: CameraState
    private var lastPublishedState: CameraState?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []

    /// Coalesces rapid pinch zoom gestures so `sessionQueue` never builds a backlog.
    private let zoomLock = OSAllocatedUnfairLock(initialState: (pending: CGFloat?.none, scheduled: false))
    private let publishedZoomLock = OSAllocatedUnfairLock(initialState: CGFloat(0))
    private let cachedRecordingSettings = OSAllocatedUnfairLock(initialState: RecordingSettings(video: nil, audio: nil))

    /// Starts with the front camera if `front`.
    init(quality: VideoQuality, front: Bool = false) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        state = CameraState(isFront: front, quality: quality)
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(runtimeError), name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(self, selector: #selector(subjectChanged), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
    }

    // MARK: Lifecycle

    func start() {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        // Fast path: skip async permission hops when already granted/determined so preview opens immediately.
        if videoStatus == .authorized && audioStatus != .notDetermined {
            let hasMic = audioStatus == .authorized
            sessionQueue.async {
                self.wantsRunning = true
                if !self.configured { self.configure(withAudio: hasMic) }
                if self.configured, !self.session.isRunning { self.session.startRunning() }
            }
            return
        }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                sessionQueue.async { self.report(.cameraDenied) }
                return
            }
            let hasMicrophone = await AVCaptureDevice.requestAccess(for: .audio)
            sessionQueue.async {
                self.wantsRunning = true
                if !self.configured { self.configure(withAudio: hasMicrophone) }
                if self.configured, !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func stop(then done: (@Sendable () -> Void)?) {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
            done?()
        }
    }

    private func configure(withAudio: Bool) {
        session.beginConfiguration()
        // Input priority lets activeFormat and frame duration updates happen directly without preset overrides.
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: mediaQueue)
        audioOutput.setSampleBufferDelegate(self, queue: mediaQueue)
        // Written in pieces, so a crash or dead battery loses seconds rather than the whole run.
        movieOutput.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        if withAudio, let microphone = Self.microphone(for: session) { session.addInput(microphone) }
        configured = useCamera(front: state.isFront)
        session.commitConfiguration()
        // Query recommendedVideoSettings after commitConfiguration so the active format & connections are live.
        if configured { refreshRecordingSettings() }
    }

    /// Nil without access. Add it to the session.
    static func microphone(for session: AVCaptureSession) -> AVCaptureDeviceInput? {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, let microphone = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) else { return nil }
        // Keep the rider's music playing while recording.
        session.automaticallyConfiguresApplicationAudioSession = false
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playAndRecord, mode: .videoRecording,
                               options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
        try? audio.setActive(true)
        return input
    }

    // MARK: Camera selection

    func flip() {
        sessionQueue.async {
            // Reset rear-camera lens correction before switching away (`F3`).
            if !self.state.isFront, let rear = self.videoInput?.device,
               rear.isGeometricDistortionCorrectionSupported, (try? rear.lockForConfiguration()) != nil {
                rear.isGeometricDistortionCorrectionEnabled = true
                rear.unlockForConfiguration()
            }
            self.state.isSteep = false
            self.session.beginConfiguration()
            let ok = self.useCamera(front: !self.state.isFront)
            self.session.commitConfiguration()
            if ok { self.refreshRecordingSettings() }
        }
    }

    func setSteep(_ enabled: Bool, stabilization: SteepStabilization) {
        sessionQueue.async {
            let wasSteep = self.state.isSteep
            let prevStab = self.state.steepStabilization
            self.state.steepStabilization = stabilization
            guard !self.state.isFront, let device = self.videoInput?.device else {
                self.state.isSteep = false
                self.publish()
                return
            }
            self.state.isSteep = enabled
            let caps = self.capabilities(for: device)
            guard let format = caps.formats[self.state.quality] else {
                self.publish()
                return
            }
            let needsReconfigure = enabled != wasSteep || (enabled && stabilization != prevStab)
            let savedZoom = device.videoZoomFactor
            if needsReconfigure {
                self.session.beginConfiguration()
                self.apply(self.state.quality, format: format, to: device)
                self.session.commitConfiguration()
            }
            if enabled {
                self.zoom(device, to: 1, animated: !wasSteep)
            } else if needsReconfigure {
                self.zoom(device, to: savedZoom, animated: false)
            }
            self.updateRotation()
            self.refreshRecordingSettings()
            self.publish()
        }
    }

    func setQuality(_ quality: VideoQuality) {
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            let caps = self.capabilities(for: device)
            guard let targetFormat = caps.formats[quality] else { return }
            let connection = self.videoConnection
            let desired = Self.captureSettings(
                steep: self.state.isSteep,
                stabilization: self.state.steepStabilization,
                isFront: self.state.isFront,
                supportsStandard: targetFormat.isVideoStabilizationModeSupported(.standard),
                supportsCinematic: targetFormat.isVideoStabilizationModeSupported(.cinematic))
            let currentStab = connection?.preferredVideoStabilizationMode

            // Fast path: changing 30 <-> 60 fps on the same activeFormat avoids a 600ms session reconfiguration.
            if device.activeFormat == targetFormat && (connection?.isVideoStabilizationSupported != true || currentStab == desired.stabilization) {
                if (try? device.lockForConfiguration()) != nil {
                    if device.isGeometricDistortionCorrectionSupported {
                        device.isGeometricDistortionCorrectionEnabled = desired.lensCorrection
                    }
                    let duration = CMTime(value: 1, timescale: CMTimeScale(quality.fps))
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                    device.unlockForConfiguration()
                }
                self.state.quality = quality
                self.state.previewLongSideFOV = Double(targetFormat.videoFieldOfView)
                self.refreshRecordingSettings()
                self.publish()
                return
            }

            let zoom = device.videoZoomFactor
            self.session.beginConfiguration()
            self.apply(quality, format: targetFormat, to: device)
            self.session.commitConfiguration()
            self.zoom(device, to: zoom, animated: false)
            self.updateRotation()  // a new output starts unturned
            self.refreshRecordingSettings()
            self.publish()
        }
    }

    /// The camera that spans the most lenses, so zooming moves between them seamlessly.
    private static func bestDevice(front: Bool) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = front
            ? [.builtInTrueDepthCamera, .builtInWideAngleCamera]
            : [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        return types.lazy.compactMap { AVCaptureDevice.default($0, for: .video, position: front ? .front : .back) }.first
    }

    private func input(for front: Bool) -> AVCaptureDeviceInput? {
        if let cached = cachedInputs[front] { return cached }
        guard let device = Self.bestDevice(front: front), let created = try? AVCaptureDeviceInput(device: device) else { return nil }
        cachedInputs[front] = created
        return created
    }

    private func capabilities(for device: AVCaptureDevice) -> DeviceCapabilities {
        if let cached = cachedCapabilities[device.uniqueID] { return cached }
        var formats: [VideoQuality: AVCaptureDevice.Format] = [:]
        var supported: [VideoQuality] = []
        for resolution in [VideoQuality.Resolution.hd, .uhd] {
            for hdr in [false, true] {
                let q30 = VideoQuality(resolution: resolution, fps: 30, hdr: hdr), q60 = VideoQuality(resolution: resolution, fps: 60, hdr: hdr)
                let f30 = Self.bestFormat(for: q30, on: device), f60 = Self.bestFormat(for: q60, on: device)
                // Share the 60 fps format for 30 fps when it has identical sensor/HDR/binning/stabilization quality,
                // enabling ~7ms 30 <-> 60 switches without tearing down the capture graph.
                let chosen30: AVCaptureDevice.Format? = {
                    guard let f30 else { return nil }
                    if let f60, Self.canShareFor30FPS(format60: f60, format30: f30) { return f60 }
                    return f30
                }()
                if let chosen30 { formats[q30] = chosen30; supported.append(q30) }
                if let f60 { formats[q60] = f60; supported.append(q60) }
            }
        }
        let zoomOptions = Self.zoomOptions(of: device)
        let caps = DeviceCapabilities(formats: formats, supportedQualities: supported,
                                      displayMultiplier: device.displayVideoZoomFactorMultiplier, zoomOptions: zoomOptions,
                                      maxZoom: Self.maxZoom(of: device, options: zoomOptions))
        cachedCapabilities[device.uniqueID] = caps
        return caps
    }

    static func zoomOptions(of device: AVCaptureDevice) -> [ZoomOption] {
        ZoomOption.options(
            switchOvers: device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) },
            sensorCrops: sensorCrops(of: device),
            multiplier: device.displayVideoZoomFactorMultiplier, maxFactor: device.maxAvailableVideoZoomFactor)
    }

    static func maxZoom(of device: AVCaptureDevice, options: [ZoomOption]) -> CGFloat {
        min(device.maxAvailableVideoZoomFactor, (options.last?.factor ?? 1) * 3)
    }

    private static func canShareFor30FPS(format60: AVCaptureDevice.Format, format30: AVCaptureDevice.Format) -> Bool {
        format60.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 60 }
            && format60.isVideoBinned == format30.isVideoBinned
            && format60.isVideoHDRSupported == format30.isVideoHDRSupported
            && format60.isVideoStabilizationModeSupported(.cinematic) == format30.isVideoStabilizationModeSupported(.cinematic)
            && isHDR(format60) == isHDR(format30)
            && abs(format60.videoFieldOfView - format30.videoFieldOfView) < 0.5
            && format60.secondaryNativeResolutionZoomFactors == format30.secondaryNativeResolutionZoomFactors
    }

    /// Call inside a session configuration.
    private func useCamera(front: Bool) -> Bool {
        guard let input = input(for: front) else {
            report(.unavailable("No camera is available."))
            return false
        }
        let device = input.device
        let previous = videoInput
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(input) else {
            if let previous { session.addInput(previous) }
            report(.unavailable("The camera is in use."))
            return false
        }
        session.addInput(input)
        videoInput = input
        state.isFront = front
        state.problem = nil

        let caps = capabilities(for: device)
        state.supportedQualities = caps.supportedQualities
        let quality = caps.supportedQualities.contains(state.quality) ? state.quality
            : caps.supportedQualities.last { $0.resolution == state.quality.resolution } ?? caps.supportedQualities.last ?? state.quality
        if let format = caps.formats[quality] {
            apply(quality, format: format, to: device)
        }

        state.displayMultiplier = caps.displayMultiplier
        state.zoomOptions = caps.zoomOptions
        state.maxZoom = caps.maxZoom
        // Open on the main lens, not on the ultra-wide.
        zoom(device, to: 1 / caps.displayMultiplier, animated: false)

        observe(device)
        log.info("Using \(device.localizedName), zooms \(self.state.zoomOptions.map { ZoomOption.text($0.display) })")
        publish()
        return true
    }

    /// 48-megapixel sensors can read their centre at full resolution: 2x on the main lens, 8x on a 4x telephoto.
    private static func sensorCrops(of device: AVCaptureDevice) -> [CGFloat] {
        func crops(_ device: AVCaptureDevice) -> [CGFloat] {
            var seen = Set<CGFloat>()
            for format in device.formats {
                for factor in format.secondaryNativeResolutionZoomFactors { seen.insert(factor) }
            }
            return Array(seen)
        }
        guard device.isVirtualDevice else { return crops(device) }
        let bases = [1] + device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        return zip(device.constituentDevices, bases).flatMap { lens, base in crops(lens).map { $0 * base } }
    }

    /// Whether `format` films in 10-bit HDR, as the Camera app does.
    private static func isHDR(_ format: AVCaptureDevice.Format) -> Bool {
        CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            && format.supportedColorSpaces.contains(.HLG_BT2020)
    }

    /// Not every format can be used while another camera films as well.
    static func bestFormat(for quality: VideoQuality, on device: AVCaptureDevice, withAnotherCamera: Bool = false) -> AVCaptureDevice.Format? {
        var best: AVCaptureDevice.Format?
        var bestRank: (Double, Int) = (.infinity, Int.max)
        for format in device.formats where !withAnotherCamera || format.isMultiCamSupported {
            let description = format.formatDescription
            let size = CMVideoFormatDescriptionGetDimensions(description)
            guard size.width == quality.longSide, size.height == quality.shortSide else { continue }
            let pixels = CMFormatDescriptionGetMediaSubType(description)
            guard quality.recordsHDR ? isHDR(format) : pixels == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || pixels == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { continue }
            var maxFPS = 0.0
            for range in format.videoSupportedFrameRateRanges where range.maxFrameRate > maxFPS {
                maxFPS = range.maxFrameRate
            }
            guard maxFPS >= Double(quality.fps) else { continue }
            // Slow-motion formats trade away image quality, so take the one with the least headroom.
            let rank = (maxFPS, format.isVideoStabilizationModeSupported(.cinematic) ? 0 : 1)
            if rank < bestRank {
                bestRank = rank
                best = format
            }
        }
        return best
    }

    /// Decided lens correction and stabilization settings (`F3`, `F9`).
    struct CaptureSettings: Equatable, Sendable {
        let lensCorrection: Bool
        let stabilization: AVCaptureVideoStabilizationMode
    }

    /// Pure decision function so every mode/camera combination is unit-testable in Simulator (`F9`).
    static func captureSettings(
        steep: Bool,
        stabilization: SteepStabilization,
        isFront: Bool,
        supportsStandard: Bool,
        supportsCinematic: Bool
    ) -> CaptureSettings {
        let mode: AVCaptureVideoStabilizationMode
        if steep && !isFront && stabilization == .standard {
            mode = supportsStandard ? .standard : .auto
        } else {
            mode = supportsCinematic ? .cinematic : .auto
        }
        return CaptureSettings(lensCorrection: true, stabilization: mode)
    }

    private static func preferredStabilization(format: AVCaptureDevice.Format, steep: Bool = false,
                                               stabilization: SteepStabilization = .standard, front: Bool = false) -> AVCaptureVideoStabilizationMode {
        captureSettings(
            steep: steep,
            stabilization: stabilization,
            isFront: front,
            supportsStandard: format.isVideoStabilizationModeSupported(.standard),
            supportsCinematic: format.isVideoStabilizationModeSupported(.cinematic)
        ).stabilization
    }

    /// Of the output that records at the current quality.
    private var videoConnection: AVCaptureConnection? {
        (state.quality.isHD ? videoOutput : movieOutput).connection(with: .video)
    }

    /// Only the outputs in use are attached, so the phone doesn't deliver 4K frames that nobody needs.
    private func attachOutputs(for quality: VideoQuality) {
        let live: [AVCaptureOutput] = [videoOutput, audioOutput]
        let wanted = quality.isHD ? live : [movieOutput]
        for output in session.outputs where !wanted.contains(output) { session.removeOutput(output) }
        for output in wanted where !session.outputs.contains(output) && session.canAddOutput(output) { session.addOutput(output) }
    }

    /// Call inside a session configuration.
    private func apply(_ quality: VideoQuality, format: AVCaptureDevice.Format, to device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        Self.set(format, fps: quality.fps, on: device)
        state.quality = quality
        state.previewLongSideFOV = Double(format.videoFieldOfView)
        attachOutputs(for: quality)
        if let connection = videoConnection {
            Self.prepare(connection, of: quality.isHD ? nil : movieOutput, format: format, front: state.isFront,
                         steep: state.isFront ? false : state.isSteep, stabilization: state.steepStabilization)
        }
    }

    /// `device` has to be locked. Always explicitly configures lens correction (`F3`).
    static func set(_ format: AVCaptureDevice.Format, fps: Int, on device: AVCaptureDevice) {
        if device.activeFormat != format { device.activeFormat = format }
        if device.isGeometricDistortionCorrectionSupported { device.isGeometricDistortionCorrectionEnabled = true }
        if isHDR(format) {
            device.activeColorSpace = .HLG_BT2020
        } else if format.supportedColorSpaces.contains(.sRGB) {
            device.activeColorSpace = .sRGB
        }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.isSubjectAreaChangeMonitoringEnabled = true
    }

    /// `recorder` is the movie output that `connection` feeds, if it does.
    static func prepare(_ connection: AVCaptureConnection, of recorder: AVCaptureMovieFileOutput?, format: AVCaptureDevice.Format, front: Bool,
                        steep: Bool = false, stabilization: SteepStabilization = .standard) {
        if let recorder, recorder.availableVideoCodecTypes.contains(.hevc) {
            // Everything else is left to the system, as in the Camera app.
            recorder.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
        }
        if connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = preferredStabilization(
                format: format, steep: steep, stabilization: stabilization, front: front)
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            // Selfie videos are saved the way the preview shows them.
            connection.isVideoMirrored = front
        }
    }

    // MARK: Rotation and zoom tracking

    private func observe(_ device: AVCaptureDevice) {
        observations = [device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            guard let self else { return }
            let zoom = device.videoZoomFactor
            let isSettled = !device.isRampingVideoZoom
            let shouldNotify = self.publishedZoomLock.withLock { last in
                if !isSettled && abs(zoom - last) < 0.005 { return false }
                if isSettled && zoom == last { return false }
                last = zoom
                return true
            }
            guard shouldNotify else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onZoom?(zoom)
            }
        }]
        // The coordinator reads the preview layer, so it is made on the main queue.
        DispatchQueue.main.async {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: self.preview)
            let changed: () -> Void = { [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let previewAngle = coordinator.videoRotationAngleForHorizonLevelPreview
                if self.preview.connection?.videoRotationAngle != previewAngle {
                    self.preview.connection?.videoRotationAngle = previewAngle
                }
                self.sessionQueue.async { self.updateRotation() }
            }
            let tokens = [
                coordinator.observe(\.videoRotationAngleForHorizonLevelCapture) { _, _ in DispatchQueue.main.async(execute: changed) },
                coordinator.observe(\.videoRotationAngleForHorizonLevelPreview) { _, _ in DispatchQueue.main.async(execute: changed) },
            ]
            self.sessionQueue.async {
                guard self.videoInput?.device == device else { return }
                self.rotation = coordinator
                self.observations += tokens
                self.updateRotation()
            }
            changed()
        }
    }

    private func updateRotation() {
        guard !orientationLocked, let rotation, let connection = videoConnection else { return }
        let capture = rotation.videoRotationAngleForHorizonLevelCapture
        guard connection.isVideoRotationAngleSupported(capture) else { return }
        var changedAngle = false
        if connection.videoRotationAngle != capture {
            connection.videoRotationAngle = capture
            changedAngle = true
        }
        let newRotation = Self.screenRotation(
            capture: capture, preview: rotation.videoRotationAngleForHorizonLevelPreview, mirrored: state.isFront)
        if changedAngle || state.screenRotation != newRotation {
            refreshRecordingSettings()
        }
        if state.screenRotation != newRotation {
            state.screenRotation = newRotation
            publish()
        }
    }

    /// Queries Apple's exact recommended HEVC & AAC settings on `sessionQueue` so recording start is instant & thread-safe.
    private func refreshRecordingSettings() {
        let video = videoOutput.connection(with: .video) == nil ? nil
            : videoOutput.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
        let audio = audioOutput.connection(with: .audio) == nil ? nil
            : audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
        cachedRecordingSettings.withLock { $0 = RecordingSettings(video: video, audio: audio) }
    }

    /// The front preview is mirrored, which reverses the turn.
    static func screenRotation(capture: CGFloat, preview: CGFloat, mirrored: Bool) -> Int {
        let turn = Int((mirrored ? capture - preview : preview - capture).rounded())
        return ((turn % 360) + 360) % 360
    }

    func setOrientationLocked(_ locked: Bool) {
        sessionQueue.async {
            self.orientationLocked = locked
            self.updateRotation()
        }
    }

    // MARK: 4K recording

    func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
        sessionQueue.async {
            // Starting without a live connection raises an exception.
            guard self.session.isRunning, !self.movieOutput.isRecording, self.movieHandlers == nil,
                  let connection = self.movieOutput.connection(with: .video), connection.isActive else {
                return onEnd(VideoRecorder.Failure.cannotWrite)
            }
            self.movieHandlers = (onStart, onEnd)
            self.movieOutput.metadata = metadata
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stopMovie(front: Bool) {
        sessionQueue.async { self.movieOutput.stopRecording() }
    }

    // MARK: Zoom and focus

    func setZoom(_ factor: CGFloat, animated: Bool) {
        if animated {
            zoomLock.withLock { $0.pending = nil }
            sessionQueue.async {
                guard let device = self.videoInput?.device else { return }
                self.zoom(device, to: factor, animated: true)
            }
            return
        }
        // Coalesce continuous pinch zoom updates so only the latest target runs on `sessionQueue`.
        let needsSchedule = zoomLock.withLock { state -> Bool in
            state.pending = factor
            if state.scheduled { return false }
            state.scheduled = true
            return true
        }
        guard needsSchedule else { return }
        sessionQueue.async {
            let target = self.zoomLock.withLock { state -> CGFloat? in
                state.scheduled = false
                defer { state.pending = nil }
                return state.pending
            }
            guard let target, let device = self.videoInput?.device else { return }
            self.zoom(device, to: target, animated: false)
        }
    }

    private func zoom(_ device: AVCaptureDevice, to factor: CGFloat, animated: Bool) {
        Self.zoom(device, to: factor, limit: state.maxZoom, animated: animated)
        state.zoom = device.videoZoomFactor
        publishedZoomLock.withLock { $0 = state.zoom }
    }

    static func zoom(_ device: AVCaptureDevice, to factor: CGFloat, limit: CGFloat, animated: Bool) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let target = max(device.minAvailableVideoZoomFactor, min(factor, max(limit, 1)))
        if animated {
            device.ramp(toVideoZoomFactor: target, withRate: 24)
        } else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            device.videoZoomFactor = target
        }
    }

    func focus(at point: CGPoint) {
        let devicePoint = preview.captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async { self.focus(devicePoint: devicePoint, once: true) }
    }

    private func focus(devicePoint: CGPoint, once: Bool) {
        if let device = videoInput?.device { Self.focus(device, at: devicePoint, once: once) }
    }

    static func focus(_ device: AVCaptureDevice, at devicePoint: CGPoint, once: Bool) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let focus: AVCaptureDevice.FocusMode = once ? .autoFocus : .continuousAutoFocus
        if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(focus) {
            device.focusPointOfInterest = devicePoint
            device.focusMode = focus
        }
        if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = devicePoint
            device.exposureMode = .continuousAutoExposure
        }
    }

    // MARK: Notifications

    @objc private func subjectChanged() {
        sessionQueue.async { self.focus(devicePoint: CGPoint(x: 0.5, y: 0.5), once: false) }
    }

    @objc private func interrupted() {
        DispatchQueue.main.async { self.onInterruption?() }
    }

    @objc private func runtimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
        log.error("Session error: \(String(describing: error))")
        DispatchQueue.main.async { self.onInterruption?() }
        sessionQueue.async {
            if error?.code == .mediaServicesWereReset, self.wantsRunning { self.session.startRunning() }
        }
    }

    private func report(_ problem: CameraState.Problem) {
        state.problem = problem
        publish()
    }

    private func publish() {
        if let device = videoInput?.device {
            state.zoom = device.videoZoomFactor
        }
        let current = state
        guard current != lastPublishedState else { return }
        lastPublishedState = current
        DispatchQueue.main.async { self.onState?(current) }
    }
}

extension DeviceCamera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onVideo?(pixels, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else {
            onAudio?(sampleBuffer)
        }
    }
}

extension DeviceCamera: AVCaptureFileOutputRecordingDelegate {
    @available(iOS 18.2, *)
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, startPTS: CMTime,
                    from connections: [AVCaptureConnection]) {
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        started(at: CMSyncConvertTime(startPTS, from: clock, to: CMClockGetHostTimeClock()))
    }

    /// Called instead before iOS 18.2.
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        started(at: CMClockGetTime(CMClockGetHostTimeClock()) - output.recordedDuration)
    }

    private func started(at time: CMTime) {
        sessionQueue.async { self.movieHandlers?.onStart(time) }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let problem = Self.problem(afterRecording: error)
        if let error { log.error("Recording ended: \(error)") }
        sessionQueue.async {
            let handlers = self.movieHandlers
            self.movieHandlers = nil
            handlers?.onEnd(problem)
        }
    }

    /// A full disk or an interruption also ends a recording with an error, but leaves a good file.
    static func problem(afterRecording error: Error?) -> Error? {
        let usable = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        return usable ? nil : error
    }
}
