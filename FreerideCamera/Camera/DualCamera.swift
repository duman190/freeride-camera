import AVFoundation
import os

/// The back and the front camera at the same time, each recorded to its own file by the system's movie recorder.
/// One of them is the main one: zoom and focus act on it. Session work runs on `sessionQueue`.
final class DualCamera: NSObject, CameraSource, @unchecked Sendable {
    static var isSupported: Bool { devices != nil }

    let mediaQueue = DispatchQueue(label: "camera.media", qos: .userInteractive)
    var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onState: ((CameraState) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var onInterruption: (() -> Void)?
    let recordingSettings = RecordingSettings(video: nil, audio: nil)
    let isDual = true

    /// One camera with its preview and its recorder.
    private final class Side {
        let input: AVCaptureDeviceInput
        let preview: AVCaptureVideoPreviewLayer
        let output = AVCaptureMovieFileOutput()
        let formats: [VideoQuality: AVCaptureDevice.Format]
        let zoomOptions: [ZoomOption]
        let maxZoom: CGFloat
        var rotation: AVCaptureDevice.RotationCoordinator?
        var observations: [NSKeyValueObservation] = []
        var handlers: (onStart: @Sendable (CMTime) -> Void, onEnd: @Sendable (Error?) -> Void)?
        var device: AVCaptureDevice { input.device }

        init(input: AVCaptureDeviceInput, preview: AVCaptureVideoPreviewLayer) {
            self.input = input
            self.preview = preview
            let device = input.device
            formats = Dictionary(uniqueKeysWithValues: DualCamera.qualities.compactMap { quality in
                DeviceCamera.bestFormat(for: quality, on: device, withAnotherCamera: true).map { (quality, $0) }
            })
            zoomOptions = DeviceCamera.zoomOptions(of: device)
            maxZoom = DeviceCamera.maxZoom(of: device, options: zoomOptions)
        }
    }

    /// From the least to the most demanding.
    private static let qualities = [VideoQuality.Resolution.hd, .uhd].flatMap { size in
        [30, 60].flatMap { fps in [false, true].map { VideoQuality(resolution: size, fps: fps, hdr: $0) } }
    }

    private let log = Logger(subsystem: "FreerideCamera", category: "dual")
    private let sessionQueue = DispatchQueue(label: "camera.dual", qos: .userInteractive)
    private let session = AVCaptureMultiCamSession()
    private let backPreview: AVCaptureVideoPreviewLayer
    private let frontPreview: AVCaptureVideoPreviewLayer
    /// Keyed by whether it is the front camera.
    private var sides: [Bool: Side] = [:]
    private var wantsRunning = false
    private var orientationLocked = false
    private var state: CameraState
    private var lastPublishedState: CameraState?
    private let mainIsFront = OSAllocatedUnfairLock(initialState: false)
    /// Only the latest zoom of a pinch counts.
    private let pendingZoom = OSAllocatedUnfairLock(initialState: CGFloat?.none)

    init(quality: VideoQuality) {
        backPreview = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        frontPreview = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        state = CameraState(quality: quality)
        super.init()
        for preview in [backPreview, frontPreview] { preview.videoGravity = .resizeAspectFill }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(interruptionEnded), name: AVCaptureSession.interruptionEndedNotification, object: session)
        center.addObserver(self, selector: #selector(runtimeError), name: AVCaptureSession.runtimeErrorNotification, object: session)
        center.addObserver(self, selector: #selector(subjectChanged), name: AVCaptureDevice.subjectAreaDidChangeNotification, object: nil)
    }

    func previewLayer(front: Bool) -> CALayer { front ? frontPreview : backPreview }
    func usesMovieRecorder(for quality: VideoQuality) -> Bool { true }

    // MARK: Setup

    /// The back camera with the most lenses that can run next to the front one. The triple camera can't.
    private static let devices: (back: AVCaptureDevice, front: AVCaptureDevice)? = {
        guard AVCaptureMultiCamSession.isMultiCamSupported else { return nil }
        let back: [AVCaptureDevice.DeviceType] = [.builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let front: [AVCaptureDevice.DeviceType] = [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        let sets = AVCaptureDevice.DiscoverySession(deviceTypes: Array(Set(back + front)), mediaType: .video, position: .unspecified)
            .supportedMultiCamDeviceSets
        for back in back.compactMap({ AVCaptureDevice.default($0, for: .video, position: .back) }) {
            for front in front.compactMap({ AVCaptureDevice.default($0, for: .video, position: .front) })
            where sets.contains(where: { $0.contains(back) && $0.contains(front) }) {
                return (back, front)
            }
        }
        return nil
    }()

    /// The app has access to the camera by now: this mode is switched on from the running camera.
    func start() {
        sessionQueue.async {
            self.wantsRunning = true
            if self.sides.isEmpty { self.configure() }
            if !self.sides.isEmpty, !self.session.isRunning { self.session.startRunning() }
        }
    }

    func stop(then done: (@Sendable () -> Void)?) {
        sessionQueue.async {
            self.wantsRunning = false
            if self.session.isRunning { self.session.stopRunning() }
            done?()
        }
    }

    private func configure() {
        guard let devices = Self.devices else { return report(.unavailable("This iPhone can't film with both cameras at once.")) }
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        let microphone = DeviceCamera.microphone(for: session)
        if let microphone { session.addInputWithNoConnections(microphone) }
        let connected = connect(devices.back, front: false, microphone) && connect(devices.front, front: true, microphone)
        session.commitConfiguration()
        guard connected else {
            sides = [:]
            session.inputs.forEach(session.removeInput)
            session.outputs.forEach(session.removeOutput)
            return report(.unavailable("The cameras are in use."))
        }
        state.supportedQualities = Self.qualities.filter { quality in sides.values.allSatisfy { $0.formats[quality] != nil } }
        use(state.quality)
        for (front, side) in sides {
            zoom(side, to: 1 / side.device.displayVideoZoomFactorMultiplier, animated: false)  // the main lens
            observe(side, front: front)
        }
        showMain()
    }

    private func connect(_ device: AVCaptureDevice, front: Bool, _ microphone: AVCaptureDeviceInput?) -> Bool {
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
        session.addInputWithNoConnections(input)
        let side = Side(input: input, preview: front ? frontPreview : backPreview)
        guard session.canAddOutput(side.output),
              let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: device.position).first else { return false }
        session.addOutputWithNoConnections(side.output)
        // Written in pieces, so a crash or dead battery loses seconds rather than the whole run.
        side.output.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let video = AVCaptureConnection(inputPorts: [port], output: side.output)
        let preview = AVCaptureConnection(inputPort: port, videoPreviewLayer: side.preview)
        guard session.canAddConnection(video) else { return false }
        session.addConnection(video)
        guard session.canAddConnection(preview) else { return false }
        session.addConnection(preview)
        // Both videos get the sound.
        if let sound = microphone?.ports.first(where: { $0.mediaType == .audio }) {
            let audio = AVCaptureConnection(inputPorts: [sound], output: side.output)
            if session.canAddConnection(audio) { session.addConnection(audio) }
        }
        sides[front] = side
        return true
    }

    // MARK: Quality

    func setQuality(_ quality: VideoQuality) {
        sessionQueue.async {
            guard !self.sides.isEmpty else { return self.state.quality = quality }
            let zooms = self.sides.mapValues(\.device.videoZoomFactor)
            self.use(quality)
            for (front, side) in self.sides { self.zoom(side, to: zooms[front] ?? 1, animated: false) }
            self.updateRotation()
            self.publish()
        }
    }

    /// Films both with `wanted`, or with the best this phone can do with two cameras: older ones manage less.
    private func use(_ wanted: VideoQuality) {
        while let quality = wanted.closest(in: state.supportedQualities) {
            session.beginConfiguration()
            for (front, side) in sides { apply(quality, to: side, front: front) }
            session.commitConfiguration()
            state.quality = quality
            log.info("Both cameras in \(quality.resolution.rawValue) \(quality.fps), cost \(self.session.hardwareCost), pressure \(self.session.systemPressureCost)")
            if session.hardwareCost <= 1 { return }
            state.supportedQualities.removeAll { $0 == quality }
        }
        report(.unavailable("This iPhone can't film with both cameras at once."))
    }

    private func apply(_ quality: VideoQuality, to side: Side, front: Bool) {
        let device = side.device
        guard let format = side.formats[quality], (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        DeviceCamera.set(format, fps: quality.fps, on: device)
        if let connection = side.output.connection(with: .video) {
            DeviceCamera.prepare(connection, of: side.output, format: format, front: front)
        }
    }

    // MARK: Main camera

    /// The other camera becomes the main one. The recordings don't notice.
    func flip() {
        sessionQueue.async {
            guard !self.sides.isEmpty else { return }
            self.state.isFront.toggle()
            self.showMain()
        }
    }

    private var main: Side? { sides[state.isFront] }

    private func showMain() {
        guard let main else { return }
        mainIsFront.withLock { $0 = state.isFront }
        state.displayMultiplier = main.device.displayVideoZoomFactorMultiplier
        state.zoomOptions = main.zoomOptions
        state.maxZoom = main.maxZoom
        publish()
    }

    func setZoom(_ factor: CGFloat, animated: Bool) {
        if animated {
            pendingZoom.withLock { $0 = nil }
            return sessionQueue.async { self.main.map { self.zoom($0, to: factor, animated: true) } }
        }
        let isScheduled = pendingZoom.withLock { pending in
            defer { pending = factor }
            return pending != nil
        }
        guard !isScheduled else { return }
        sessionQueue.async {
            let latest = self.pendingZoom.withLock { pending in
                defer { pending = nil }
                return pending
            }
            if let latest, let main = self.main { self.zoom(main, to: latest, animated: false) }
        }
    }

    private func zoom(_ side: Side, to factor: CGFloat, animated: Bool) {
        DeviceCamera.zoom(side.device, to: factor, limit: side.maxZoom, animated: animated)
    }

    func focus(at point: CGPoint) {
        let front = mainIsFront.withLock { $0 }
        let devicePoint = (front ? frontPreview : backPreview).captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async { self.sides[front].map { DeviceCamera.focus($0.device, at: devicePoint, once: true) } }
    }

    // MARK: Rotation and zoom tracking

    private func observe(_ side: Side, front: Bool) {
        side.observations = [side.device.observe(\.videoZoomFactor, options: [.new]) { [weak self] device, _ in
            guard let self, self.mainIsFront.withLock({ $0 }) == front else { return }
            let zoom = device.videoZoomFactor
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mainIsFront.withLock({ $0 }) == front else { return }
                self.onZoom?(zoom)
            }
        }]
        let device = side.device, preview = side.preview
        // The coordinator reads the preview layer, so it is made on the main queue.
        DispatchQueue.main.async {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            let changed: () -> Void = { [weak self, weak coordinator] in
                guard let self, let coordinator else { return }
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                if let connection = preview.connection, connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                self.sessionQueue.async { self.updateRotation() }
            }
            let tokens = [
                coordinator.observe(\.videoRotationAngleForHorizonLevelCapture) { _, _ in DispatchQueue.main.async(execute: changed) },
                coordinator.observe(\.videoRotationAngleForHorizonLevelPreview) { _, _ in DispatchQueue.main.async(execute: changed) },
            ]
            self.sessionQueue.async {
                guard let side = self.sides[front] else { return }
                side.rotation = coordinator
                side.observations += tokens
            }
            changed()
        }
    }

    private func updateRotation() {
        guard !orientationLocked else { return }
        for (front, side) in sides {
            guard let rotation = side.rotation, let connection = side.output.connection(with: .video) else { continue }
            let capture = rotation.videoRotationAngleForHorizonLevelCapture
            guard connection.isVideoRotationAngleSupported(capture) else { continue }
            if connection.videoRotationAngle != capture { connection.videoRotationAngle = capture }
            if front == state.isFront {
                state.screenRotation = DeviceCamera.screenRotation(
                    capture: capture, preview: rotation.videoRotationAngleForHorizonLevelPreview, mirrored: front)
            }
        }
        publish()
    }

    func setOrientationLocked(_ locked: Bool) {
        sessionQueue.async {
            self.orientationLocked = locked
            self.updateRotation()
        }
    }

    // MARK: Recording

    func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                    onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
        sessionQueue.async {
            // Starting without a live connection raises an exception.
            guard self.session.isRunning, let side = self.sides[front], !side.output.isRecording, side.handlers == nil,
                  let connection = side.output.connection(with: .video), connection.isActive else {
                return onEnd(VideoRecorder.Failure.cannotWrite)
            }
            side.handlers = (onStart, onEnd)
            side.output.metadata = metadata
            side.output.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stopMovie(front: Bool) {
        sessionQueue.async { self.sides[front]?.output.stopRecording() }
    }

    private func side(of output: AVCaptureFileOutput) -> Side? { sides.values.first { $0.output === output } }

    // MARK: Notifications

    @objc private func subjectChanged(_ note: Notification) {
        sessionQueue.async {
            for side in self.sides.values where side.device == note.object as? AVCaptureDevice {
                DeviceCamera.focus(side.device, at: CGPoint(x: 0.5, y: 0.5), once: false)
            }
        }
    }

    @objc private func interrupted(_ note: Notification) {
        let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init)
        log.error("Interrupted, reason \(reason?.rawValue ?? 0)")
        DispatchQueue.main.async { self.onInterruption?() }
        // Two cameras heat the phone more than one.
        guard reason == .videoDeviceNotAvailableDueToSystemPressure else { return }
        sessionQueue.async { self.report(.unavailable("The iPhone is too hot to film with both cameras. Let it cool down, or use one.")) }
    }

    @objc private func interruptionEnded() {
        sessionQueue.async {
            guard !self.sides.isEmpty, self.state.problem != nil else { return }
            self.state.problem = nil
            self.publish()
        }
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
        if let main { state.zoom = main.device.videoZoomFactor }
        let current = state
        guard current != lastPublishedState else { return }
        lastPublishedState = current
        DispatchQueue.main.async { self.onState?(current) }
    }
}

extension DualCamera: AVCaptureFileOutputRecordingDelegate {
    @available(iOS 18.2, *)
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, startPTS: CMTime,
                    from connections: [AVCaptureConnection]) {
        let clock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        started(output, at: CMSyncConvertTime(startPTS, from: clock, to: CMClockGetHostTimeClock()))
    }

    /// Called instead before iOS 18.2.
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        started(output, at: CMClockGetTime(CMClockGetHostTimeClock()) - output.recordedDuration)
    }

    private func started(_ output: AVCaptureFileOutput, at time: CMTime) {
        sessionQueue.async { self.side(of: output)?.handlers?.onStart(time) }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let problem = DeviceCamera.problem(afterRecording: error)
        if let error { log.error("Recording ended: \(error)") }
        sessionQueue.async {
            guard let side = self.side(of: output) else { return }
            let handlers = side.handlers
            side.handlers = nil
            handlers?.onEnd(problem)
        }
    }
}
