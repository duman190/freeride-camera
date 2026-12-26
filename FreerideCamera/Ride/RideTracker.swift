import CoreLocation
import CoreMotion
import Observation

/// Turns GPS, motion and weather into the values shown on the HUD.
@MainActor @Observable
final class RideTracker: NSObject {
    private(set) var locationDenied = false
    private(set) var lastLocation: CLLocation?
    @ObservationIgnored var facingFront = false

    @ObservationIgnored private let hud: HUDEngine
    @ObservationIgnored private let manager = CLLocationManager()
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private let catalog = ResortCatalog.bundled
    @ObservationIgnored private var data = HUDData()
    @ObservationIgnored private var resort: Resort?
    @ObservationIgnored private var altitude: Double?
    @ObservationIgnored private var motionHeading: Double?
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
    }

    // MARK: Location

    private func update(with location: CLLocation) {
        guard location.horizontalAccuracy >= 0, location.timestamp.timeIntervalSinceNow > -10 else { return }
        lastLocation = location
        data.speedMPH = location.speed >= 0 ? Self.mph(location.speed) : nil

        #if targetEnvironment(simulator)
        let metres: Double? = SimulatedCamera.altitude ?? location.altitude  // simulated GPS has no altitude
        #else
        let metres: Double? = location.verticalAccuracy > 0 ? location.altitude : nil
        #endif
        if let metres {
            altitude = altitude.map { $0 + (metres - $0) * 0.5 } ?? metres
            data.altitudeFeet = Int((altitude! * 3.28084).rounded())
        }

        if location.horizontalAccuracy < 200 { updateResort(at: location.coordinate) }
        if motionHeading == nil, location.course >= 0, location.speed > 1 {
            data.heading = Int(location.course.rounded()) % 360
        }
        publish()
        refreshWeatherIfDue(at: location.coordinate)
    }

    private func updateResort(at coordinate: CLLocationCoordinate2D) {
        let found = catalog.resort(at: coordinate)
        if found !== resort {
            resort = found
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

    /// GPS can go quiet on a lift or in a gully. An old speed is wrong, so it goes blank.
    private func dropStaleSpeed() {
        guard let lastLocation, lastLocation.timestamp.timeIntervalSinceNow < -5, data.speedMPH != nil else { return }
        data.speedMPH = nil
        publish()
    }

    static func mph(_ metresPerSecond: Double) -> Int { Int((metresPerSecond * 2.236936).rounded()) }

    private func publish() { hud.update(data) }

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
        motion.startDeviceMotionUpdates(using: frame, to: .main) { [weak self] sample, _ in
            guard let rotation = sample?.attitude.rotationMatrix else { return }
            MainActor.assumeIsolated { self?.updateHeading(m31: rotation.m31, m32: rotation.m32) }
        }
    }

    private func updateHeading(m31: Double, m32: Double) {
        guard let target = Heading.camera(m31: m31, m32: m32, facingFront: facingFront) else { return }
        let heading = Heading.smooth(motionHeading, toward: target)
        motionHeading = heading
        let degrees = Int(heading.rounded()) % 360
        guard degrees != data.heading else { return }
        data.heading = degrees
        publish()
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
