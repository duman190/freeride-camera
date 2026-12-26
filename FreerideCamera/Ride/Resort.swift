import CoreGraphics
import CoreLocation
import Foundation

/// A ski resort with its map, stored in metres east (x) and north (y) of `center`.
final class Resort: Decodable, Sendable {
    struct Line: Sendable {
        let name: String
        let points: [CGPoint]
        let bounds: CGRect
        /// Bowls and glades are mapped as outlines rather than as a line down the hill.
        let isArea: Bool

        init(name: String, points: [CGPoint], bounds: CGRect) {
            self.name = name
            self.points = points
            self.bounds = bounds
            self.isArea = points.count > 3 && points.first == points.last
        }
    }

    let name: String
    let center: CLLocationCoordinate2D
    /// Compass bearing that points up the mountain. The map is turned so this is up, like a printed trail map.
    let uphillBearing: Double
    let boundary: [CGPoint]
    let boundaryBounds: CGRect
    let lifts: [Line]
    let runs: [Line]
    /// Smallest box around every lift and run, in metres.
    let extent: CGRect
    /// Smallest box around every lift and run after turning uphill, cached for map rendering.
    let turnedBounds: CGRect
    private let metresPerLon: Double

    private enum CodingKeys: String, CodingKey { case name, lat, lon, uphill, boundary, lifts, runs }
    private struct RawLine: Decodable { let n: String; let p: [Double] }

    init(name: String, center: CLLocationCoordinate2D, uphillBearing: Double,
         boundary: [CGPoint], boundaryBounds: CGRect, lifts: [Line], runs: [Line],
         extent: CGRect, turnedBounds: CGRect) {
        self.name = name
        self.center = center
        self.uphillBearing = uphillBearing
        self.boundary = boundary
        self.boundaryBounds = boundaryBounds
        self.lifts = lifts
        self.runs = runs
        self.extent = extent
        self.turnedBounds = turnedBounds
        self.metresPerLon = 111_320.0 * cos(center.latitude * .pi / 180)
    }

