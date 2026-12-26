import Accelerate
import CoreText
import os
import UIKit

/// Draws the HUD. The preview and the recorded video both use its output, so they always match.
/// Each corner is redrawn only when its own values change. Not thread safe: `HUDEngine` owns it.
final class HUDRenderer {
    private enum Corner: Hashable { case speed, resort, slope, map }
    private enum Content: Equatable {
        case speed(Int?, Int?)
        case resort(String?, WeatherReport?)
        case slope(Int?, heading: Int?)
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

    /// Recycles page-faulted BGRA buffers once their `CGImage` is released, avoiding Darwin `vm_allocate` + page-fault storms on 4K ticks.
    private final class BufferPool: @unchecked Sendable {
        private let buckets = OSAllocatedUnfairLock(uncheckedState: [Int: [UnsafeMutableRawPointer]]())

        deinit {
            let lists = buckets.withLockUnchecked { state -> [[UnsafeMutableRawPointer]] in
                defer { state.removeAll() }
                return Array(state.values)
            }
            for list in lists {
                for ptr in list { ptr.deallocate() }
            }
        }

        func acquire(byteCount: Int) -> UnsafeMutableRawPointer {
            if let reused = buckets.withLockUnchecked({ state -> UnsafeMutableRawPointer? in
                guard var list = state[byteCount], let ptr = list.popLast() else { return nil }
                state[byteCount] = list
                return ptr
            }) {
                return reused
            }
            return UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        }

        func release(_ ptr: UnsafeMutableRawPointer, byteCount: Int) {
            let shouldFree = buckets.withLockUnchecked { state -> Bool in
                var list = state[byteCount] ?? []
                if list.count >= 4 { return true }
                list.append(ptr)
                state[byteCount] = list
                return false
            }
            if shouldFree { ptr.deallocate() }
        }

        func wrapBGRA(_ ptr: UnsafeMutableRawPointer, width: Int, height: Int) -> CGImage {
            let byteCount = width * height * 4
            let box = Unmanaged.passRetained(self).toOpaque()
            let provider = CGDataProvider(dataInfo: box, data: ptr, size: byteCount) { info, data, size in
                guard let info else {
                    UnsafeMutableRawPointer(mutating: data).deallocate()
                    return
                }
                let pool = Unmanaged<BufferPool>.fromOpaque(info).takeRetainedValue()
                pool.release(UnsafeMutableRawPointer(mutating: data), byteCount: size)
            }!
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: width * 4, space: HUDRenderer.srgbSpace,
                           bitmapInfo: HUDRenderer.bgraBitmapInfo,
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        }
    }

    private struct CachedBGRA {
        let data: Data
        let width: Int
        let height: Int
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int

        init(image: CGImage) {
            let w = image.width
            let h = image.height
            let raw = (image.dataProvider?.data as Data?) ?? Data(count: w * h * 4)
            var x0 = w, x1 = 0, y0 = h, y1 = 0
            raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                let p = buf.bindMemory(to: UInt8.self)
                for y in 0..<h {
                    let row = y * w * 4
                    var rowHit = false
                    for x in 0..<w {
                        if p[row + x * 4 + 3] != 0 {
                            if x < x0 { x0 = x }
                            if x + 1 > x1 { x1 = x + 1 }
                            rowHit = true
                        }
                    }
                    if rowHit {
                        if y < y0 { y0 = y }
                        y1 = y + 1
                    }
                }
            }
            width = w
            height = h
            data = raw
            if x0 < x1 && y0 < y1 {
                minX = x0; maxX = x1; minY = y0; maxY = y1
            } else {
                minX = 0; maxX = 0; minY = 0; maxY = 0
            }
        }
    }

