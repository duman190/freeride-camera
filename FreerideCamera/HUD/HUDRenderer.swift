import CoreText
import UIKit

/// Draws the HUD. The preview and the recorded video both use its output, so they always match.
/// Each corner is redrawn only when its own values change. Not thread safe: `HUDEngine` owns it.
final class HUDRenderer {
    private enum Corner: Hashable { case speed, resort, compass, map }
    private enum Content: Equatable {
        case speed(Int?, Int?)
        case resort(String?, WeatherReport?)
        case compass(Int)
        case map(HUDData.Map, Int?)
    }

    private let size: CGSize
    /// Layout is in points on a canvas whose short side is 402, the width of an iPhone Pro screen.
    private let scale: CGFloat
    private let canvas: CGSize
    private let insets: UIEdgeInsets
    private var tiles: [Corner: (content: Content, tile: HUDTile)] = [:]
    private var mapBase: (key: MapView, image: UIImage)?

    /// Room around each tile for its glow.
    private static let bleed: CGFloat = 22

    init(size: CGSize) {
        self.size = size
        scale = min(size.width, size.height) / 402
        canvas = CGSize(width: size.width / scale, height: size.height / scale)
        // Portrait video fills the top of the screen, so its HUD starts below the Dynamic Island.
        insets = size.height > size.width
            ? UIEdgeInsets(top: 58, left: 20, bottom: 18, right: 20)
            : UIEdgeInsets(top: 22, left: 34, bottom: 20, right: 34)
    }

    func render(_ data: HUDData) -> HUDFrame {
        let compass = data.heading.map { heading in
            tile(.compass, .compass(heading), CGSize(width: 104, height: 104), .bottomLeft) { self.drawCompass(heading, in: $0) }
        }
        let map = data.map.map { map in
            tile(.map, .map(map, data.heading), CGSize(width: 172, height: 172), .bottomRight) {
                self.drawMap(map, heading: data.heading, in: $0)
            }
        }
        let resort = data.resortName == nil && data.weather == nil ? nil
            : tile(.resort, .resort(data.resortName, data.weather), CGSize(width: 200, height: 92), .topRight) {
                self.drawResort(data.resortName, data.weather, in: $0)
            }
        let speed = tile(.speed, .speed(data.speedMPH, data.altitudeFeet), CGSize(width: 180, height: 104), .topLeft) {
            self.drawSpeed(data.speedMPH, altitude: data.altitudeFeet, in: $0)
        }
        return HUDFrame(size: size, data: data, tiles: [speed, resort, compass, map].compactMap { $0 })
    }

