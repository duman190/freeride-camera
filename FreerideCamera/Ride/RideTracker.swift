import CoreLocation
import CoreMotion
import Observation
import os

/// Turns GPS, motion and weather into the values shown on the HUD.
@MainActor @Observable
final class RideTracker: NSObject {
    private(set) var locationDenied = false
    @ObservationIgnored private(set) var lastLocation: CLLocation?
    @ObservationIgnored var facingFront: Bool {
        get { motionState.withLock { $0.facingFront } }
        set {
            let turned = motionState.withLock { state in
                guard state.facingFront != newValue else { return false }
                state.facingFront = newValue
                // Turn at once rather than sweeping round through the smoothing.
                state.smoothedHeading = state.smoothedHeading.map { Heading.normalized($0 + 180) }
                state.lastDegrees = nil
                return true
            }
            guard turned else { return }
            data = data.seen(byFront: newValue)
            publish()
        }
    }

    private struct MotionState {
        var facingFront = false
        var smoothedHeading: Double?
        var lastDegrees: Int?
        /// Active only while aiming in `S` mode before recording; nil costs zero extra work (`F7`).
        var gravityHandler: (@Sendable (HorizonGuide.Gravity) -> Void)?
    }

    func setGravityHandler(_ handler: (@Sendable (HorizonGuide.Gravity) -> Void)?) {
        motionState.withLock { $0.gravityHandler = handler }
    }

    @ObservationIgnored let history = RideHistory()
    @ObservationIgnored private let hud: HUDEngine
    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "ride.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    @ObservationIgnored private let motionState = OSAllocatedUnfairLock(initialState: MotionState())
    @ObservationIgnored private var catalog: ResortCatalog?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private var data = HUDData()
    @ObservationIgnored private var lastPublished: HUDData?
    @ObservationIgnored private var resort: Resort?
    @ObservationIgnored private var altitude = AltitudeFilter()
    @ObservationIgnored private var terrain: Terrain?
    @ObservationIgnored private var slope = SlopeMeter()
    @ObservationIgnored private var weatherDue = Date.distantPast
    @ObservationIgnored private var weatherTask: Task<Void, Never>?
    @ObservationIgnored private var staleTimer: Timer?