    // Cached static/reusable sprites & raw BGRA buffers so heading updates at 15 Hz cost ~1 ms even at 4K.
    private var mapBase: (key: MapView, image: CGImage, small: CGImage)?
    private var mapStatic: (key: MapStaticKey, data: Data, width: Int, height: Int)?
    private var mapArrowSprite: CGImage?
    private var mapDotSprite: CGImage?
    private var slopeNumber: (slope: Int?, data: Data?)?
    private var compassStrip: (image: CGImage, minY: Int, maxY: Int)?
    private var compassPointer: CachedBGRA?
    private var stripFadeMask: (width: Int, mask: CGImage)?
    private let bufferPool = BufferPool()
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
        scale = min(size.width, size.height) / Self.canvasWidth
        canvas = CGSize(width: size.width / scale, height: size.height / scale)
        // Portrait video fills the top of the screen, so its HUD starts below the Dynamic Island.
        insets = Self.insets(portrait: size.height > size.width)
    }

    static let canvasWidth: CGFloat = 402
    private static let weatherBox = CGSize(width: 200, height: 92)

    private static func insets(portrait: Bool) -> UIEdgeInsets {
        portrait ? UIEdgeInsets(top: 58, left: 20, bottom: 18, right: 20)
            : UIEdgeInsets(top: 22, left: 34, bottom: 20, right: 34)
    }

    /// Where the resort and weather end: from the right edge and from the top, in points of the canvas.
    static func weatherCorner(portrait: Bool) -> CGPoint {
        let insets = insets(portrait: portrait)
        return CGPoint(x: insets.right, y: insets.top + weatherBox.height)
    }

    func render(_ data: HUDData) -> HUDFrame {
        let slope = data.slope == nil && data.heading == nil ? nil : renderSlopeTile(data.slope, heading: data.heading)
        let map = data.map.map { map in
            renderMapTile(map, heading: data.heading)
        }
        let resort = data.resortName == nil && data.weather == nil ? nil
            : tile(.resort, .resort(data.resortName, data.weather), Self.weatherBox, .topRight) { ctx, box in
                self.drawResort(data.resortName, data.weather, in: box, context: ctx)
            }
        let speed = tile(.speed, .speed(data.speedMPH, data.altitudeFeet), CGSize(width: 180, height: 104), .topLeft) { ctx, box in
            self.drawSpeed(data.speedMPH, altitude: data.altitudeFeet, in: box, context: ctx)
        }
        return HUDFrame(size: size, data: data, tiles: [speed, resort, slope, map].compactMap { $0 })
    }

    /// A short word at the top, in the middle.
    func label(_ word: String) -> HUDTile {
        let box = CGSize(width: 200, height: 34), text = Self.text(word, 24, .bold), wide = text.size()
        let (area, pixels) = tileGeometry(box, .topLeft)
        let image = glowing(size: area.size, scale: scale) { _ in
            text.draw(at: CGPoint(x: (area.width - wide.width) / 2, y: (area.height - wide.height) / 2))
        }
        return makeTile(image: image, pixels: CGRect(origin: CGPoint(x: ((size.width - pixels.width) / 2).rounded(), y: pixels.minY), size: pixels.size))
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

    // MARK: Slope & Compass (cached number + a slice of one long pre-rendered compass strip)

    private static let slopeBox = CGSize(width: 144, height: 104)
    private static let stripHeight: CGFloat = 34
    private static let pointsPerDegree: CGFloat = 1.45
    /// The strip repeats this much of the circle at both ends, so every heading finds a full window.
    private static let stripMargin: CGFloat = 75

    /// The slope angle, with the compass as a strip below it.
    private func renderSlopeTile(_ slope: Int?, heading: Int?) -> HUDTile {
        let content = Content.slope(slope, heading: heading)
        if let cached = tiles[.slope], cached.content == content { return cached.tile }
        let (area, pixels) = tileGeometry(Self.slopeBox, .bottomLeft)
        let box = CGRect(origin: CGPoint(x: Self.bleed, y: Self.bleed), size: Self.slopeBox)
        let outW = max(1, Int((area.size.width * scale).rounded()))
        let outH = max(1, Int((area.size.height * scale).rounded()))

        // The number changes once a second at most, the heading 15 times.
        if slopeNumber == nil || slopeNumber?.slope != slope {
            var data: Data?
            if let slope {
                let image = glowing(size: area.size, scale: scale) { _ in
                    let font = Self.font(64, .bold), baseline = box.minY + 50
                    let digits = Self.text("\(slope)", 64, .bold, kern: -2)
                    digits.draw(at: CGPoint(x: box.minX - 2, y: baseline - font.ascender))
                    let x = box.minX + digits.size().width
                    Self.text("°", 50, .bold).draw(at: CGPoint(x: x - 2, y: baseline - font.capHeight + Self.font(50, .bold).capHeight - Self.font(50, .bold).ascender))
                    Self.text("SLOPE", 14, .bold, kern: 0.5).draw(at: CGPoint(x: x + 4, y: baseline - Self.font(14, .bold).ascender))
                }
                if let bytes = image.dataProvider?.data as Data? { data = bytes }
            }
            slopeNumber = (slope, data)
        }

        let byteCount = outW * outH * 4
        let outPtr = bufferPool.acquire(byteCount: byteCount)
        if let baseData = slopeNumber?.data, baseData.count == byteCount {
            baseData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                _ = memcpy(outPtr, raw.baseAddress!, byteCount)
            }
        } else {
            memset(outPtr, 0, byteCount)
        }

        if let heading {
            let strip = makeCompassStrip()
            let pointer = makeCompassPointer()
            let stripTop = box.maxY - Self.stripHeight
            let stripRectY = stripTop - Self.bleed
            let activeH = strip.maxY - strip.minY

            // 1. Draw ONLY the visible middle 76% (12%..88%) & active vertical band through CG's NEON masked blitter.
            if activeH > 0 {
                let visMinPx = max(0, Int(floor(0.12 * CGFloat(outW))))
                let visMaxPx = min(outW, Int(ceil(0.88 * CGFloat(outW))))
                let visW = max(1, visMaxPx - visMinPx)
                let xPts = box.midX - (CGFloat(heading) + Self.stripMargin) * Self.pointsPerDegree
                let cropXPx = Int((CGFloat(visMinPx) - xPts * scale).rounded())
                let clampedCropX = max(0, min(strip.image.width - visW, cropXPx))
                let visRect = CGRect(
                    x: CGFloat(visMinPx) / scale,
                    y: stripRectY + CGFloat(strip.minY) / scale,
                    width: CGFloat(visW) / scale,
                    height: CGFloat(activeH) / scale
                )
                let ctx = Self.makeBGRAContext(width: outW, height: outH, scale: scale, data: outPtr)
                ctx.interpolationQuality = .none
                ctx.saveGState()
                ctx.clip(to: visRect, mask: makeStripFadeMask(width: visW))
                if let slice = strip.image.cropping(to: CGRect(x: clampedCropX, y: strip.minY, width: visW, height: activeH)) {
                    Self.stamp(slice, in: visRect, context: ctx)
                }
                ctx.restoreGState()
            }

            // 2. Hardware NEON premultiplied blend of ONLY the pointer's tight non-zero bounding box.
            let ptrDstX0 = Int(((box.midX - 28) * scale).rounded())
            let ptrDstY0 = Int(((stripTop - 28) * scale).rounded())
            let yStart = max(pointer.minY, -ptrDstY0)
            let yEnd = min(pointer.maxY, outH - ptrDstY0)
            let xStart = max(pointer.minX, -ptrDstX0)
            let xEnd = min(pointer.maxX, outW - ptrDstX0)
            if yStart < yEnd && xStart < xEnd {
                pointer.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    let srcBase = UnsafeMutableRawPointer(mutating: raw.baseAddress!)
                    let srcOff = (yStart * pointer.width + xStart) * 4
                    let dstOff = ((ptrDstY0 + yStart) * outW + (ptrDstX0 + xStart)) * 4
                    var srcBuf = vImage_Buffer(
                        data: srcBase.advanced(by: srcOff),
                        height: vImagePixelCount(yEnd - yStart),
                        width: vImagePixelCount(xEnd - xStart),
                        rowBytes: pointer.width * 4
                    )
                    var dstBuf = vImage_Buffer(
                        data: outPtr.advanced(by: dstOff),
                        height: vImagePixelCount(yEnd - yStart),
                        width: vImagePixelCount(xEnd - xStart),
                        rowBytes: outW * 4
                    )
                    vImagePremultipliedAlphaBlend_BGRA8888(&srcBuf, &dstBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        let result = makeTile(image: bufferPool.wrapBGRA(outPtr, width: outW, height: outH), pixels: pixels)
        tiles[.slope] = (content, result)
        return result
    }

    /// Draws an image upright in a context that counts from the top.
    private static func stamp(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    /// Exact-width 1D fade mask for the visible 12%..88% window (maps original [0.12, 0.34, 0.66, 0.88] -> [0, 0.2895, 0.7105, 1]).
    private func makeStripFadeMask(width: Int) -> CGImage {
        if let cached = stripFadeMask, cached.width == width { return cached.mask }
        let context = CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        let grays: [CGFloat] = [0, 1, 1, 0]
        let ramp = (0.34 - 0.12) / (0.88 - 0.12)
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                  colors: grays.map { CGColor(gray: $0, alpha: 1) } as CFArray,
                                  locations: [0, ramp, 1 - ramp, 1])!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0), options: [])
        let mask = context.makeImage()!
        stripFadeMask = (width, mask)
        return mask
    }

    private func makeCompassStrip() -> (image: CGImage, minY: Int, maxY: Int) {
        if let compassStrip { return compassStrip }
        let size = CGSize(width: (360 + 2 * Self.stripMargin) * Self.pointsPerDegree, height: Self.stripHeight + 2 * Self.bleed)
        let image = glowing(size: size, scale: scale) { context in
            UIColor.white.set()
            context.setLineCap(.round)
            for degrees in stride(from: -60, through: 420, by: 15) {
                let x = (CGFloat(degrees) + Self.stripMargin) * Self.pointsPerDegree
                let isNamed = degrees % 45 == 0
                context.setLineWidth(isNamed ? 2.4 : 1.4)
                context.move(to: CGPoint(x: x, y: Self.bleed + 8))
                context.addLine(to: CGPoint(x: x, y: Self.bleed + (isNamed ? 16 : 13)))
                context.strokePath()
                guard isNamed else { continue }
                let name = Heading.cardinal(Double(degrees))
                let label = Self.text(name, name == "N" ? 16 : 13, name == "N" ? .black : .bold)
                label.draw(at: CGPoint(x: x - label.size().width / 2, y: Self.bleed + 26 - label.size().height / 2))
            }
        }
        // Compute tight vertical non-zero row bounds once so each heading tick crops vertically as well as horizontally.
        var minY = 0, maxY = image.height
        if let raw = image.dataProvider?.data as Data? {
            let w = image.width, h = image.height
            var y0 = h, y1 = 0
            raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                let p = buf.bindMemory(to: UInt8.self)
                // Sample a single full 90° period (~500px wide) to find vertical bounds quickly.
                let sampleEnd = min(w, Int((220 * scale).rounded()))
                for y in 0..<h {
                    let row = y * w * 4
                    for x in stride(from: 0, to: sampleEnd, by: 2) {
                        if p[row + x * 4 + 3] != 0 {
                            if y < y0 { y0 = y }
                            y1 = y + 1
                            break
                        }
                    }
                }
            }
            if y0 < y1 { minY = y0; maxY = y1 }
        }
        let cached = (image, minY, maxY)
        compassStrip = cached
        return cached
    }

    private func makeCompassPointer() -> CachedBGRA {
        if let compassPointer { return compassPointer }
        let image = glowing(size: CGSize(width: 56, height: 56), scale: scale) { _ in
            UIColor.white.set()
            let pointer = UIBezierPath()
            pointer.move(to: CGPoint(x: 28, y: 33))
            pointer.addLine(to: CGPoint(x: 23, y: 25))
            pointer.addLine(to: CGPoint(x: 33, y: 25))
            pointer.close()
            pointer.fill()
        }
        let cached = CachedBGRA(image: image)
        compassPointer = cached
        return cached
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

        // Pooled memcpy of cached static map (avoids 5.4 MB vm_allocate page-fault storms) + stamp tiny rotated marker.
        let byteCount = outW * outH * 4
        let outPtr = bufferPool.acquire(byteCount: byteCount)
        mapStatic!.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            _ = memcpy(outPtr, raw.baseAddress!, byteCount)
        }
        let ctx = Self.makeBGRAContext(width: outW, height: outH, scale: scale, data: outPtr)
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

        let result = makeTile(image: bufferPool.wrapBGRA(outPtr, width: outW, height: outH), pixels: pixels)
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
