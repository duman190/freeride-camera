import Accelerate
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

    private struct MapStaticKey: Equatable {
        let view: MapView
        let dotX: Int  // half-point quantized so sub-pixel GPS jitter doesn't redraw trails
        let dotY: Int
        let run: String?
    }

    private let size: CGSize
    /// Layout is in points on a canvas whose short side is 402, the width of an iPhone Pro screen.
    private let scale: CGFloat
    private let canvas: CGSize
    private let insets: UIEdgeInsets
    private var tiles: [Corner: (content: Content, tile: HUDTile)] = [:]

    // Cached static/reusable sprites & raw BGRA buffers so heading updates at 15 Hz cost ~1 ms even at 4K.
    private var mapBase: (key: MapView, image: CGImage, small: CGImage)?
    private var mapStatic: (key: MapStaticKey, data: Data, width: Int, height: Int)?
    private var mapArrowSprite: CGImage?
    private var mapDotSprite: CGImage?
    private var compassDialBuffer: (data: Data, width: Int, height: Int)?
    private var rotateScratch: [UInt8] = []
    private var compassPointerSprite: CGImage?
    private var cardinalSprites: [String: CGImage] = [:]
    private let haloEngine = FastHaloEngine()

    /// Room around each tile for its glow.
    private static let bleed: CGFloat = 22
    private static let haloScale: CGFloat = 1.5
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bgraBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )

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
            renderCompassTile(heading)
        }
        let map = data.map.map { map in
            renderMapTile(map, heading: data.heading)
        }
        let resort = data.resortName == nil && data.weather == nil ? nil
            : tile(.resort, .resort(data.resortName, data.weather), CGSize(width: 200, height: 92), .topRight) { ctx, box in
                self.drawResort(data.resortName, data.weather, in: box, context: ctx)
            }
        let speed = tile(.speed, .speed(data.speedMPH, data.altitudeFeet), CGSize(width: 180, height: 104), .topLeft) { ctx, box in
            self.drawSpeed(data.speedMPH, altitude: data.altitudeFeet, in: box, context: ctx)
        }
        return HUDFrame(size: size, data: data, tiles: [speed, resort, compass, map].compactMap { $0 })
    }

    private func tileGeometry(_ box: CGSize, _ position: UIRectCorner) -> (area: CGRect, pixels: CGRect) {
        let origin = CGPoint(
            x: position == .topLeft || position == .bottomLeft ? insets.left : canvas.width - insets.right - box.width,
            y: position == .topLeft || position == .topRight ? insets.top : canvas.height - insets.bottom - box.height)
        let bleed = Self.bleed
        let area = CGRect(origin: origin, size: box).insetBy(dx: -bleed, dy: -bleed)
        let pixels = CGRect(x: (area.minX * scale).rounded(), y: (area.minY * scale).rounded(),
                            width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
        return (area, pixels)
    }

    private func makeTile(image: CGImage, pixels: CGRect) -> HUDTile {
        let overlay = CIImage(cgImage: image)
            .transformed(by: CGAffineTransform(translationX: pixels.minX, y: size.height - pixels.minY - CGFloat(image.height)))
        return HUDTile(image: image, overlay: overlay,
                       frame: CGRect(origin: pixels.origin, size: CGSize(width: image.width, height: image.height)))
    }

    private func tile(_ corner: Corner, _ content: Content, _ box: CGSize, _ position: UIRectCorner,
                      draw: (CGContext, CGRect) -> Void) -> HUDTile {
        if let cached = tiles[corner], cached.content == content { return cached.tile }
        let (area, pixels) = tileGeometry(box, position)
        let drawBox = CGRect(origin: CGPoint(x: Self.bleed, y: Self.bleed), size: box)
        let image = glowing(size: area.size, scale: scale) { ctx in
            draw(ctx, drawBox)
        }
        let result = makeTile(image: image, pixels: pixels)
        tiles[corner] = (content, result)
        return result
    }

    // MARK: Zero-Copy BGRA Context & Fast Glow

    private static func makeBGRAContext(width: Int, height: Int, scale: CGFloat, data: UnsafeMutableRawPointer) -> CGContext {
        let ctx = CGContext(data: data, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: srgbSpace, bitmapInfo: bgraBitmapInfo.rawValue)!
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scale, y: -scale)
        return ctx
    }

    /// Wraps an already-populated `NSMutableData` BGRA buffer directly in a `CGImage` without copying pixels.
    private static func wrapBGRA(_ buffer: NSMutableData, width: Int, height: Int) -> CGImage {
        let provider = CGDataProvider(data: buffer as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: srgbSpace, bitmapInfo: bgraBitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    private static func renderZeroCopyBGRA(width: Int, height: Int, scale: CGFloat, _ draw: (CGContext) -> Void) -> (NSMutableData, CGImage) {
        let buf = NSMutableData(length: width * height * 4)!
        let ctx = makeBGRAContext(width: width, height: height, scale: scale, data: buf.mutableBytes)
        draw(ctx)
        return (buf, wrapBGRA(buf, width: width, height: height))
    }

    /// White artwork with two halos: a wide white one that glows over trees, rock and sky, and a tight
    /// dark one that keeps the white edges readable on snow.
    private func glowing(size: CGSize, scale: CGFloat, _ draw: (CGContext) -> Void) -> CGImage {
        let haloCG = haloEngine.makeHalo(size: size, haloScale: Self.haloScale, draw: draw)
        let outW = max(1, Int((size.width * scale).rounded()))
        let outH = max(1, Int((size.height * scale).rounded()))
        let (_, img) = Self.renderZeroCopyBGRA(width: outW, height: outH, scale: scale) { ctx in
            ctx.interpolationQuality = .low
            ctx.saveGState()
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(haloCG, in: CGRect(origin: .zero, size: size))
            ctx.restoreGState()
            UIGraphicsPushContext(ctx)
            draw(ctx)
            UIGraphicsPopContext()
        }
        return img
    }

    // MARK: Cached Fonts & Symbols

    private struct FontKey: Hashable {
        let sizeTenths: Int
        let weightRaw: CGFloat
    }
    private static var fontCache: [FontKey: UIFont] = [:]
    private static let fontLock = NSLock()

    private static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let key = FontKey(sizeTenths: Int((size * 10).rounded()), weightRaw: weight.rawValue)
        fontLock.lock()
        if let cached = fontCache[key] {
            fontLock.unlock()
            return cached
        }
        fontLock.unlock()
        let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        let resolved = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
        fontLock.lock()
        fontCache[key] = resolved
        fontLock.unlock()
        return resolved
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

    private struct SymbolKey: Hashable {
        let name: String
        let sizeTenths: Int
        let weightRaw: Int
    }
    private static var symbolCache: [SymbolKey: UIImage] = [:]
    private static let symbolLock = NSLock()

    private static func symbol(_ name: String, _ size: CGFloat, _ weight: UIImage.SymbolWeight = .semibold) -> UIImage? {
        let key = SymbolKey(name: name, sizeTenths: Int((size * 10).rounded()), weightRaw: weight.rawValue)
        symbolLock.lock()
        if let cached = symbolCache[key] {
            symbolLock.unlock()
            return cached
        }
        symbolLock.unlock()
        guard let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else { return nil }
        symbolLock.lock()
        symbolCache[key] = image
        symbolLock.unlock()
        return image
    }

    // MARK: Speed & Resort

    private func drawSpeed(_ speed: Int?, altitude: Int?, in box: CGRect, context: CGContext) {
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

    private func drawResort(_ name: String?, _ weather: WeatherReport?, in box: CGRect, context: CGContext) {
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
        let detail = Self.fitted(weather.snow ?? weather.condition, 17, .semibold, width: box.width)
        let flake = weather.snow == nil ? nil : Self.symbol("snowflake", 15)
        let detailX = box.maxX - detail.size().width
        detail.draw(at: CGPoint(x: detailX, y: y))
        flake?.draw(at: CGPoint(x: detailX - flake!.size.width - 5, y: y + (detail.size().height - flake!.size.height) / 2))
    }

    // MARK: Compass (NEON vImage-rotated dial + cached pointer & cardinals + tiny degree glow)

    private func renderCompassTile(_ heading: Int) -> HUDTile {
        let content = Content.compass(heading)
        if let cached = tiles[.compass], cached.content == content { return cached.tile }
        let boxSize = CGSize(width: 104, height: 104)
        let (area, pixels) = tileGeometry(boxSize, .bottomLeft)
        let box = CGRect(origin: CGPoint(x: Self.bleed, y: Self.bleed), size: boxSize)
        let center = CGPoint(x: box.midX, y: box.midY)
        let outW = max(1, Int((area.size.width * scale).rounded()))
        let outH = max(1, Int((area.size.height * scale).rounded()))

        // 1. Pre-render the glowing dial ring ONCE into a raw BGRA buffer for NEON vImage rotation.
        if compassDialBuffer == nil || compassDialBuffer?.width != outW || compassDialBuffer?.height != outH {
            let radius = box.width / 2 - 7
            let drawDial: (CGContext) -> Void = { context in
                UIColor.white.set()
                context.saveGState()
                context.translateBy(x: center.x, y: center.y)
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
            }
            let haloCG = haloEngine.makeHalo(size: area.size, haloScale: Self.haloScale, draw: drawDial)
            let (rawBuf, _) = Self.renderZeroCopyBGRA(width: outW, height: outH, scale: scale) { ctx in
                ctx.interpolationQuality = .low
                ctx.saveGState()
                ctx.translateBy(x: 0, y: area.size.height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(haloCG, in: CGRect(origin: .zero, size: area.size))
                ctx.restoreGState()
                UIGraphicsPushContext(ctx)
                drawDial(ctx)
                UIGraphicsPopContext()
            }
            compassDialBuffer = (Data(bytes: rawBuf.bytes, count: rawBuf.length), outW, outH)
        }

        if compassPointerSprite == nil {
            let ptrSize = CGSize(width: 56, height: 56)
            compassPointerSprite = glowing(size: ptrSize, scale: scale) { _ in
                UIColor.white.set()
                let cx = ptrSize.width / 2, topY = ptrSize.height / 2
                let pointer = UIBezierPath()
                pointer.move(to: CGPoint(x: cx, y: topY + 5))
                pointer.addLine(to: CGPoint(x: cx - 5.5, y: topY - 5))
                pointer.addLine(to: CGPoint(x: cx + 5.5, y: topY - 5))
                pointer.close()
                pointer.fill()
            }
        }

        // 2. Cache the 8 glowing cardinal labels ("N", "NE", ..., "NW") ONCE.
        let cardinalText = Heading.cardinal(Double(heading))
        let cardinalBox = CGSize(width: 78, height: 54)
        let cardinalSprite: CGImage = {
            if let cached = cardinalSprites[cardinalText] { return cached }
            let rendered = glowing(size: cardinalBox, scale: scale) { _ in
                let label = Self.text(cardinalText, 25, .bold)
                label.draw(at: CGPoint(x: (cardinalBox.width - label.size().width) / 2,
                                       y: (cardinalBox.height - label.size().height) / 2))
            }
            cardinalSprites[cardinalText] = rendered
            return rendered
        }()

        // 3. Glow ONLY the tiny degree box (64x40 pts -> ~96x60 px at 1.5x = 5,760 px -> ~0.1 ms in vImage!).
        let degreeBox = CGSize(width: 64, height: 40)
        let degreeSprite = glowing(size: degreeBox, scale: scale) { _ in
            let label = Self.text("\(heading)°", 14, .semibold)
            label.draw(at: CGPoint(x: (degreeBox.width - label.size().width) / 2 + 2,
                                   y: (degreeBox.height - label.size().height) / 2))
        }

        // 4. Rotate dial buffer directly into our zero-copy output buffer using NEON `vImageRotate_ARGB8888`
        //    with a reused scratch buffer (avoids multi-MB malloc/free inside Accelerate on every degree tick).
        let outBuf = NSMutableData(length: outW * outH * 4)!
        if let dial = compassDialBuffer {
            dial.data.withUnsafeBytes { srcRaw in
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcRaw.baseAddress!),
                                           height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outW * 4)
                var dstBuf = vImage_Buffer(data: outBuf.mutableBytes,
                                           height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: outW * 4)
                var clearBG: [UInt8] = [0, 0, 0, 0]
                let radians = Float(heading) * .pi / 180.0
                let needed = vImageRotate_ARGB8888(&srcBuf, &dstBuf, nil, radians, &clearBG,
                                                   vImage_Flags(kvImageBackgroundColorFill | kvImageGetTempBufferSize))
                if needed > 0 && rotateScratch.count < needed {
                    rotateScratch = [UInt8](repeating: 0, count: needed)
                }
                _ = rotateScratch.withUnsafeMutableBytes { scratch in
                    vImageRotate_ARGB8888(&srcBuf, &dstBuf, scratch.baseAddress, radians, &clearBG,
                                          vImage_Flags(kvImageBackgroundColorFill))
                }
            }
        }

        // 5. Stamp cached pointer, cached cardinal, and tiny degree sprite directly onto the output buffer.
        let ctx = Self.makeBGRAContext(width: outW, height: outH, scale: scale, data: outBuf.mutableBytes)
        ctx.interpolationQuality = .low
        if let ptr = compassPointerSprite {
            let ptrSize = CGSize(width: 56, height: 56)
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: box.minY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(ptr, in: CGRect(x: -ptrSize.width / 2, y: -ptrSize.height / 2,
                                     width: ptrSize.width, height: ptrSize.height))
            ctx.restoreGState()
        }
        // Align cardinal & degree centers to match exact original draw origins:
        //   cardinal top = center.y - 22 (line height ~30 -> midY ≈ center.y - 7)
        //   degrees  top = center.y + 6  (line height ~17 -> midY ≈ center.y + 14.5)
        let cardLineH = Self.font(25, .bold).lineHeight
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y - 22 + cardLineH / 2)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cardinalSprite, in: CGRect(x: -cardinalBox.width / 2, y: -cardinalBox.height / 2,
                                            width: cardinalBox.width, height: cardinalBox.height))
        ctx.restoreGState()

        let degLineH = Self.font(14, .semibold).lineHeight
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y + 6 + degLineH / 2)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(degreeSprite, in: CGRect(x: -degreeBox.width / 2, y: -degreeBox.height / 2,
                                          width: degreeBox.width, height: degreeBox.height))
        ctx.restoreGState()

        let result = makeTile(image: Self.wrapBGRA(outBuf, width: outW, height: outH), pixels: pixels)
        tiles[.compass] = (content, result)
        return result
    }

    // MARK: Map (cached glowing static map + zero-copy buffer wrap + pre-rendered rotating arrow sprite)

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

    private func renderMapTile(_ map: HUDData.Map, heading: Int?) -> HUDTile {
        let content = Content.map(map, heading)
        if let cached = tiles[.map], cached.content == content { return cached.tile }

        let boxSize = CGSize(width: 172, height: 172)
        let (area, pixels) = tileGeometry(boxSize, .bottomRight)
        let box = CGRect(origin: CGPoint(x: Self.bleed, y: Self.bleed), size: boxSize)
        let mapArea = CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height - 24)
        let resort = map.resort

        // Use precomputed uphill-turned bounds from Resort (O(1) instead of scanning thousands of points).
        let bounds = resort.turnedBounds
        let turn = CGAffineTransform(rotationAngle: CGFloat(resort.uphillBearing) * .pi / 180)
        let fit = max(bounds.width / mapArea.width, bounds.height / mapArea.height)
        // Up to 5.5 km across, the whole resort fits legibly. Beyond that, show 3.2 km around the rider.
        let isCropped = fit > 5500 / mapArea.width
        let stretch = isCropped ? 1 : min(1.6, max(1, mapArea.height * fit / max(bounds.height, 1)))
        let center = isCropped
            ? CGPoint(x: (map.position.x / 50).rounded() * 50, y: (map.position.y / 50).rounded() * 50)
            : CGPoint(x: bounds.midX, y: bounds.midY).applying(turn.inverted())
        let view = MapView(resort: ObjectIdentifier(resort), center: center,
                           metresPerPoint: isCropped ? 3200 / mapArea.width : fit,
                           stretch: stretch, isCropped: isCropped, highlighted: map.run)
        let toPoints = Self.mapTransform(view, uphill: resort.uphillBearing, size: mapArea.size)

        // Off the mapped area (a parking lot, say) the dot waits at the edge.
        let raw = map.position.applying(toPoints)
        let dot = CGPoint(x: mapArea.minX + min(max(raw.x, 4), mapArea.width - 4),
                          y: mapArea.minY + min(max(raw.y, 4), mapArea.height - 4))
        let staticKey = MapStaticKey(view: view, dotX: Int((dot.x * 2).rounded()), dotY: Int((dot.y * 2).rounded()), run: map.run)

        let outW = max(1, Int((area.size.width * scale).rounded()))
        let outH = max(1, Int((area.size.height * scale).rounded()))

        // Rebuild the glowing static map (trails + circular cutout + run label) ONLY when position/run changes (<= 1 Hz).
        if mapStatic?.key != staticKey || mapStatic?.width != outW || mapStatic?.height != outH {
            if mapBase?.key != view {
                let hiW = max(1, Int((mapArea.size.width * scale).rounded()))
                let hiH = max(1, Int((mapArea.size.height * scale).rounded()))
                let (_, hiImg) = Self.renderZeroCopyBGRA(width: hiW, height: hiH, scale: scale) {
                    Self.drawTrails(resort, view, toPoints, size: mapArea.size, in: $0)
                }
                let smW = max(1, Int((mapArea.size.width * Self.haloScale).rounded()))
                let smH = max(1, Int((mapArea.size.height * Self.haloScale).rounded()))
                let (_, smImg) = Self.renderZeroCopyBGRA(width: smW, height: smH, scale: Self.haloScale) {
                    Self.drawTrails(resort, view, toPoints, size: mapArea.size, in: $0)
                }
                mapBase = (view, hiImg, smImg)
            }

            let drawStatic: (CGContext, Bool) -> Void = { ctx, isSmall in
                if let base = isSmall ? self.mapBase?.small : self.mapBase?.image {
                    ctx.saveGState()
                    ctx.translateBy(x: mapArea.minX, y: mapArea.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(base, in: CGRect(origin: .zero, size: mapArea.size))
                    ctx.restoreGState()
                }
                // Clear the trails behind the marker so it stands out.
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: CGRect(x: dot.x - 13, y: dot.y - 13, width: 26, height: 26))
                ctx.setBlendMode(.normal)
                if let run = map.run {
                    let label = Self.fitted(run, 15, .bold, width: box.width)
                    label.draw(at: CGPoint(x: box.maxX - label.size().width, y: box.maxY - label.size().height))
                }
            }

            let haloCG = haloEngine.makeHalo(size: area.size, haloScale: Self.haloScale) { ctx in
                drawStatic(ctx, true)
            }
            let (rawBuf, _) = Self.renderZeroCopyBGRA(width: outW, height: outH, scale: scale) { ctx in
                ctx.interpolationQuality = .low
                ctx.saveGState()
                ctx.translateBy(x: 0, y: area.size.height)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(haloCG, in: CGRect(origin: .zero, size: area.size))
                ctx.restoreGState()
                UIGraphicsPushContext(ctx)
                drawStatic(ctx, false)
                UIGraphicsPopContext()
            }
            mapStatic = (staticKey, Data(bytes: rawBuf.bytes, count: rawBuf.length), outW, outH)
        }

        // Pre-render the glowing arrow & dot sprites ONCE per renderer size.
        let markerBox = CGSize(width: 68, height: 68)
        if mapArrowSprite == nil {
            mapArrowSprite = glowing(size: markerBox, scale: scale) { context in
                UIColor.white.set()
                context.saveGState()
                context.translateBy(x: markerBox.width / 2, y: markerBox.height / 2)
                context.addLines(between: [CGPoint(x: 0, y: -11), CGPoint(x: 8, y: 9),
                                           CGPoint(x: 0, y: 4.5), CGPoint(x: -8, y: 9)])
                context.closePath()
                context.fillPath()
                context.restoreGState()
            }
        }
        if mapDotSprite == nil {
            mapDotSprite = glowing(size: markerBox, scale: scale) { context in
                UIColor.white.set()
                context.fillEllipse(in: CGRect(x: markerBox.width / 2 - 6, y: markerBox.height / 2 - 6, width: 12, height: 12))
            }
        }

        // Single memcpy of cached static map + stamp tiny rotated glowing marker + zero-copy CGImage wrap!
        let outBuf = NSMutableData(data: mapStatic!.data)
        let ctx = Self.makeBGRAContext(width: outW, height: outH, scale: scale, data: outBuf.mutableBytes)
        ctx.interpolationQuality = .low
        ctx.saveGState()
        ctx.translateBy(x: dot.x, y: dot.y)
        if let heading, let arrow = mapArrowSprite {
            ctx.rotate(by: (CGFloat(heading) - CGFloat(resort.uphillBearing)) * .pi / 180)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(arrow, in: CGRect(x: -markerBox.width / 2, y: -markerBox.height / 2,
                                       width: markerBox.width, height: markerBox.height))
        } else if let dotSprite = mapDotSprite {
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(dotSprite, in: CGRect(x: -markerBox.width / 2, y: -markerBox.height / 2,
                                           width: markerBox.width, height: markerBox.height))
        }
        ctx.restoreGState()

        let result = makeTile(image: Self.wrapBGRA(outBuf, width: outW, height: outH), pixels: pixels)
        tiles[.map] = (content, result)
        return result
    }

    private static func drawTrails(_ resort: Resort, _ view: MapView, _ transform: CGAffineTransform,
                                   size: CGSize, in context: CGContext) {
        func add(_ line: Resort.Line) {
            guard !line.points.isEmpty else { return }
            let pts = line.points
            context.move(to: pts[0].applying(transform))
            for i in 1..<pts.count {
                context.addLine(to: pts[i].applying(transform))
            }
        }
        context.setLineJoin(.round)
        context.setLineCap(.round)

        context.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(0.9)
        for run in resort.runs where run.name != view.highlighted || run.name.isEmpty { add(run) }
        context.strokePath()

        // Lifts are heavy straight bars and runs are fine curves, as on a printed map.
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(1.9)
        for lift in resort.lifts { add(lift) }
        context.strokePath()

        if let highlighted = view.highlighted {
            context.setLineWidth(3)
            for run in resort.runs where run.name == highlighted { add(run) }
            context.strokePath()
        }

        if view.isCropped {
            // Fade out where the map is cut off.
            context.setBlendMode(.destinationIn)
            let colors = [UIColor.white.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor] as CFArray
            let gradient = CGGradient(colorsSpace: srgbSpace, colors: colors, locations: [0, 0.75, 1])!
            context.drawRadialGradient(gradient, startCenter: CGPoint(x: size.width / 2, y: size.height / 2), startRadius: 0,
                                       endCenter: CGPoint(x: size.width / 2, y: size.height / 2),
                                       endRadius: size.width / 2, options: .drawsAfterEndLocation)
        }
    }
}

