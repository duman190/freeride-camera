import CoreGraphics
import CoreLocation
import Foundation

/// A ski resort with its map, stored in metres east (x) and north (y) of `center`.
final class Resort: Decodable, Sendable {
    struct Line {
        let name: String
        let points: [CGPoint]
        let bounds: CGRect
        /// Bowls and glades are mapped as outlines rather than as a line down the hill.
        var isArea: Bool { points.count > 3 && points.first == points.last }
    }

    let name: String
    let center: CLLocationCoordinate2D
    /// Compass bearing that points up the mountain. The map is turned so this is up, like a printed trail map.
    let uphillBearing: Double
    let boundary: [CGPoint]
    let lifts: [Line]
    let runs: [Line]
    /// Smallest box around every lift and run, in metres.
    let extent: CGRect

    private enum CodingKeys: String, CodingKey { case name, lat, lon, uphill, boundary, lifts, runs }
    private struct RawLine: Decodable { let n: String; let p: [Double] }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        center = CLLocationCoordinate2D(latitude: try c.decode(Double.self, forKey: .lat),
                                        longitude: try c.decode(Double.self, forKey: .lon))
        uphillBearing = try c.decode(Double.self, forKey: .uphill)
        boundary = Self.points(try c.decode([Double].self, forKey: .boundary))
        lifts = try c.decode([RawLine].self, forKey: .lifts).map(Self.line)
        runs = try c.decode([RawLine].self, forKey: .runs).map(Self.line)
        extent = (lifts + runs).reduce(CGRect.null) { $0.union($1.bounds) }
    }

    private static func points(_ flat: [Double]) -> [CGPoint] {
        stride(from: 0, to: flat.count - 1, by: 2).map { CGPoint(x: flat[$0], y: flat[$0 + 1]) }
    }

    private static func line(_ raw: RawLine) -> Line {
        let points = points(raw.p)
        let xs = points.map(\.x), ys = points.map(\.y)
        let bounds = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                            width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
        return Line(name: raw.n, points: points, bounds: bounds)
    }

    /// Metres east and north of the resort centre.
    func position(of coordinate: CLLocationCoordinate2D) -> CGPoint {
        let metresPerDegree = 111_320.0
        return CGPoint(
            x: (coordinate.longitude - center.longitude) * metresPerDegree * cos(center.latitude * .pi / 180),
            y: (coordinate.latitude - center.latitude) * metresPerDegree)
    }

    /// Zero inside the boundary, otherwise metres to its edge.
    func distanceOutside(_ point: CGPoint) -> CGFloat {
        Geometry.contains(boundary, point) ? 0 : Geometry.distance(from: point, to: boundary)
    }

    /// The named run being ridden: the nearest one within `tolerance` metres, else a bowl that contains the point.
    func run(at point: CGPoint, tolerance: CGFloat = 40) -> Line? {
        let near = runs.filter {
            !$0.name.isEmpty && $0.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
        let closest = near.map { ($0, Geometry.distance(from: point, to: $0.points)) }.min { $0.1 < $1.1 }
        if let closest, closest.1 <= tolerance { return closest.0 }
        return near.first { $0.isArea && Geometry.contains($0.points, point) }
    }
}

struct ResortCatalog {
    let resorts: [Resort]

    static let bundled: ResortCatalog = {
        struct File: Decodable { let resorts: [Resort] }
        guard let url = Bundle.main.url(forResource: "resorts", withExtension: "json"),
              let file = try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)) else {
            assertionFailure("resorts.json is missing or malformed")
            return ResortCatalog(resorts: [])
        }
        return ResortCatalog(resorts: file.resorts)
    }()

    /// The resort at `coordinate`. `margin` metres outside the boundary still count, which covers
    /// parking lots, base villages and GPS error.
    func resort(at coordinate: CLLocationCoordinate2D, margin: CGFloat = 600) -> Resort? {
        resorts.compactMap { resort -> (Resort, CGFloat, CGFloat)? in
            let point = resort.position(of: coordinate)
            let fromCenter = hypot(point.x, point.y)
            guard fromCenter < 25_000 else { return nil }
            let outside = resort.distanceOutside(point)
            guard outside <= margin else { return nil }
            // Neighbours can overlap; the closest lift or run settles it.
            let toTerrain = (resort.lifts + resort.runs)
                .map { Geometry.distance(from: point, to: $0.points) }.min() ?? fromCenter
            return (resort, outside, toTerrain)
        }
        .min { ($0.1, $0.2) < ($1.1, $1.2) }?.0
    }
}

enum Geometry {
    static func distance(from p: CGPoint, to line: [CGPoint]) -> CGFloat {
        guard let first = line.first else { return .infinity }
        guard line.count > 1 else { return hypot(p.x - first.x, p.y - first.y) }
        return zip(line, line.dropFirst()).reduce(CGFloat.infinity) { best, segment in
            let (a, b) = segment
            let dx = b.x - a.x, dy = b.y - a.y
            let length2 = dx * dx + dy * dy
            let t = length2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length2))
            return min(best, hypot(p.x - a.x - t * dx, p.y - a.y - t * dy))
        }
    }

    static func contains(_ ring: [CGPoint], _ p: CGPoint) -> Bool {
        guard var previous = ring.last else { return false }
        var inside = false
        for point in ring {
            if (point.y > p.y) != (previous.y > p.y),
               p.x < (previous.x - point.x) * (p.y - point.y) / (previous.y - point.y) + point.x {
                inside.toggle()
            }
            previous = point
        }
        return inside
    }
}