    convenience init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        let center = CLLocationCoordinate2D(latitude: try c.decode(Double.self, forKey: .lat),
                                            longitude: try c.decode(Double.self, forKey: .lon))
        let uphillBearing = try c.decode(Double.self, forKey: .uphill)
        let (boundary, boundaryBounds) = Self.pointsAndBounds(try c.decode([Double].self, forKey: .boundary))
        let lifts = try c.decode([RawLine].self, forKey: .lifts).map(Self.line)
        let runs = try c.decode([RawLine].self, forKey: .runs).map(Self.line)
        let extent = Self.computeExtent(lifts: lifts, runs: runs)
        let turnedBounds = Self.computeTurnedBounds(lifts: lifts, runs: runs, uphillBearing: uphillBearing)
        self.init(name: name, center: center, uphillBearing: uphillBearing,
                  boundary: boundary, boundaryBounds: boundaryBounds,
                  lifts: lifts, runs: runs, extent: extent, turnedBounds: turnedBounds)
    }

    private static func pointsAndBounds(_ flat: [Double]) -> ([CGPoint], CGRect) {
        let count = flat.count / 2
        guard count > 0 else { return ([], .zero) }
        var pts: [CGPoint] = []
        pts.reserveCapacity(count)
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        var i = 0
        while i + 1 < flat.count {
            let x = CGFloat(flat[i]), y = CGFloat(flat[i + 1])
            pts.append(CGPoint(x: x, y: y))
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
            i += 2
        }
        return (pts, CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
    }

    private static func line(_ raw: RawLine) -> Line {
        let (pts, bounds) = pointsAndBounds(raw.p)
        return Line(name: raw.n, points: pts, bounds: bounds)
    }

    fileprivate static func computeExtent(lifts: [Line], runs: [Line]) -> CGRect {
        var box = CGRect.null
        for l in lifts where !l.points.isEmpty { box = box.union(l.bounds) }
        for r in runs where !r.points.isEmpty { box = box.union(r.bounds) }
        return box
    }

    fileprivate static func computeTurnedBounds(lifts: [Line], runs: [Line], uphillBearing: Double) -> CGRect {
        let angle = CGFloat(uphillBearing) * .pi / 180
        let cosA = cos(angle), sinA = sin(angle)
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        func scan(_ lines: [Line]) {
            for line in lines {
                for p in line.points {
                    let rx = p.x * cosA - p.y * sinA
                    let ry = p.x * sinA + p.y * cosA
                    if rx < minX { minX = rx }
                    if rx > maxX { maxX = rx }
                    if ry < minY { minY = ry }
                    if ry > maxY { maxY = ry }
                }
            }
        }
        scan(lifts)
        scan(runs)
        guard minX.isFinite else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    /// Metres east and north of the resort centre.
    func position(of coordinate: CLLocationCoordinate2D) -> CGPoint {
        CGPoint(
            x: (coordinate.longitude - center.longitude) * metresPerLon,
            y: (coordinate.latitude - center.latitude) * 111_320.0)
    }

    /// Fast containment check using cached bounding box before polygon ray-casting.
    func contains(_ point: CGPoint) -> Bool {
        boundaryBounds.contains(point) && Geometry.contains(boundary, point)
    }

    /// Zero inside the boundary, otherwise metres to its edge.
    func distanceOutside(_ point: CGPoint) -> CGFloat {
        contains(point) ? 0 : Geometry.distance(from: point, to: boundary)
    }

    /// Closest squared distance to any lift or run, pruned by line bounding boxes.
    func terrainDistanceSquared(from point: CGPoint, upperBound: CGFloat) -> CGFloat {
        var best = upperBound
        for line in lifts {
            if Geometry.distanceSquared(from: point, to: line.bounds) < best {
                let d2 = Geometry.distanceSquared(from: point, to: line.points)
                if d2 < best { best = d2 }
            }
        }
        for line in runs {
            if Geometry.distanceSquared(from: point, to: line.bounds) < best {
                let d2 = Geometry.distanceSquared(from: point, to: line.points)
                if d2 < best { best = d2 }
            }
        }
        return best
    }

    /// The named run being ridden: the nearest one within `tolerance` metres, else a bowl that contains the point.
    func run(at point: CGPoint, tolerance: CGFloat = 40) -> Line? {
        let tolSq = tolerance * tolerance
        var bestLine: Line?
        var bestDistSq = tolSq
        var containingArea: Line?

        for line in runs where !line.name.isEmpty {
            let b = line.bounds
            if point.x < b.minX - tolerance || point.x > b.maxX + tolerance
                || point.y < b.minY - tolerance || point.y > b.maxY + tolerance {
                continue
            }
            let d2 = Geometry.distanceSquared(from: point, to: line.points)
            // On a stretch shared by two runs, the first one listed wins.
            if d2 < bestDistSq || (bestLine == nil && d2 == bestDistSq) {
                bestDistSq = d2
                bestLine = line
            } else if bestLine == nil, containingArea == nil, line.isArea, Geometry.contains(line.points, point) {
                containingArea = line
            }
        }
        return bestLine ?? containingArea
    }
}

struct ResortCatalog: Sendable {
    let resorts: [Resort]
    private let byName: [String: Resort]

    init(resorts: [Resort]) {
        self.resorts = resorts
        self.byName = Dictionary(resorts.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func resort(named name: String) -> Resort? { byName[name] }

    static func parse(_ data: Data) -> [Resort]? {
        FastResortParser.parse(data)
    }

    static let bundled: ResortCatalog = {
        guard let url = Bundle.main.url(forResource: "resorts", withExtension: "json"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            assertionFailure("resorts.json is missing or malformed")
            return ResortCatalog(resorts: [])
        }
        if let fast = FastResortParser.parse(data) {
            return ResortCatalog(resorts: fast)
        }
        struct File: Decodable { let resorts: [Resort] }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            assertionFailure("resorts.json is missing or malformed")
            return ResortCatalog(resorts: [])
        }
        return ResortCatalog(resorts: file.resorts)
    }()

    /// The resort at `coordinate`. `margin` metres outside the boundary still count, which covers
    /// parking lots, base villages and GPS error.
    func resort(at coordinate: CLLocationCoordinate2D, margin: CGFloat = 600) -> Resort? {
        let maxCenterSq: CGFloat = 25_000 * 25_000
        var firstMatch: (resort: Resort, point: CGPoint, outside: CGFloat, fromCenterSq: CGFloat)?
        var extraMatches: [(resort: Resort, point: CGPoint, outside: CGFloat, fromCenterSq: CGFloat)] = []

        for resort in resorts {
            let point = resort.position(of: coordinate)
            if abs(point.x) >= 25_000 || abs(point.y) >= 25_000 { continue }
            let fromCenterSq = point.x * point.x + point.y * point.y
            if fromCenterSq >= maxCenterSq { continue }
            let bb = resort.boundaryBounds
            if point.x < bb.minX - margin || point.x > bb.maxX + margin
                || point.y < bb.minY - margin || point.y > bb.maxY + margin {
                continue
            }
            let outside = resort.distanceOutside(point)
            guard outside <= margin else { continue }
            let match = (resort, point, outside, fromCenterSq)
            if firstMatch == nil {
                firstMatch = match
            } else {
                extraMatches.append(match)
            }
        }

        guard let first = firstMatch else { return nil }
        if extraMatches.isEmpty { return first.resort }

        // Neighbours can overlap; the closest lift or run settles it.
        var bestResort = first.resort
        var bestOutside = first.outside
        var bestTerrainSq = first.resort.terrainDistanceSquared(from: first.point, upperBound: first.fromCenterSq)
        for match in extraMatches {
            if match.outside < bestOutside {
                bestResort = match.resort
                bestOutside = match.outside
                bestTerrainSq = match.resort.terrainDistanceSquared(from: match.point, upperBound: match.fromCenterSq)
            } else if match.outside == bestOutside {
                let d2 = match.resort.terrainDistanceSquared(from: match.point, upperBound: min(bestTerrainSq, match.fromCenterSq))
                if d2 < bestTerrainSq {
                    bestResort = match.resort
                    bestTerrainSq = d2
                }
            }
        }
        return bestResort
    }
}

enum Geometry {
    static func distance(from p: CGPoint, to line: [CGPoint]) -> CGFloat {
        sqrt(distanceSquared(from: p, to: line))
    }

    static func distanceSquared(from p: CGPoint, to line: [CGPoint]) -> CGFloat {
        let count = line.count
        guard count > 0 else { return .infinity }
        let first = line[0]
        if count == 1 {
            let dx = p.x - first.x, dy = p.y - first.y
            return dx * dx + dy * dy
        }
        var best = CGFloat.infinity
        var ax = first.x, ay = first.y
        for i in 1..<count {
            let b = line[i]
            let dx = b.x - ax, dy = b.y - ay
            let length2 = dx * dx + dy * dy
            let px = p.x - ax, py = p.y - ay
            let distSq: CGFloat
            if length2 == 0 {
                distSq = px * px + py * py
            } else {
                let t = max(0, min(1, (px * dx + py * dy) / length2))
                let ex = px - t * dx, ey = py - t * dy
                distSq = ex * ex + ey * ey
            }
            if distSq < best { best = distSq }
            ax = b.x; ay = b.y
        }
        return best
    }

    static func distanceSquared(from p: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat = p.x < rect.minX ? rect.minX - p.x : (p.x > rect.maxX ? p.x - rect.maxX : 0)
        let dy: CGFloat = p.y < rect.minY ? rect.minY - p.y : (p.y > rect.maxY ? p.y - rect.maxY : 0)
        return dx * dx + dy * dy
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

/// Zero-overhead UTF-8 scanner for `resorts.json` (~15–30x faster than JSONDecoder).
private struct FastResortParser {
    private let base: UnsafePointer<UInt8>
    private let count: Int
    private var i = 0

    static func parse(_ data: Data) -> [Resort]? {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            var parser = FastResortParser(base: ptr, count: data.count)
            return parser.parseRoot()
        }
    }

    private mutating func skipWS() {
        while i < count {
            let c = base[i]
            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
        }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        skipWS()
        guard i < count, base[i] == byte else { return false }
        i += 1
        return true
    }

    private mutating func parseRoot() -> [Resort]? {
        guard consume(0x7B) else { return nil } // '{'
        var resorts: [Resort]?
        while true {
            skipWS()
            if i < count, base[i] == 0x7D { i += 1; break } // '}'
            guard let key = parseString(), consume(0x3A) else { return nil } // ':'
            if key == "resorts" {
                guard let parsed = parseResortsArray() else { return nil }
                resorts = parsed
            } else {
                guard skipValue() else { return nil }
            }
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 } // ','
        }
        return resorts
    }

    private mutating func parseResortsArray() -> [Resort]? {
        guard consume(0x5B) else { return nil } // '['
        var result: [Resort] = []
        result.reserveCapacity(96)
        while true {
            skipWS()
            if i < count, base[i] == 0x5D { i += 1; break } // ']'
            guard let resort = parseResort() else { return nil }
            result.append(resort)
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 }
        }
        return result
    }

    private mutating func parseResort() -> Resort? {
        guard consume(0x7B) else { return nil }
        var name = ""
        var lat = 0.0, lon = 0.0, uphill = 0.0
        var boundary: [CGPoint] = [], boundaryBounds = CGRect.zero
        var lifts: [Resort.Line] = [], runs: [Resort.Line] = []
        while true {
            skipWS()
            if i < count, base[i] == 0x7D { i += 1; break }
            guard let key = parseString(), consume(0x3A) else { return nil }
            switch key {
            case "name":
                guard let v = parseString() else { return nil }
                name = v
            case "lat":
                guard let v = parseDouble() else { return nil }
                lat = v
            case "lon":
                guard let v = parseDouble() else { return nil }
                lon = v
            case "uphill":
                guard let v = parseDouble() else { return nil }
                uphill = v
            case "boundary":
                guard let v = parsePointsArray() else { return nil }
                boundary = v.0; boundaryBounds = v.1
            case "lifts":
                guard let v = parseLinesArray() else { return nil }
                lifts = v
            case "runs":
                guard let v = parseLinesArray() else { return nil }
                runs = v
            default:
                guard skipValue() else { return nil }
            }
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 }
        }
        let extent = Resort.computeExtent(lifts: lifts, runs: runs)
        let turnedBounds = Resort.computeTurnedBounds(lifts: lifts, runs: runs, uphillBearing: uphill)
        return Resort(name: name, center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                      uphillBearing: uphill, boundary: boundary, boundaryBounds: boundaryBounds,
                      lifts: lifts, runs: runs, extent: extent, turnedBounds: turnedBounds)
    }

    private mutating func parseLinesArray() -> [Resort.Line]? {
        guard consume(0x5B) else { return nil }
        var lines: [Resort.Line] = []
        while true {
            skipWS()
            if i < count, base[i] == 0x5D { i += 1; break }
            guard let line = parseLine() else { return nil }
            lines.append(line)
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 }
        }
        return lines
    }

    private mutating func parseLine() -> Resort.Line? {
        guard consume(0x7B) else { return nil }
        var name = ""
        var points: [CGPoint] = []
        var bounds = CGRect.zero
        while true {
            skipWS()
            if i < count, base[i] == 0x7D { i += 1; break }
            guard let key = parseString(), consume(0x3A) else { return nil }
            switch key {
            case "n":
                guard let v = parseString() else { return nil }
                name = v
            case "p":
                guard let v = parsePointsArray() else { return nil }
                points = v.0; bounds = v.1
            default:
                guard skipValue() else { return nil }
            }
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 }
        }
        return Resort.Line(name: name, points: points, bounds: bounds)
    }

    private mutating func parsePointsArray() -> ([CGPoint], CGRect)? {
        guard consume(0x5B) else { return nil }
        var pts: [CGPoint] = []
        var minX = CGFloat.infinity, maxX = -CGFloat.infinity
        var minY = CGFloat.infinity, maxY = -CGFloat.infinity
        while true {
            skipWS()
            if i < count, base[i] == 0x5D { i += 1; break }
            guard let xVal = parseDouble() else { return nil }
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 } else { break }
            guard let yVal = parseDouble() else { return nil }
            let x = CGFloat(xVal), y = CGFloat(yVal)
            pts.append(CGPoint(x: x, y: y))
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
            skipWS()
            if i < count, base[i] == 0x2C { i += 1 }
        }
        let bounds = pts.isEmpty ? .zero : CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        return (pts, bounds)
    }

    private mutating func parseDouble() -> Double? {
        skipWS()
        guard i < count else { return nil }
        let start = i
        var neg = false
        if base[i] == 0x2D { neg = true; i += 1 }
        var intPart: Int64 = 0
        var digits = 0
        while i < count {
            let c = base[i]
            if c >= 0x30 && c <= 0x39 {
                intPart = intPart * 10 + Int64(c - 0x30)
                digits += 1
                i += 1
            } else { break }
        }
        guard digits > 0 else { return nil }
        // Fast path for integers (99.9% of coordinates in resorts.json are rounded integers).
        if i >= count || (base[i] != 0x2E && base[i] != 0x65 && base[i] != 0x45) {
            return neg ? -Double(intPart) : Double(intPart)
        }
        var value = Double(intPart)
        if i < count, base[i] == 0x2E { // '.'
            i += 1
            var scale = 0.1
            while i < count {
                let c = base[i]
                if c >= 0x30 && c <= 0x39 {
                    value += Double(c - 0x30) * scale
                    scale *= 0.1
                    i += 1
                } else { break }
            }
        }
        if i < count, base[i] == 0x65 || base[i] == 0x45 { // 'e'/'E'
            i += 1
            var expNeg = false
            if i < count, base[i] == 0x2D { expNeg = true; i += 1 }
            else if i < count, base[i] == 0x2B { i += 1 }
            var exp = 0
            while i < count {
                let c = base[i]
                if c >= 0x30 && c <= 0x39 { exp = exp * 10 + Int(c - 0x30); i += 1 } else { break }
            }
            value *= pow(10.0, Double(expNeg ? -exp : exp))
        }
        guard i > start else { return nil }
        return neg ? -value : value
    }

    private mutating func parseString() -> String? {
        guard consume(0x22) else { return nil } // '"'
        let start = i
        var hasEscape = false
        while i < count {
            let c = base[i]
            if c == 0x22 {
                let slice = UnsafeBufferPointer(start: base.advanced(by: start), count: i - start)
                i += 1
                if !hasEscape {
                    return String(decoding: slice, as: UTF8.self)
                }
                return decodeEscaped(slice)
            }
            if c == 0x5C { hasEscape = true; i += 2 } else { i += 1 }
        }
        return nil
    }

    private func decodeEscaped(_ slice: UnsafeBufferPointer<UInt8>) -> String? {
        var quoted = [UInt8]()
        quoted.reserveCapacity(slice.count + 2)
        quoted.append(0x22)
        quoted.append(contentsOf: slice)
        quoted.append(0x22)
        return try? JSONDecoder().decode(String.self, from: Data(quoted))
    }

    private mutating func skipValue() -> Bool {
        skipWS()
        guard i < count else { return false }
        switch base[i] {
        case 0x22: // '"'
            return parseString() != nil
        case 0x7B: // '{'
            i += 1
            while true {
                skipWS()
                if i < count, base[i] == 0x7D { i += 1; return true }
                guard parseString() != nil, consume(0x3A), skipValue() else { return false }
                skipWS()
                if i < count, base[i] == 0x2C { i += 1 }
            }
        case 0x5B: // '['
            i += 1
            while true {
                skipWS()
                if i < count, base[i] == 0x5D { i += 1; return true }
                guard skipValue() else { return false }
                skipWS()
                if i < count, base[i] == 0x2C { i += 1 }
            }
        default:
            while i < count {
                let c = base[i]
                if c == 0x2C || c == 0x7D || c == 0x5D || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { break }
                i += 1
            }
            return true
        }
    }
}