    private func tile(_ corner: Corner, _ content: Content, _ box: CGSize, _ position: UIRectCorner,
                      draw: @escaping (CGRect) -> Void) -> HUDTile {
        if let cached = tiles[corner], cached.content == content { return cached.tile }
        let origin = CGPoint(
            x: position == .topLeft || position == .bottomLeft ? insets.left : canvas.width - insets.right - box.width,
            y: position == .topLeft || position == .topRight ? insets.top : canvas.height - insets.bottom - box.height)
        let bleed = Self.bleed
        let area = CGRect(origin: origin, size: box).insetBy(dx: -bleed, dy: -bleed)
        let pixels = CGRect(x: (area.minX * scale).rounded(), y: (area.minY * scale).rounded(),
                            width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
        let image = Self.glowing(size: area.size, scale: scale) {
            draw(CGRect(origin: CGPoint(x: bleed, y: bleed), size: box))
        }.cgImage!
        let overlay = CIImage(cgImage: image)
            .transformed(by: CGAffineTransform(translationX: pixels.minX, y: size.height - pixels.minY - CGFloat(image.height)))
        let tile = HUDTile(image: image, overlay: overlay, frame: CGRect(origin: pixels.origin,
                                                                        size: CGSize(width: image.width, height: image.height)))
        tiles[corner] = (content, tile)
        return tile
    }

    // MARK: Glow

    private static func image(size: CGSize, scale: CGFloat, _ draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext) }
    }

    /// White artwork with two halos: a wide white one that glows over trees, rock and sky, and a tight
    /// dark one that keeps the white edges readable on snow.
    private static func glowing(size: CGSize, scale: CGFloat, _ draw: () -> Void) -> UIImage {
        let art = image(size: size, scale: scale) { _ in draw() }
        // Halos are smooth, so they are drawn small and enlarged. At full 4K size they take half a second.
        let haloScale: CGFloat = 1.5
        let small = image(size: size, scale: haloScale) { _ in art.draw(at: .zero) }
        let halo = image(size: size, scale: haloScale) { context in
            let navy = UIColor(red: 0.01, green: 0.06, blue: 0.16, alpha: 1)
            // Shadow blur ignores the context scale.
            for (blur, color) in [(16.0, UIColor.white.withAlphaComponent(0.5)),
                                  (8.0, navy.withAlphaComponent(0.7)),
                                  (3.0, navy.withAlphaComponent(0.9))] {
                context.setShadow(offset: .zero, blur: blur * haloScale, color: color.cgColor)
                small.draw(at: .zero)
            }
        }
        return image(size: size, scale: scale) { context in
            context.interpolationQuality = .high
            halo.draw(in: CGRect(origin: .zero, size: size))
            art.draw(at: .zero)
        }
    }

    // MARK: Text

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
    }

    private static func text(_ string: String, _ size: CGFloat, _ weight: UIFont.Weight, kern: CGFloat = 0) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: font(size, weight), .foregroundColor: UIColor.white, .kern: kern,
        ])
    }

    /// The largest version of `string` that fits `width`.
    private static func fitted(_ string: String, _ size: CGFloat, _ weight: UIFont.Weight, width: CGFloat) -> NSAttributedString {
        let full = text(string, size, weight)
        let natural = full.size().width
        return natural <= width ? full : text(string, max(9, size * width / natural * 0.98), weight)
    }

    private static func symbol(_ name: String, _ size: CGFloat, _ weight: UIImage.SymbolWeight = .semibold) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
    }

    // MARK: Corners

    private func drawSpeed(_ speed: Int?, altitude: Int?, in box: CGRect) {
        let number = Self.text(speed.map(String.init) ?? "--", 80, .bold, kern: -2)
        let numberFont = Self.font(80, .bold)
        let baseline = box.minY + 62
        number.draw(at: CGPoint(x: box.minX - 3, y: baseline - numberFont.ascender))
        let unit = Self.text("MPH", 17, .bold, kern: 0.5)
        unit.draw(at: CGPoint(x: box.minX + number.size().width + 2, y: baseline - Self.font(17, .bold).ascender))

        let feet = altitude.map { $0.formatted(.number.locale(Locale(identifier: "en_US"))) } ?? "--"
        let line = Self.text("\(feet) ft", 23, .semibold)
        let icon = Self.symbol("mountain.2.fill", 17)
        let top = box.minY + 74
        icon?.draw(at: CGPoint(x: box.minX, y: top + (line.size().height - (icon?.size.height ?? 0)) / 2))
        line.draw(at: CGPoint(x: box.minX + (icon?.size.width ?? 0) + 7, y: top))
    }

    private func drawResort(_ name: String?, _ weather: WeatherReport?, in box: CGRect) {
        var y = box.minY
        if let name {
            let title = Self.fitted(name, 27, .bold, width: box.width)
            title.draw(at: CGPoint(x: box.maxX - title.size().width, y: y))
            y += title.size().height + 1
        }
        guard let weather else { return }
        let temperature = Self.text("\(weather.temperatureF)°F", 21, .semibold)
        let icon = Self.symbol(weather.symbol, 21)
        let x = box.maxX - temperature.size().width
        temperature.draw(at: CGPoint(x: x, y: y))
        if let icon {
            icon.draw(at: CGPoint(x: x - icon.size.width - 7, y: y + (temperature.size().height - icon.size.height) / 2))
        }
        y += temperature.size().height + 1
        let detail = Self.fitted(weather.snow.map { "\($0) snow" } ?? weather.condition, 17, .semibold, width: box.width)
        let flake = weather.snow == nil ? nil : Self.symbol("snowflake", 15)
        let detailX = box.maxX - detail.size().width
        detail.draw(at: CGPoint(x: detailX, y: y))
        flake?.draw(at: CGPoint(x: detailX - flake!.size.width - 5, y: y + (detail.size().height - flake!.size.height) / 2))
    }

    private func drawCompass(_ heading: Int, in box: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let center = CGPoint(x: box.midX, y: box.midY), radius = box.width / 2 - 7
        UIColor.white.set()

        // The dial turns; the pointer at the top is where the camera looks.
        context.saveGState()
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: -CGFloat(heading) * .pi / 180)
        for tick in 0..<24 {
            context.saveGState()
            context.rotate(by: CGFloat(tick) * .pi / 12)
            if tick % 6 == 0 {
                let letter = Self.text(["N", "E", "S", "W"][tick / 6], tick == 0 ? 17 : 13, tick == 0 ? .black : .bold)
                letter.draw(at: CGPoint(x: -letter.size().width / 2, y: -radius + 7 - letter.size().height / 2))
            } else {
                context.setLineWidth(tick % 3 == 0 ? 2.4 : 1.4)
                context.setLineCap(.round)
                context.move(to: CGPoint(x: 0, y: -radius))
                context.addLine(to: CGPoint(x: 0, y: -radius + (tick % 3 == 0 ? 9 : 6)))
                context.strokePath()
            }
            context.restoreGState()
        }
        context.restoreGState()

        let pointer = UIBezierPath()
        pointer.move(to: CGPoint(x: center.x, y: box.minY + 5))
        pointer.addLine(to: CGPoint(x: center.x - 5.5, y: box.minY - 5))
        pointer.addLine(to: CGPoint(x: center.x + 5.5, y: box.minY - 5))
        pointer.close()
        pointer.fill()

        let cardinal = Self.text(Heading.cardinal(Double(heading)), 25, .bold)
        cardinal.draw(at: CGPoint(x: center.x - cardinal.size().width / 2, y: center.y - 22))
        let degrees = Self.text("\(heading)°", 14, .semibold)
        degrees.draw(at: CGPoint(x: center.x - degrees.size().width / 2 + 2, y: center.y + 6))
    }

    // MARK: Map

    /// The part of the resort on screen. Big resorts show the area around the rider.
    private struct MapView: Equatable {
        let resort: ObjectIdentifier
        let center: CGPoint
        let metresPerPoint: CGFloat
        /// Printed trail maps look up at the slope, which makes wide resorts taller than from straight above.
        let stretch: CGFloat
        let isCropped: Bool
        let highlighted: String?
    }

    private static func mapTransform(_ view: MapView, uphill: Double, size: CGSize) -> CGAffineTransform {
        // Metres (y north) to points (y down), turned so uphill is at the top.
        CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
            .scaledBy(x: 1 / view.metresPerPoint, y: -view.stretch / view.metresPerPoint)
            .rotated(by: CGFloat(uphill) * .pi / 180)
            .translatedBy(x: -view.center.x, y: -view.center.y)
    }

    private func drawMap(_ map: HUDData.Map, heading: Int?, in box: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let resort = map.resort
        let area = CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height - 24)

        // Fit the resort as seen turned uphill.
        let turn = CGAffineTransform(rotationAngle: CGFloat(resort.uphillBearing) * .pi / 180)
        let turned = (resort.lifts + resort.runs).flatMap(\.points).map { $0.applying(turn) }
        let xs = turned.map(\.x), ys = turned.map(\.y)
        let bounds = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                            width: (xs.max() ?? 1) - (xs.min() ?? 0), height: (ys.max() ?? 1) - (ys.min() ?? 0))
        let fit = max(bounds.width / area.width, bounds.height / area.height)
        // Up to 5.5 km across, the whole resort fits legibly. Beyond that, show 3.2 km around the rider.
        let isCropped = fit > 5500 / area.width
        let stretch = isCropped ? 1 : min(1.6, max(1, area.height * fit / max(bounds.height, 1)))
        let center = isCropped
            ? CGPoint(x: (map.position.x / 50).rounded() * 50, y: (map.position.y / 50).rounded() * 50)
            : CGPoint(x: bounds.midX, y: bounds.midY).applying(turn.inverted())
        let view = MapView(resort: ObjectIdentifier(resort), center: center, metresPerPoint: isCropped ? 3200 / area.width : fit,
                           stretch: stretch,
                           isCropped: isCropped, highlighted: map.run)
        let toPoints = Self.mapTransform(view, uphill: resort.uphillBearing, size: area.size)

        if mapBase?.key != view {
            mapBase = (view, Self.image(size: area.size, scale: scale) {
                Self.drawTrails(resort, view, toPoints, size: area.size, in: $0)
            })
        }
        mapBase?.image.draw(at: area.origin)

        // Off the mapped area (a parking lot, say) the dot waits at the edge.
        let raw = map.position.applying(toPoints)
        let dot = CGPoint(x: area.minX + min(max(raw.x, 4), area.width - 4),
                          y: area.minY + min(max(raw.y, 4), area.height - 4))
        // Clear the trails behind the marker so it stands out.
        context.setBlendMode(.clear)
        context.fillEllipse(in: CGRect(x: dot.x - 13, y: dot.y - 13, width: 26, height: 26))
        context.setBlendMode(.normal)
        UIColor.white.set()
        if let heading {
            // An arrow that points where the camera looks.
            context.saveGState()
            context.translateBy(x: dot.x, y: dot.y)
            context.rotate(by: (CGFloat(heading) - CGFloat(resort.uphillBearing)) * .pi / 180)
            context.addLines(between: [CGPoint(x: 0, y: -11), CGPoint(x: 8, y: 9), CGPoint(x: 0, y: 4.5), CGPoint(x: -8, y: 9)])
            context.closePath()
            context.fillPath()
            context.restoreGState()
        } else {
            context.fillEllipse(in: CGRect(x: dot.x - 6, y: dot.y - 6, width: 12, height: 12))
        }

        if let run = map.run {
            let label = Self.fitted(run, 15, .bold, width: box.width)
            label.draw(at: CGPoint(x: box.maxX - label.size().width, y: box.maxY - label.size().height))
        }
    }

    private static func drawTrails(_ resort: Resort, _ view: MapView, _ transform: CGAffineTransform,
                                   size: CGSize, in context: CGContext) {
        func add(_ line: Resort.Line) {
            context.addLines(between: line.points.map { $0.applying(transform) })
        }
        context.setLineJoin(.round)
        context.setLineCap(.round)

        context.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(0.9)
        resort.runs.filter { $0.name != view.highlighted || $0.name.isEmpty }.forEach(add)
        context.strokePath()

        // Lifts are heavy straight bars and runs are fine curves, as on a printed map.
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(1.9)
        resort.lifts.forEach(add)
        context.strokePath()

        if let run = view.highlighted {
            context.setLineWidth(3)
            resort.runs.filter { $0.name == run }.forEach(add)
            context.strokePath()
        }

        if view.isCropped {
            // Fade out where the map is cut off.
            context.setBlendMode(.destinationIn)
            let colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.75, 1])!
            context.drawRadialGradient(gradient, startCenter: CGPoint(x: size.width / 2, y: size.height / 2), startRadius: 0,
                                       endCenter: CGPoint(x: size.width / 2, y: size.height / 2),
                                       endRadius: size.width / 2, options: .drawsAfterEndLocation)
        }
    }
}