/// Computes the 3-layer white + dark-navy glow 100% in NEON-accelerated `vImage` (zero Swift pixel loops),
/// so it runs at native C/SIMD speed in both Debug and Release builds.
private final class FastHaloEngine {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let graySpace = CGColorSpaceCreateDeviceGray()
    private static let bgraBitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )

    // Precomputed 256-entry LUTs for the 3 premultiplied BGRA glow layers:
    //   Layer 1: white (1.00, 1.00, 1.00) @ 0.50
    //   Layer 2: navy  (0.01, 0.06, 0.16) @ 0.85
    //   Layer 3: navy  (0.01, 0.06, 0.16) @ 1.00
    private static let lut1A: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.50).rounded()) }
    private static let lut2A: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.85).rounded()) }
    private static let lut2R: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.85 * 0.01).rounded()) }
    private static let lut2G: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.85 * 0.06).rounded()) }
    private static let lut2B: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.85 * 0.16).rounded()) }
    private static let lut3A: [UInt8] = (0..<256).map { UInt8($0) }
    private static let lut3R: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.01).rounded()) }
    private static let lut3G: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.06).rounded()) }
    private static let lut3B: [UInt8] = (0..<256).map { UInt8((Double($0) * 0.16).rounded()) }

    private var srcAlpha: [UInt8] = []
    private var tempA: [UInt8] = []
    private var blurred: [UInt8] = []
    private var chanB: [UInt8] = []
    private var chanG: [UInt8] = []
    private var chanR: [UInt8] = []
    private var chanA: [UInt8] = []
    private var vImageScratch: [UInt8] = []
    private var layerBase: [UInt8] = []
    private var layerTop: [UInt8] = []

    func makeHalo(size: CGSize, haloScale: CGFloat, draw: (CGContext) -> Void) -> CGImage {
        let w = max(1, Int((size.width * haloScale).rounded()))
        let h = max(1, Int((size.height * haloScale).rounded()))
        let count = w * h

        if srcAlpha.count < count {
            srcAlpha = [UInt8](repeating: 0, count: count)
            tempA = [UInt8](repeating: 0, count: count)
            blurred = [UInt8](repeating: 0, count: count)
            chanB = [UInt8](repeating: 0, count: count)
            chanG = [UInt8](repeating: 0, count: count)
            chanR = [UInt8](repeating: 0, count: count)
            chanA = [UInt8](repeating: 0, count: count)
            layerBase = [UInt8](repeating: 0, count: count * 4)
            layerTop = [UInt8](repeating: 0, count: count * 4)
        } else {
            _ = srcAlpha.withUnsafeMutableBufferPointer { memset($0.baseAddress!, 0, count) }
        }

        // 1. Rasterize white artwork into 1-byte grayscale mask at 1.5x.
        srcAlpha.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w, space: Self.graySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: haloScale, y: -haloScale)
            UIGraphicsPushContext(ctx)
            draw(ctx)
            UIGraphicsPopContext()
        }

        // 2. Pass 1: wide white outer glow -> layerBase (BGRA8888)
        convolveGaussian(width: w, height: h, kernel: oddKernel(16.0 * haloScale))
        buildWhiteLayer(width: w, height: h, lut: Self.lut1A, into: &layerBase)

        // 3. Pass 2: medium navy halo -> layerTop, blend over layerBase
        convolveGaussian(width: w, height: h, kernel: oddKernel(7.0 * haloScale))
        buildTintedLayer(width: w, height: h, lutB: Self.lut2B, lutG: Self.lut2G, lutR: Self.lut2R, lutA: Self.lut2A, into: &layerTop)
        blendOver(width: w, height: h, top: &layerTop, bottom: &layerBase)

        // 4. Pass 3: tight navy outline -> layerTop, blend over layerBase
        convolveGaussian(width: w, height: h, kernel: oddKernel(2.6 * haloScale))
        buildTintedLayer(width: w, height: h, lutB: Self.lut3B, lutG: Self.lut3G, lutR: Self.lut3R, lutA: Self.lut3A, into: &layerTop)
        blendOver(width: w, height: h, top: &layerTop, bottom: &layerBase)

        let data = Data(bytes: layerBase, count: count * 4)
        let provider = CGDataProvider(data: data as CFData)!
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: w * 4, space: Self.srgbSpace, bitmapInfo: Self.bgraBitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    private func oddKernel(_ radius: CGFloat) -> UInt32 {
        let k = max(3, Int(radius.rounded()))
        return UInt32(k % 2 == 0 ? k + 1 : k)
    }

    private func convolveGaussian(width: Int, height: Int, kernel: UInt32) {
        srcAlpha.withUnsafeMutableBufferPointer { srcPtr in
            tempA.withUnsafeMutableBufferPointer { tmpPtr in
                blurred.withUnsafeMutableBufferPointer { dstPtr in
                    var srcBuf = vImage_Buffer(data: srcPtr.baseAddress!, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: width)
                    var tmpBuf = vImage_Buffer(data: tmpPtr.baseAddress!, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: width)
                    var dstBuf = vImage_Buffer(data: dstPtr.baseAddress!, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: width)

                    let needed = max(
                        vImageTentConvolve_Planar8(&srcBuf, &tmpBuf, nil, 0, 0, kernel, kernel, 0,
                                                   vImage_Flags(kvImageBackgroundColorFill | kvImageGetTempBufferSize)),
                        vImageBoxConvolve_Planar8(&tmpBuf, &dstBuf, nil, 0, 0, kernel, kernel, 0,
                                                  vImage_Flags(kvImageBackgroundColorFill | kvImageGetTempBufferSize))
                    )
                    if needed > 0 && vImageScratch.count < needed {
                        vImageScratch = [UInt8](repeating: 0, count: needed)
                    }
                    vImageScratch.withUnsafeMutableBytes { scratch in
                        vImageTentConvolve_Planar8(&srcBuf, &tmpBuf, scratch.baseAddress, 0, 0, kernel, kernel, 0,
                                                   vImage_Flags(kvImageBackgroundColorFill))
                        vImageBoxConvolve_Planar8(&tmpBuf, &dstBuf, scratch.baseAddress, 0, 0, kernel, kernel, 0,
                                                  vImage_Flags(kvImageBackgroundColorFill))
                    }
                }
            }
        }
    }

    private func buildWhiteLayer(width: Int, height: Int, lut: [UInt8], into dest: inout [UInt8]) {
        blurred.withUnsafeMutableBufferPointer { srcPtr in
            chanA.withUnsafeMutableBufferPointer { cAPtr in
                dest.withUnsafeMutableBufferPointer { dstPtr in
                    var srcBuf = vImage_Buffer(data: srcPtr.baseAddress!, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: width)
                    var cABuf = vImage_Buffer(data: cAPtr.baseAddress!, height: vImagePixelCount(height),
                                              width: vImagePixelCount(width), rowBytes: width)
                    var dstBuf = vImage_Buffer(data: dstPtr.baseAddress!, height: vImagePixelCount(height),
                                               width: vImagePixelCount(width), rowBytes: width * 4)
                    _ = lut.withUnsafeBufferPointer { table in
                        vImageTableLookUp_Planar8(&srcBuf, &cABuf, table.baseAddress!, vImage_Flags(kvImageNoFlags))
                    }
                    vImageConvert_Planar8toARGB8888(&cABuf, &cABuf, &cABuf, &cABuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                }
            }
        }
    }

    private func buildTintedLayer(width: Int, height: Int,
                                  lutB: [UInt8], lutG: [UInt8], lutR: [UInt8], lutA: [UInt8],
                                  into dest: inout [UInt8]) {
        blurred.withUnsafeMutableBufferPointer { srcPtr in
            chanB.withUnsafeMutableBufferPointer { cBPtr in
                chanG.withUnsafeMutableBufferPointer { cGPtr in
                    chanR.withUnsafeMutableBufferPointer { cRPtr in
                        chanA.withUnsafeMutableBufferPointer { cAPtr in
                            dest.withUnsafeMutableBufferPointer { dstPtr in
                                var srcBuf = vImage_Buffer(data: srcPtr.baseAddress!, height: vImagePixelCount(height),
                                                           width: vImagePixelCount(width), rowBytes: width)
                                var bBuf = vImage_Buffer(data: cBPtr.baseAddress!, height: vImagePixelCount(height),
                                                         width: vImagePixelCount(width), rowBytes: width)
                                var gBuf = vImage_Buffer(data: cGPtr.baseAddress!, height: vImagePixelCount(height),
                                                         width: vImagePixelCount(width), rowBytes: width)
                                var rBuf = vImage_Buffer(data: cRPtr.baseAddress!, height: vImagePixelCount(height),
                                                         width: vImagePixelCount(width), rowBytes: width)
                                var aBuf = vImage_Buffer(data: cAPtr.baseAddress!, height: vImagePixelCount(height),
                                                         width: vImagePixelCount(width), rowBytes: width)
                                var dstBuf = vImage_Buffer(data: dstPtr.baseAddress!, height: vImagePixelCount(height),
                                                           width: vImagePixelCount(width), rowBytes: width * 4)
                                _ = lutB.withUnsafeBufferPointer { vImageTableLookUp_Planar8(&srcBuf, &bBuf, $0.baseAddress!, 0) }
                                _ = lutG.withUnsafeBufferPointer { vImageTableLookUp_Planar8(&srcBuf, &gBuf, $0.baseAddress!, 0) }
                                _ = lutR.withUnsafeBufferPointer { vImageTableLookUp_Planar8(&srcBuf, &rBuf, $0.baseAddress!, 0) }
                                _ = lutA.withUnsafeBufferPointer { vImageTableLookUp_Planar8(&srcBuf, &aBuf, $0.baseAddress!, 0) }
                                // Interleave byte order [B, G, R, A] for little-endian premultiplied BGRA8888.
                                vImageConvert_Planar8toARGB8888(&bBuf, &gBuf, &rBuf, &aBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                            }
                        }
                    }
                }
            }
        }
    }

    private func blendOver(width: Int, height: Int, top: inout [UInt8], bottom: inout [UInt8]) {
        top.withUnsafeMutableBufferPointer { topPtr in
            bottom.withUnsafeMutableBufferPointer { botPtr in
                var topBuf = vImage_Buffer(data: topPtr.baseAddress!, height: vImagePixelCount(height),
                                           width: vImagePixelCount(width), rowBytes: width * 4)
                var botBuf = vImage_Buffer(data: botPtr.baseAddress!, height: vImagePixelCount(height),
                                           width: vImagePixelCount(width), rowBytes: width * 4)
                vImagePremultipliedAlphaBlend_BGRA8888(&topBuf, &botBuf, &botBuf, vImage_Flags(kvImageNoFlags))
            }
        }
    }
}