    init(hud: HUDEngine) {
        self.hud = hud
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        Task { await history.load() }
        // Load resorts.json off the main thread so cold launch never stalls.
        catalogTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { ResortCatalog.bundled }.value
            guard let self else { return }
            self.catalog = loaded
            if let loc = self.lastLocation, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy < 200 {
                self.updateResort(at: loc.coordinate)
                self.publish()
                self.refreshWeatherIfDue(at: loc.coordinate)
            }
        }
    }

    func start() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
        startMotion()
        staleTimer?.invalidate()
        staleTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropStaleSpeed() }
        }
    }

    func stop() {
        manager.stopUpdatingLocation()
        motion.stopDeviceMotionUpdates()
        staleTimer?.invalidate()
        history.finish()
    }

    // MARK: Location

    private func update(with location: CLLocation) {
        guard location.horizontalAccuracy >= 0, location.timestamp.timeIntervalSinceNow > -10 else { return }
        lastLocation = location
        data.speedMPH = location.speed >= 0 ? Self.mph(location.speed) : nil

        #if targetEnvironment(simulator)
        altitude.add(SimulatedCamera.altitude ?? location.altitude, accuracy: 5)  // simulated GPS has no altitude
        #else
        altitude.add(location.altitude, accuracy: location.verticalAccuracy)
        #endif
        data.altitudeFeet = altitude.metres.map { Int(($0 * 3.28084).rounded()) }

        if location.horizontalAccuracy < 200 { updateResort(at: location.coordinate) }
        updateSlope(location)
        addToHistory(location)
        let hasMotionHeading = motionState.withLock { $0.smoothedHeading != nil }
        if !hasMotionHeading, location.course >= 0, location.speed > 1 {
            data.heading = Int(location.course.rounded()) % 360
        }
        publish()
        refreshWeatherIfDue(at: location.coordinate)
    }

    private func updateSlope(_ location: CLLocation) {
        guard let map = data.map, location.horizontalAccuracy <= 30 else { return data.slope = nil }
        #if targetEnvironment(simulator)
        let accuracy = -1.0
        #else
        let accuracy = location.verticalAccuracy
        #endif
        data.slope = slope.add(.init(time: location.timestamp, position: map.position, altitude: location.altitude, accuracy: accuracy), on: terrain)
    }

    private func loadTerrain(of resort: Resort?) {
        terrain = nil
        slope = SlopeMeter()
        guard let resort else { return }
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { Terrain.load(resort: resort.name) }.value
            if resort === self.resort { terrain = loaded }
        }
    }

    /// Only good fixes inside the resort count, so the drive up the mountain and GPS glitches stay out of the records.
    private func addToHistory(_ location: CLLocation) {
        guard let map = data.map, let metres = altitude.metres, location.speed >= 0, location.speedAccuracy <= 3,
              location.horizontalAccuracy <= 30, map.resort.contains(map.position) else { return }
        history.add(.init(time: location.timestamp, resort: map.resort.name, trail: map.run, altitude: metres, speed: location.speed,
                          slope: data.slope))
    }

    private func updateResort(at coordinate: CLLocationCoordinate2D) {
        guard let catalog else { return }
        let found = catalog.resort(at: coordinate)
        if found !== resort {
            resort = found
            loadTerrain(of: found)
            data.weather = nil
            weatherTask?.cancel()
            weatherTask = nil
            weatherDue = .distantPast
        }
        data.resortName = found?.name
        data.map = found.map { resort in
            let position = resort.position(of: coordinate)
            return HUDData.Map(resort: resort, position: position, run: resort.run(at: position)?.name)
        }
    }

    /// GPS can go quiet on a lift or in a gully. An old speed or slope is wrong, so it goes blank.
    private func dropStaleSpeed() {
        guard let lastLocation, lastLocation.timestamp.timeIntervalSinceNow < -5,
              data.speedMPH != nil || data.slope != nil else { return }
        data.speedMPH = nil
        data.slope = nil
        publish()
    }

    static func mph(_ metresPerSecond: Double) -> Int { Int((metresPerSecond * 2.236936).rounded()) }

    private func publish() {
        guard data != lastPublished else { return }
        lastPublished = data
        hud.update(data)
    }

    // MARK: Compass

    private func startMotion() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        let available = CMMotionManager.availableAttitudeReferenceFrames()
        let authorized = [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus)
        // True north needs a location; magnetic north is the fallback.
        let frame: CMAttitudeReferenceFrame = authorized && available.contains(.xTrueNorthZVertical)
            ? .xTrueNorthZVertical : .xMagneticNorthZVertical
        guard available.contains(frame) else { return }
        motion.deviceMotionUpdateInterval = 1 / 15
        motion.showsDeviceMovementDisplay = true
        // Deliver motion on a background queue; only wake the main thread when heading actually changes or the S guide is active.
        motion.startDeviceMotionUpdates(using: frame, to: motionQueue) { [weak self] sample, _ in
            guard let self, let sample else { return }
            let rotation = sample.attitude.rotationMatrix
            let (changed, gravityHandler): ((degrees: Int, front: Bool)?, (@Sendable (HorizonGuide.Gravity) -> Void)?) = self.motionState.withLock { state in
                let handler = state.gravityHandler
                guard let target = Heading.camera(m31: rotation.m31, m32: rotation.m32, facingFront: state.facingFront) else { return (nil, handler) }
                let heading = Heading.smooth(state.smoothedHeading, toward: target)
                state.smoothedHeading = heading
                let degrees = Int(heading.rounded()) % 360
                guard degrees != state.lastDegrees else { return (nil, handler) }
                state.lastDegrees = degrees
                return ((degrees, state.facingFront), handler)
            }
            if let gravityHandler {
                let g = sample.gravity
                gravityHandler(HorizonGuide.Gravity(x: g.x, y: g.y, z: g.z))
            }
            if let changed {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.data.heading != changed.degrees || self.data.headingIsFront != changed.front else { return }
                    self.data.heading = changed.degrees
                    self.data.headingIsFront = changed.front
                    self.publish()
                }
            }
        }
    }

    // MARK: Weather

    private func refreshWeatherIfDue(at coordinate: CLLocationCoordinate2D) {
        guard weatherTask == nil, Date.now >= weatherDue else { return }
        let resort = resort
        let cacheKey = resort.map { "weather.\($0.name)" }
        if data.weather == nil, let cacheKey, let saved = SavedWeather.load(cacheKey) {
            data.weather = saved
            publish()
        }
        weatherTask = Task {
            let report = try? await WeatherService.fetch(at: resort?.center ?? coordinate)
            guard !Task.isCancelled else { return }
            weatherTask = nil
            weatherDue = .now + (report == nil ? 60 : 15 * 60)
            if let report {
                data.weather = report
                if let cacheKey { SavedWeather.save(report, cacheKey) }
                publish()
            }
        }
    }
}

/// The last report per resort, so weather survives relaunching without signal.
private struct SavedWeather: Codable {
    let report: WeatherReport
    let date: Date

    static func load(_ key: String) -> WeatherReport? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(SavedWeather.self, from: data),
              saved.date.timeIntervalSinceNow > -4 * 3600 else { return nil }
        return saved.report
    }

    static func save(_ report: WeatherReport, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(SavedWeather(report: report, date: .now)), forKey: key)
    }
}

extension RideTracker: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        MainActor.assumeIsolated { update(with: location) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            locationDenied = status == .denied || status == .restricted
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.manager.startUpdatingLocation()
                // Restart so the compass can use true north.
                if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
                startMotion()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
