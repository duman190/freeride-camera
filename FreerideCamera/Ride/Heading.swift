import CoreMotion
import Foundation

/// Compass heading of the direction the active camera looks, however the phone is held.
enum Heading {
    /// `m31` and `m32` are the device's z axis (out of the screen) along north and west, in an
    /// `x…NorthZVertical` frame. Returns nil when the camera points almost straight up or down.
    static func camera(m31: Double, m32: Double, facingFront: Bool) -> Double? {
        guard hypot(m31, m32) > 0.15 else { return nil }
        // The rear camera looks along -z, the front one along +z.
        let north = facingFront ? m31 : -m31
        let east = facingFront ? -m32 : m32
        return normalized(atan2(east, north) * 180 / .pi)
    }

    static func normalized(_ degrees: Double) -> Double {
        let r = degrees.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
    }

    /// Moves `current` part of the way to `target` by the short way round.
    static func smooth(_ current: Double?, toward target: Double, by fraction: Double = 0.35) -> Double {
        guard let current else { return target }
        let delta = normalized(target - current + 180) - 180
        return normalized(current + delta * fraction)
    }

    static func cardinal(_ degrees: Double) -> String {
        ["N", "NE", "E", "SE", "S", "SW", "W", "NW"][Int((normalized(degrees) / 45).rounded()) % 8]
    }
}
