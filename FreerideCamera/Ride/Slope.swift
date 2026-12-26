import CoreGraphics
import Foundation

/// Heights of the ground around a resort on a 10 m grid. `Tools/build_terrain.py` makes the files.
final class Terrain: Sendable {
    private let cell: Double
    /// Centre of the south-west cell, in metres from the resort centre.
    private let origin: CGPoint
    private let columns: Int
    private let rows: Int
    private let decimetres: [Int32]

    static func load(resort name: String) -> Terrain? {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        guard let url = Bundle.main.url(forResource: key, withExtension: "terrain"),
              let data = try? Data(contentsOf: url) else { return nil }
        return Terrain(data: data)
    }

    init?(data: Data) {
        guard data.count > 28, data.prefix(4) == Data("TER1".utf8) else { return nil }
        func word(_ offset: Int) -> UInt32 { data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) } }
        cell = Double(Float(bitPattern: word(4)))
        origin = CGPoint(x: Double(Float(bitPattern: word(8))) + cell / 2, y: Double(Float(bitPattern: word(12))) + cell / 2)
        let base = Int32(bitPattern: word(16))
        columns = Int(word(20))
        rows = Int(word(24))
        let count = columns * rows
        guard cell > 0, columns > 2, rows > 2, count < 10_000_000,
              let body = try? (data.dropFirst(28) as NSData).decompressed(using: .zlib) as Data, body.count == count * 2 else { return nil }
        var heights = [Int32](repeating: 0, count: count)
        let columns = columns
        body.withUnsafeBytes { bytes in
            heights.withUnsafeMutableBufferPointer { heights in
                for i in 0..<count {
                    let code = Int32(bytes[i]) | Int32(bytes[count + i]) << 8
                    let left = i % columns > 0 ? heights[i - 1] : base
                    let below = i >= columns ? heights[i - columns] : base
                    let corner = i % columns > 0 && i >= columns ? heights[i - columns - 1] : base
                    heights[i] = (code & 1 == 0 ? code / 2 : -(code + 1) / 2) + left + below - corner
                }
            }
        }
        decimetres = heights
    }

    /// Metres above sea level, or nil off the map.
    func height(at point: CGPoint) -> Double? {
        let x = (point.x - origin.x) / cell, y = (point.y - origin.y) / cell
        guard x >= 0, y >= 0, x < Double(columns - 1), y < Double(rows - 1) else { return nil }
        let column = Int(x), row = Int(y), u = x - Double(column), v = y - Double(row)
        func value(_ c: Int, _ r: Int) -> Double { Double(decimetres[(row + r) * columns + column + c]) / 10 }
        let south = value(0, 0) * (1 - u) + value(1, 0) * u
        let north = value(0, 1) * (1 - u) + value(1, 1) * u
        return south * (1 - v) + north * v
    }

    /// Metres of drop per metre towards east (dx) and north (dy). It points down the fall line.
    func descent(at point: CGPoint) -> CGVector? {
        guard let east = height(at: CGPoint(x: point.x + cell, y: point.y)), let west = height(at: CGPoint(x: point.x - cell, y: point.y)),
              let north = height(at: CGPoint(x: point.x, y: point.y + cell)), let south = height(at: CGPoint(x: point.x, y: point.y - cell))
        else { return nil }
        return CGVector(dx: (west - east) / (2 * cell), dy: (south - north) / (2 * cell))
    }
}

/// How steep the slope under the rider is, straight down the fall line, in degrees.
///
/// The height map gives the whole slope, also when standing still or crossing it. The drop measured over the last few
/// seconds says how steep it really is in the direction of travel, and corrects the map in that direction only.
struct SlopeMeter {
    struct Fix {
        var time: Date
        var position: CGPoint
        /// Metres, and how far off they may be. Negative when unknown.
        var altitude: Double
        var accuracy: Double
    }

    private var recent: [Fix] = []
    private var steepness: Double?

    /// Long enough for GPS noise to matter little, short enough to be about the same slope.
    private static let distance = 25.0
    private static let longest: TimeInterval = 8
    /// A larger disagreement (about 17°) is a lift or a GPS glitch.
    private static let believable = 0.3

    mutating func add(_ fix: Fix, on terrain: Terrain?) -> Int? {
        if let last = recent.last {
            let gap = fix.time.timeIntervalSince(last.time)
            if gap <= 0 || gap > 5 { self = SlopeMeter() }
        }
        recent.append(fix)
        recent.removeAll { fix.time.timeIntervalSince($0.time) > Self.longest }
        guard let terrain, var descent = terrain.descent(at: fix.position) else {
            steepness = nil
            return nil
        }
        if let correction = correction(for: fix, on: terrain) {
            descent.dx += correction.dx
            descent.dy += correction.dy
        }
        let target = hypot(descent.dx, descent.dy)
        let shown = steepness.map { $0 + (target - $0) * 0.6 } ?? target
        steepness = shown
        return Int((atan(shown) * 180 / .pi).rounded())
    }

    /// The part of the difference between the measured and the mapped drop that is worth believing.
    private func correction(for fix: Fix, on terrain: Terrain) -> CGVector? {
        // The newest fix that is far enough away.
        guard let start = recent.last(where: { hypot(fix.position.x - $0.position.x, fix.position.y - $0.position.y) >= Self.distance }),
              start.accuracy > 0, fix.accuracy > 0,
              let from = terrain.height(at: start.position), let to = terrain.height(at: fix.position) else { return nil }
        let accuracy = max(start.accuracy, fix.accuracy)
        let trust = accuracy <= 6 ? 0.5 : accuracy <= 12 ? 0.25 : 0
        let x = fix.position.x - start.position.x, y = fix.position.y - start.position.y
        let length = hypot(x, y)
        let difference = ((start.altitude - fix.altitude) - (from - to)) / length
        guard trust > 0, abs(difference) < Self.believable else { return nil }
        return CGVector(dx: x / length * difference * trust, dy: y / length * difference * trust)
    }
}
