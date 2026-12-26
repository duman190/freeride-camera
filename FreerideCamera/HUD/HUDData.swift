import CoreGraphics
import CoreImage

/// Everything the HUD shows. A nil value is left out, or drawn as dashes for speed and altitude.
struct HUDData: Codable, Equatable {
    struct Map: Equatable {
        let resort: Resort
        /// Metres east and north of the resort centre.
        let position: CGPoint
        let run: String?

        static func == (a: Map, b: Map) -> Bool {
            a.resort === b.resort && a.position == b.position && a.run == b.run
        }
    }

    var speedMPH: Int?
    var altitudeFeet: Int?
    var resortName: String?
    var weather: WeatherReport?
    /// Whole degrees, 0..<360, true north when available.
    var heading: Int?
    /// Which camera `heading` belongs to. Not saved: in a saved ride it is the one that filmed it.
    var headingIsFront = false
    var map: Map?
    /// Degrees, straight down the fall line.
    var slope: Int?

    private enum CodingKeys: String, CodingKey { case speedMPH, altitudeFeet, resortName, weather, heading, map, slope }

    /// The two cameras look in opposite directions.
    func seen(byFront front: Bool) -> HUDData {
        guard front != headingIsFront else { return self }
        var data = self
        data.heading = heading.map { ($0 + 180) % 360 }
        data.headingIsFront = front
        return data
    }
}

/// Saved rides name their resort; the map itself comes from the app.
extension HUDData.Map: Codable {
    private enum CodingKeys: String, CodingKey { case resort, x, y, run }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .resort)
        guard let resort = ResortCatalog.bundled.resort(named: name) else {
            throw DecodingError.dataCorruptedError(forKey: .resort, in: c, debugDescription: "Unknown resort \(name)")
        }
        self.init(resort: resort,
                  position: CGPoint(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y)),
                  run: try c.decodeIfPresent(String.self, forKey: .run))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(resort.name, forKey: .resort)
        try c.encode(Double(position.x), forKey: .x)
        try c.encode(Double(position.y), forKey: .y)
        try c.encodeIfPresent(run, forKey: .run)
    }
}

/// One rendered corner of the HUD. `frame` is in canvas pixels with the origin at the top left.
struct HUDTile {
    let image: CGImage
    let overlay: CIImage
    let frame: CGRect

    /// For a larger canvas that begins `x` and `y` before this one and is `extra` higher.
    func moved(by place: CGPoint, extra: CGFloat) -> HUDTile {
        HUDTile(image: image, overlay: overlay.transformed(by: CGAffineTransform(translationX: place.x, y: extra - place.y)),
                frame: frame.offsetBy(dx: place.x, dy: place.y))
    }
}

/// The HUD at one moment, for a canvas of `size` pixels.
struct HUDFrame {
    let size: CGSize
    let data: HUDData
    let tiles: [HUDTile]
}
