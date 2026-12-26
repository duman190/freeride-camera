import AVFoundation
import os

/// The iPhone's cameras. Session work runs on `sessionQueue`; frames arrive on `mediaQueue`.
final class DeviceCamera: NSObject, CameraSource, @unchecked Sendable {
    let mediaQueue = DispatchQueue(label: "camera.media", qos: .userInteractive)
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onState: ((CameraState) -> Void)?
    var onInterruption: (() -> Void)?
    var previewLayer: CALayer { preview }
    var audioSettings: [String: Any]? {
        audioOutput.connection(with: .audio) == nil ? nil
            : audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
    }

    private let log = Logger(subsystem: "FreerideCamera", category: "camera")
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let preview: AVCaptureVideoPreviewLayer
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var configured = false
    private var wantsRunning = false
    private var orientationLocked = false
    private var state: CameraState
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []

    init(quality: VideoQuality) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        state = CameraState(quality: quality)
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(runtimeError), name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(self, selector: #selector(subjectChanged), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
    }

    // MARK: Lifecycle

    func start() {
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

    func stop() {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configure(withAudio: Bool) {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: mediaQueue)
        guard session.canAddOutput(videoOutput) else { return report(.unavailable("This camera can't record video.")) }
        session.addOutput(videoOutput)

        if withAudio, let microphone = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) {
            // Keep the rider's music playing while recording.
            session.automaticallyConfiguresApplicationAudioSession = false
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playAndRecord, mode: .videoRecording,
                                   options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
            try? audio.setActive(true)
            session.addInput(input)
            audioOutput.setSampleBufferDelegate(self, queue: mediaQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        }
        configured = useCamera(front: false)
    }

    // MARK: Camera selection

    func flip() {
        sessionQueue.async {
            self.session.beginConfiguration()
            _ = self.useCamera(front: !self.state.isFront)
            self.session.commitConfiguration()
        }
    }

    func setQuality(_ quality: VideoQuality) {
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            let zoom = device.videoZoomFactor
            self.session.beginConfiguration()
            self.apply(quality, to: device)
            self.session.commitConfiguration()
            self.zoom(device, to: zoom, animated: false)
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

    /// Call inside a session configuration.
    private func useCamera(front: Bool) -> Bool {
        guard let device = Self.bestDevice(front: front), let input = try? AVCaptureDeviceInput(device: device) else {
            report(.unavailable("No camera is available."))
            return false
        }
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

        let supported = [VideoQuality.Resolution.hd, .uhd].flatMap { resolution in
            [30, 60].map { VideoQuality(resolution: resolution, fps: $0) }
        }.filter { Self.format(for: $0, on: device) != nil }
        state.supportedQualities = supported
        let quality = supported.contains(state.quality) ? state.quality
            : supported.last { $0.resolution == state.quality.resolution } ?? supported.last ?? state.quality
        apply(quality, to: device)

        let multiplier = device.displayVideoZoomFactorMultiplier
        state.displayMultiplier = multiplier
        state.zoomOptions = ZoomOption.options(
            switchOvers: device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) },
            sensorCrops: Self.sensorCrops(of: device),
            multiplier: multiplier, maxFactor: device.maxAvailableVideoZoomFactor)
        state.maxZoom = min(device.maxAvailableVideoZoomFactor, (state.zoomOptions.last?.factor ?? 1) * 3)
        // Open on the main lens, not on the ultra-wide.
        zoom(device, to: 1 / multiplier, animated: false)

        observe(device)
        log.info("Using \(device.localizedName), zooms \(self.state.zoomOptions.map { ZoomOption.text($0.display) })")
        publish()
        return true
    }

    /// 48-megapixel sensors can read their centre at full resolution: 2x on the main lens, 8x on a 4x telephoto.
    private static func sensorCrops(of device: AVCaptureDevice) -> [CGFloat] {
        func crops(_ device: AVCaptureDevice) -> [CGFloat] {
            Array(Set(device.formats.flatMap(\.secondaryNativeResolutionZoomFactors)))
        }
        guard device.isVirtualDevice else { return crops(device) }
        let bases = [1] + device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        return zip(device.constituentDevices, bases).flatMap { lens, base in crops(lens).map { $0 * base } }
    }

    private static func format(for quality: VideoQuality, on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        device.formats.filter { format in
            let description = format.formatDescription
            let size = CMVideoFormatDescriptionGetDimensions(description)
            let pixels = CMFormatDescriptionGetMediaSubType(description)
            return size.width == quality.longSide && size.height == quality.shortSide
                && (pixels == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || pixels == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(quality.fps) }
        }
        // Slow-motion formats trade away image quality, so take the one with the least headroom.
        .min { a, b in
            func rank(_ f: AVCaptureDevice.Format) -> (Double, Int) {
                (f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0,
                 f.isVideoStabilizationModeSupported(.cinematic) ? 0 : 1)
            }
            return rank(a) < rank(b)
        }
    }

    private func apply(_ quality: VideoQuality, to device: AVCaptureDevice) {
        guard let format = Self.format(for: quality, on: device), (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        let duration = CMTime(value: 1, timescale: CMTimeScale(quality.fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.isSubjectAreaChangeMonitoringEnabled = true
        state.quality = quality

        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode =
                    format.isVideoStabilizationModeSupported(.cinematic) ? .cinematic : .auto
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    // MARK: Rotation and zoom tracking

    private func observe(_ device: AVCaptureDevice) {
        observations = [device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            self?.sessionQueue.async {
                guard let self, self.videoInput?.device == device else { return }
                self.state.zoom = device.videoZoomFactor
                self.publish()
            }
        }]
        // The coordinator reads the preview layer, so it is made on the main queue.
        DispatchQueue.main.async {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: self.preview)
            let changed: () -> Void = { [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                self.preview.connection?.videoRotationAngle = coordinator.videoRotationAngleForHorizonLevelPreview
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
        guard !orientationLocked, let rotation, let connection = videoOutput.connection(with: .video) else { return }
        let capture = rotation.videoRotationAngleForHorizonLevelCapture
        guard connection.isVideoRotationAngleSupported(capture) else { return }
        if connection.videoRotationAngle != capture { connection.videoRotationAngle = capture }
        state.screenRotation = Self.screenRotation(
            capture: capture, preview: rotation.videoRotationAngleForHorizonLevelPreview, mirrored: state.isFront)
        publish()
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

    // MARK: Zoom and focus

    func setZoom(_ factor: CGFloat, animated: Bool) {
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            self.zoom(device, to: factor, animated: animated)
        }
    }

    private func zoom(_ device: AVCaptureDevice, to factor: CGFloat, animated: Bool) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let target = max(device.minAvailableVideoZoomFactor, min(factor, max(state.maxZoom, 1)))
        if animated {
            device.ramp(toVideoZoomFactor: target, withRate: 16)
        } else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            device.videoZoomFactor = target
        }
        state.zoom = device.videoZoomFactor
    }

    func focus(at point: CGPoint) {
        let devicePoint = preview.captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async { self.focus(devicePoint: devicePoint, once: true) }
    }

    private func focus(devicePoint: CGPoint, once: Bool) {
        guard let device = videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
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
        let state = state
        DispatchQueue.main.async { self.onState?(state) }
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
