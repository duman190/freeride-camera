import Foundation

/// Steadies GPS altitude. The first fixes after launch can be hundreds of feet off, so nothing is shown
/// until three in a row agree, and a later jump has to prove itself the same way.
struct AltitudeFilter {
    private(set) var metres: Double?
    private var candidates: [Double] = []

    private static let agreement = 15.0  // metres between neighbouring fixes, a second apart
    private static let needed = 3

    mutating func add(_ altitude: Double, accuracy: Double) {
        guard accuracy > 0, accuracy <= 25 else { return }
        if let current = metres, abs(altitude - current) <= Self.agreement * 2 {
            metres = current + (altitude - current) * 0.5
            candidates = []
            return
        }
        if let last = candidates.last, abs(altitude - last) > Self.agreement { candidates = [] }
        candidates.append(altitude)
        if candidates.count >= Self.needed {
            metres = altitude
            candidates = []
        }
    }
}
