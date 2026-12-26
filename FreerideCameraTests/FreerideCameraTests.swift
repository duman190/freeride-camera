import AVFoundation
import CoreLocation
import UIKit
import XCTest
@testable import FreerideCamera

final class ZoomTests: XCTestCase {
    private func labels(_ switchOvers: [CGFloat], _ crops: [CGFloat], _ multiplier: CGFloat) -> [String] {
        ZoomOption.options(switchOvers: switchOvers, sensorCrops: crops, multiplier: multiplier, maxFactor: 200)
            .map { ZoomOption.text($0.display) }
    }

    func testLensesOfEachPhone() {
        XCTAssertEqual(labels([2, 10], [4], 0.5), ["0.5", "1", "2", "5"], "15 Pro Max")
        XCTAssertEqual(labels([2, 8], [2, 4, 16], 0.5), ["0.5", "1", "2", "4", "8"], "17 Pro")
        XCTAssertEqual(labels([2, 6], [], 0.5), ["0.5", "1", "3"], "14 Pro without a crop")
        XCTAssertEqual(labels([], [2], 1), ["1", "2"], "16e")
        XCTAssertEqual(labels([], [], 1), ["1"], "front")
    }

    func testActiveOption() {
        let options = ZoomOption.options(switchOvers: [2, 10], sensorCrops: [4], multiplier: 0.5, maxFactor: 200)
        XCTAssertEqual(ZoomOption.active(in: options, at: 1)?.display, 0.5)
        XCTAssertEqual(ZoomOption.active(in: options, at: 7)?.display, 2)
        XCTAssertEqual(ZoomOption.active(in: options, at: 30)?.display, 5)
    }
}

final class RotationTests: XCTestCase {
    func testHUDTurnsWithThePhone() {
        XCTAssertEqual(DeviceCamera.screenRotation(capture: 90, preview: 90, mirrored: false), 0)
        // Top of the phone to the left: content turns clockwise on screen, on both cameras.
        XCTAssertEqual(DeviceCamera.screenRotation(capture: 0, preview: 90, mirrored: false), 90)
        XCTAssertEqual(DeviceCamera.screenRotation(capture: 180, preview: 90, mirrored: true), 90)
        XCTAssertEqual(DeviceCamera.screenRotation(capture: 180, preview: 90, mirrored: false), 270)
    }
}

final class HeadingTests: XCTestCase {
    func testCameraDirection() {
        // Rear camera looking north: the screen's outward axis points south.
        XCTAssertEqual(Heading.camera(m31: -1, m32: 0, facingFront: false)!, 0, accuracy: 0.01)
        // Looking east: the outward axis points west (+y).
        XCTAssertEqual(Heading.camera(m31: 0, m32: 1, facingFront: false)!, 90, accuracy: 0.01)
        XCTAssertEqual(Heading.camera(m31: 0, m32: 1, facingFront: true)!, 270, accuracy: 0.01)
        XCTAssertNil(Heading.camera(m31: 0.05, m32: 0.05, facingFront: false))
    }

    func testSmoothingCrossesNorth() {
        XCTAssertEqual(Heading.smooth(350, toward: 10, by: 0.5), 0, accuracy: 0.01)
        XCTAssertEqual(Heading.smooth(10, toward: 350, by: 0.5), 0, accuracy: 0.01)
    }

    func testCardinals() {
        XCTAssertEqual([0, 44, 91, 180, 337, 338].map { Heading.cardinal($0) }, ["N", "NE", "E", "S", "NW", "N"])
    }
}

final class AltitudeTests: XCTestCase {
    private func run(_ fixes: [Double], accuracy: Double = 5) -> [Double?] {
        var filter = AltitudeFilter()
        return fixes.map { filter.add($0, accuracy: accuracy); return filter.metres }
    }

    func testEarlyWrongFixesAreNotShown() {
        // The kind of start seen on the iPhone: wrong and right fixes mixed.
        XCTAssertEqual(run([47, 1490, 47, 1437, 1437, 1437]), [nil, nil, nil, nil, nil, 1437])
        XCTAssertEqual(run([1437, 1437, 1437], accuracy: 90), [nil, nil, nil])
    }

    func testFollowsAFastDescentAndIgnoresASpike() throws {
        let descent = (0..<30).map { 2800 - Double($0) * 12 }
        let last = try XCTUnwrap(run(descent).last ?? nil)
        XCTAssertEqual(last, descent.last!, accuracy: 15)
        XCTAssertEqual(run([1437, 1437, 1437, 47, 1437]).last, 1437)
    }
}

final class WeatherTests: XCTestCase {
    private var times: [String] {
        ["2026-12-24", "2026-12-25", "2026-12-26"].flatMap { day in (0..<24).map { String(format: "\(day)T%02d:00", $0) } }
    }
    private func snow(_ hours: [String: Double]) -> [Double?] { times.map { hours[$0] ?? 0 } }

    func testLastNightThenTonight() {
        let fall = snow(["2026-12-24T23:00": 6, "2026-12-25T03:00": 4.2, "2026-12-25T22:00": 3, "2026-12-25T12:00": 9])
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T10:15", times: times, snowfall: fall), "10\" snow overnight")
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T16:15", times: times, snowfall: fall), "3\" snow tonight")
    }

    func testForecastWhenLastNightWasDry() {
        let fall = snow(["2026-12-26T02:00": 7])
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T10:15", times: times, snowfall: fall), "7\" snow tonight")
        XCTAssertNil(WeatherService.snowSummary(now: "2026-12-25T10:15", times: times, snowfall: snow([:])))
    }

    func testDecoding() throws {
        let json = #"{"current":{"time":"2026-12-25T10:15","temperature_2m":20.3,"weather_code":73,"is_day":1},"hourly":{"time":["2026-12-25T02:00"],"snowfall":[null]}}"#
        let report = try WeatherService.report(from: Data(json.utf8))
        XCTAssertEqual(report, WeatherReport(temperatureF: 20, symbol: "cloud.snow.fill", condition: "Snowing", snow: nil))
    }

    func testEverySymbolExists() {
        for code in 0...99 {
            for day in [true, false] {
                XCTAssertNotNil(UIImage(systemName: WeatherService.appearance(code: code, isDay: day).symbol), "code \(code)")
            }
        }
    }
}

final class ResortTests: XCTestCase {
    private let catalog = ResortCatalog.bundled
    private func name(_ lat: Double, _ lon: Double) -> String? {
        catalog.resort(at: .init(latitude: lat, longitude: lon))?.name
    }

    func testDetection() {
        XCTAssertEqual(catalog.resorts.count, 81)
        XCTAssertEqual(name(38.6847, -120.0652), "Kirkwood", "village")
        XCTAssertEqual(name(38.9353, -119.9400), "Heavenly", "California base")
        XCTAssertEqual(name(38.932067, -119.892956), "Heavenly", "Mott Canyon")
        XCTAssertEqual(name(39.1970, -120.2357), "Palisades Tahoe", "neighbour of Alpine Meadows")
        XCTAssertEqual(name(39.1643, -120.2387), "Alpine Meadows", "neighbour of Palisades Tahoe")
        XCTAssertEqual(name(40.5810, -111.6566), "Snowbird", "neighbour of Alta")
        XCTAssertEqual(name(40.5884, -111.6380), "Alta", "neighbour of Snowbird")
        XCTAssertNil(name(38.5816, -121.4944), "Sacramento")
    }

    func testHellsDelightIsRecognised() throws {
        let kirkwood = try XCTUnwrap(catalog.resorts.first { $0.name == "Kirkwood" })
        let run = try XCTUnwrap(kirkwood.runs.first { $0.name == "Hell's Delight" })
        let middle = run.points[run.points.count / 2]
        XCTAssertEqual(kirkwood.run(at: middle)?.name, "Hell's Delight")
        // Kirkwood faces north, so uphill is roughly south, as on its printed map.
        XCTAssertEqual(kirkwood.uphillBearing, 180, accuracy: 50)
    }

    func testFastParserMatchesJSONDecoder() throws {
        struct File: Decodable { let resorts: [Resort] }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "resorts", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let reference = try JSONDecoder().decode(File.self, from: data).resorts
        let parsed = try XCTUnwrap(ResortCatalog.parse(data))
        XCTAssertEqual(parsed.count, reference.count)
        for (a, b) in zip(parsed, reference) {
            XCTAssertEqual(a.name, b.name)
            XCTAssertEqual(a.center.latitude, b.center.latitude, accuracy: 1e-6)
            XCTAssertEqual(a.center.longitude, b.center.longitude, accuracy: 1e-6)
            XCTAssertEqual(a.uphillBearing, b.uphillBearing, accuracy: 1e-6)
            XCTAssertEqual(a.boundary, b.boundary)
            XCTAssertEqual(a.lifts.count, b.lifts.count)
            XCTAssertEqual(a.runs.count, b.runs.count)
            XCTAssertEqual(a.extent, b.extent)
        }
    }
}

final class SlopeTests: XCTestCase {
    /// A plane that drops `east` and `north` metres per metre, 1000 m on each side.
    private func plane(east: Double, north: Double) throws -> Terrain {
        var low = Data(), high = Data(), below = [Int](repeating: 0, count: 102)
        for row in 0..<100 {
            var line = [0]
            for column in 0..<100 {
                line.append(Int(((0 - east * Double(column) * 10 - north * Double(row) * 10) * 10).rounded()))
                let difference = line[column + 1] - line[column] - below[column + 1] + below[column]
                let code = difference >= 0 ? difference * 2 : -difference * 2 - 1
                low.append(UInt8(code & 255))
                high.append(UInt8(code >> 8))
            }
            below = line
        }
        var file = Data("TER1".utf8)
        for value in [Float(10), -500, -500] { withUnsafeBytes(of: value.bitPattern.littleEndian) { file.append(contentsOf: $0) } }
        for value in [UInt32(40000), 100, 100] { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        file.append(try ((low + high) as NSData).compressed(using: .zlib) as Data)
        return try XCTUnwrap(Terrain(data: file))
    }

    /// Ten seconds at 10 m/s towards `x`, `y`, dropping `drop` metres per metre.
    private func ride(x: Double, y: Double, drop: Double, accuracy: Double = 4, on terrain: Terrain?) -> Int? {
        var meter = SlopeMeter(), shown: Int?
        for second in 0..<10 {
            let metres = Double(second) * 10
            shown = meter.add(.init(time: Date(timeIntervalSince1970: Double(second)), position: CGPoint(x: x * metres, y: y * metres),
                                    altitude: 1500 - drop * metres, accuracy: accuracy), on: terrain)
        }
        return shown
    }

    func testShowsTheFallLineAlsoWhenCrossingTheSlope() throws {
        let slope = try plane(east: 0, north: tan(35 * .pi / 180))
        XCTAssertEqual(ride(x: 0, y: 1, drop: tan(35 * .pi / 180), on: slope), 35, "straight down")
        XCTAssertEqual(ride(x: 1, y: 0, drop: 0, on: slope), 35, "straight across, without losing height")
        XCTAssertEqual(ride(x: 0, y: 0, drop: 0, on: slope), 35, "standing")
        XCTAssertNil(ride(x: 0, y: 1, drop: 0.5, on: nil), "no map")
        XCTAssertEqual(try XCTUnwrap(slope.height(at: CGPoint(x: -495, y: -495))), 4000, accuracy: 0.1, "as high as Colorado")
    }

    func testMeasuredDropCorrectsTheMap() throws {
        let slope = try plane(east: 0, north: tan(30 * .pi / 180))
        let corrected = try XCTUnwrap(ride(x: 0, y: 1, drop: tan(40 * .pi / 180), on: slope))
        XCTAssertEqual(corrected, 35, accuracy: 1)
        XCTAssertEqual(ride(x: 0, y: 1, drop: tan(40 * .pi / 180), accuracy: 30, on: slope), 30, "bad GPS altitude")
        XCTAssertEqual(ride(x: 0, y: 1, drop: -0.5, on: slope), 30, "a lift going up")
    }

    func testKirkwoodHeightsAndSlopes() throws {
        let kirkwood = try XCTUnwrap(ResortCatalog.bundled.resort(named: "Kirkwood"))
        let terrain = try XCTUnwrap(Terrain.load(resort: "Kirkwood"))
        // From the USGS point query service.
        for (x, y, metres) in [(0.0, 0.0, 2538.9), (-1200, -900, 2624.7), (900, -1100, 2742.3), (300, 1200, 2441.3), (1500, 600, 2544.7)] {
            XCTAssertEqual(try XCTUnwrap(terrain.height(at: CGPoint(x: x, y: y))), metres, accuracy: 2)
        }
        func average(_ name: String) throws -> Double {
            let run = try XCTUnwrap(kirkwood.runs.first { $0.name == name })
            var angles: [Double] = []
            for (a, b) in zip(run.points, run.points.dropFirst()) {
                for part in stride(from: 0.0, to: 1, by: 0.1) {
                    let point = CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part)
                    guard let descent = terrain.descent(at: point) else { continue }
                    angles.append(atan(hypot(descent.dx, descent.dy)) * 180 / .pi)
                }
            }
            return angles.reduce(0, +) / Double(angles.count)
        }
        XCTAssertEqual(try average("Hell's Delight"), 30, accuracy: 5)
        XCTAssertLessThan(try average("Funny Bunny"), 12)
    }

    func testEveryResortHasAHeightMap() {
        for resort in ResortCatalog.bundled.resorts {
            guard let terrain = Terrain.load(resort: resort.name) else {
                XCTFail("\(resort.name) has no height map")
                continue
            }
            for lift in resort.lifts + resort.runs {
                for point in lift.points where resort.distanceOutside(point) == 0 {
                    XCTAssertNotNil(terrain.descent(at: point), "\(resort.name) \(lift.name)")
                }
            }
        }
    }
}

final class HUDTests: XCTestCase {
    static func sample() throws -> HUDData {
        let kirkwood = try XCTUnwrap(ResortCatalog.bundled.resorts.first { $0.name == "Kirkwood" })
        let run = try XCTUnwrap(kirkwood.runs.first { $0.name == "Hell's Delight" })
        return HUDData(speedMPH: 38, altitudeFeet: 9214, resortName: "Kirkwood",
                       weather: WeatherReport(temperatureF: 20, symbol: "cloud.snow.fill", condition: "Snowing", snow: "10\" snow overnight"),
                       heading: 338, map: .init(resort: kirkwood, position: run.points[1], run: run.name), slope: 34)
    }

    private func composite(_ data: HUDData, on background: CIColor, size: CGSize) -> [UInt8] {
        let hud = HUDRenderer(size: size).render(data)
        let base = CIImage(color: background).cropped(to: CGRect(origin: .zero, size: size))
        let image = hud.tiles.reduce(base) { $1.overlay.composited(over: $0) }
        var pixels = [UInt8](repeating: 0, count: Int(size.width * size.height) * 4)
        CIContext().render(image, toBitmap: &pixels, rowBytes: Int(size.width) * 4, bounds: base.extent,
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pixels
    }

    /// White on pure white must still read: the halo beside the artwork needs 3:1 contrast against it.
    func testEveryCornerIsReadableOnWhiteSnow() throws {
        let size = CGSize(width: 1080, height: 1920)
        let data = try Self.sample()
        let pixels = composite(data, on: .white, size: size)
        for tile in HUDRenderer(size: size).render(data).tiles {
            var darkest = 255.0
            for y in max(0, Int(tile.frame.minY))..<min(1920, Int(tile.frame.maxY)) {
                for x in max(0, Int(tile.frame.minX))..<min(1080, Int(tile.frame.maxX)) {
                    let i = (y * 1080 + x) * 4
                    darkest = min(darkest, 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2]))
                }
            }
            let luminance = pow(darkest / 255, 2.2)
            XCTAssertGreaterThan(1.05 / (luminance + 0.05), 3, "tile at \(tile.frame)")
        }
    }

    /// Attaches a picture of a snowy morning, to look at in the test report.
    func testSnowSummaryPicture() throws {
        let size = CGSize(width: 1080, height: 1920)
        let hud = HUDRenderer(size: size).render(try Self.sample())
        let base = CIImage(color: CIColor(red: 0.93, green: 0.95, blue: 0.98)).cropped(to: CGRect(origin: .zero, size: size))
        let image = hud.tiles.reduce(base) { $1.overlay.composited(over: $0) }
        let picture = XCTAttachment(image: UIImage(cgImage: try XCTUnwrap(CIContext().createCGImage(image, from: base.extent))))
        picture.name = "snow"
        picture.lifetime = .keepAlways
        add(picture)
    }

    func testTilesSitInTheirCorners() throws {
        for size in [CGSize(width: 1080, height: 1920), CGSize(width: 3840, height: 2160)] {
            let tiles = HUDRenderer(size: size).render(try Self.sample()).tiles
            XCTAssertEqual(tiles.count, 4)
            let left = tiles.map { $0.frame.midX < size.width / 2 }, top = tiles.map { $0.frame.midY < size.height / 2 }
            XCTAssertEqual(left, [true, false, true, false])
            XCTAssertEqual(top, [true, true, false, false])
        }
    }

    func testUnknownResortHidesItsCorners() {
        let tiles = HUDRenderer(size: CGSize(width: 1080, height: 1920)).render(HUDData(heading: 10)).tiles
        XCTAssertEqual(tiles.count, 2, "speed and compass only")
        XCTAssertEqual(HUDRenderer(size: CGSize(width: 1080, height: 1920)).render(HUDData()).tiles.count, 1, "speed only")
    }

    func testCompassRedrawSpeed() throws {
        let renderer = HUDRenderer(size: CGSize(width: 2160, height: 3840))
        var data = try Self.sample()
        _ = renderer.render(data)
        measure {
            for degree in 0..<15 { data.heading = degree; _ = renderer.render(data) }
        }
    }
}

final class RecorderTests: XCTestCase {
    /// Records frames of plain snow and checks that the HUD is in the file.
    func testHUDIsBurnedIntoTheVideo() async throws {
        let size = CGSize(width: 1080, height: 1920)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let recorder = try VideoRecorder(url: url, size: size, fps: 30, audioSettings: nil, location: nil, compositor: HUDCompositor())

        let snow = try Self.snow()
        for frame in 0..<30 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), hud: hud)
            try await Task.sleep(for: .milliseconds(15))
        }
        let saved = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }

        let asset = AVURLAsset(url: saved)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let dimensions = try await XCTUnwrap(track).load(.naturalSize)
        XCTAssertEqual(dimensions, size)
        for tile in hud.tiles {
            let value = try await Self.darkest(tile.frame.intersection(CGRect(origin: .zero, size: size)), in: saved)
            XCTAssertLessThan(value, 175)
        }
        let middle = try await Self.darkest(CGRect(x: 300, y: 800, width: 400, height: 400), in: saved)
        XCTAssertGreaterThan(middle, 240, "the middle stays clean")
    }

    static func snow() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1080, 1920, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let snow = try XCTUnwrap(buffer)
        CIContext().render(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1920)), to: snow)
        return snow
    }

    static func darkest(_ rect: CGRect, in video: URL, at time: CMTime = CMTime(value: 10, timescale: 30)) async throws -> UInt8 {
        let image = try await AVAssetImageGenerator(asset: AVURLAsset(url: video)).image(at: time).image
        var gray = [UInt8](repeating: 0, count: Int(rect.width * rect.height))
        let context = CGContext(data: &gray, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8,
                                bytesPerRow: Int(rect.width), space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(image.cropping(to: rect)!, in: CGRect(origin: .zero, size: rect.size))
        return gray.min()!
    }

    func testStoppingWithoutFramesFails() throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mov")
        let recorder = try VideoRecorder(url: url, size: CGSize(width: 1080, height: 1920), fps: 30,
                                         audioSettings: nil, location: nil, compositor: HUDCompositor())
        let done = expectation(description: "finished")
        recorder.finish { result in
            if case .success = result { XCTFail("There is no video to save") }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }
}

final class RideTests: XCTestCase {
    func testTimelineLookupAndSaving() throws {
        var timeline = RideTimeline()
        var data = try HUDTests.sample()
        timeline.record(data, at: 0)
        timeline.record(data, at: 0.5)  // unchanged, so not stored
        data.speedMPH = 45
        timeline.record(data, at: 1)
        XCTAssertEqual(timeline.entries.count, 2)
        let restored = try JSONDecoder().decode(RideTimeline.self, from: JSONEncoder().encode(timeline))
        XCTAssertEqual(restored, timeline)
        XCTAssertEqual([0, 0.99, 1, 60].map { restored.data(at: $0)?.speedMPH }, [38, 38, 45, 45])
    }

    /// Rides are recorded clean and get their overlay when it is exported.
    func testOverlayAddedAfterRecording() async throws {
        let size = CGSize(width: 1080, height: 1920)
        let clip = try Clip.create(at: .distantFuture)
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, audioSettings: nil, location: nil)
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let snow = try RecorderTests.snow()
        for frame in 0..<30 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), data: hud.data)
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.overlayVideo.path))

        try await OverlayExporter.export(clip)
        for tile in hud.tiles {
            let value = try await RecorderTests.darkest(tile.frame.intersection(CGRect(origin: .zero, size: size)), in: clip.overlayVideo)
            XCTAssertLessThan(value, 175)
            let clean = try await RecorderTests.darkest(tile.frame.intersection(CGRect(origin: .zero, size: size)), in: clip.cleanVideo)
            XCTAssertGreaterThan(clean, 240)
        }
        XCTAssertTrue(Clip.all().map(\.id).contains(clip.id))
        let made = try await AVURLAsset(url: clip.overlayVideo).loadTracks(withMediaType: .video)[0].load(.naturalSize)
        XCTAssertEqual(made, size)
        // Recording generates a cached JPEG thumbnail so Rides opens without decoding 4K HEVC.
        let thumb = await clip.thumbnail()
        XCTAssertNotNil(thumb)
        XCTAssertNotNil(clip.cachedThumbnail())
    }

    func testHEVCSettingsMatchNativeIPhoneProfile() throws {
        let s4k60 = VideoRecorder.hevcOutputSettings(size: CGSize(width: 2160, height: 3840), fps: 60, realTime: true, recommended: nil)
        XCTAssertEqual(s4k60[AVVideoCodecKey] as? AVVideoCodecType, .hevc)
        let c4k60 = try XCTUnwrap(s4k60[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(c4k60[AVVideoAllowFrameReorderingKey] as? Bool, true)
        XCTAssertEqual(c4k60[AVVideoAverageBitRateKey] as? Int, 47_850_000)

        let s4k30 = VideoRecorder.hevcOutputSettings(size: CGSize(width: 2160, height: 3840), fps: 30, realTime: true, recommended: nil)
        let c4k30 = try XCTUnwrap(s4k30[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(c4k30[AVVideoAverageBitRateKey] as? Int, 22_500_000)

        let sHD30 = VideoRecorder.hevcOutputSettings(size: CGSize(width: 1080, height: 1920), fps: 30, realTime: true, recommended: nil)
        let cHD30 = try XCTUnwrap(sHD30[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(cHD30[AVVideoAverageBitRateKey] as? Int, 7_650_000)

        let sHD60 = VideoRecorder.hevcOutputSettings(size: CGSize(width: 1080, height: 1920), fps: 60, realTime: true, recommended: nil)
        let cHD60 = try XCTUnwrap(sHD60[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(cHD60[AVVideoAverageBitRateKey] as? Int, 11_650_000)

        // When AVCaptureVideoDataOutput supplies native recommended settings, preserve Apple's compression dictionary verbatim.
        let appleRecommended: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 3840,
            AVVideoHeightKey: 2160,
            AVVideoCompressionPropertiesKey: ["EnableMCTF": 1, AVVideoAllowFrameReorderingKey: true, AVVideoAverageBitRateKey: 47_848_568],
        ]
        let merged = VideoRecorder.hevcOutputSettings(size: CGSize(width: 2160, height: 3840), fps: 60, realTime: true, recommended: appleRecommended)
        XCTAssertEqual(merged[AVVideoWidthKey] as? Int, 2160)
        XCTAssertEqual(merged[AVVideoHeightKey] as? Int, 3840)
        let mergedComp = try XCTUnwrap(merged[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(mergedComp["EnableMCTF"] as? Int, 1)
        XCTAssertEqual(mergedComp[AVVideoAverageBitRateKey] as? Int, 47_848_568)
    }
}

final class HistoryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_798_300_000)

    private func fix(_ second: Int, _ altitude: Double, _ speed: Double, _ trail: String? = "Hell's Delight", resort: String = "Kirkwood") -> DescentDetector.Fix {
        .init(time: start.addingTimeInterval(Double(second)), resort: resort, trail: trail, altitude: altitude, speed: speed)
    }

    private func run(_ fixes: [DescentDetector.Fix]) -> [Descent] {
        var detector = DescentDetector()
        return fixes.compactMap { detector.add($0) } + [detector.finish()].compactMap { $0 }
    }

    func testLiftsAndWaitingAreLeftOut() throws {
        var fixes: [DescentDetector.Fix] = [], second = 0
        func go(_ seconds: Int, _ change: Double, _ speed: Double, _ trail: String?) {
            for _ in 0..<seconds {
                second += 1
                fixes.append(fix(second, (fixes.last?.altitude ?? 2800) + change, speed, trail))
            }
        }
        for _ in 0..<2 {
            go(60, -5, 15, "Hell's Delight")  // 300 m down
            go(120, 0, 0.2, nil)              // lift line
            go(150, 2, 5, "Zachary")          // 300 m up, under a chair
            go(30, 0, 0, nil)                 // strapping in
        }
        let rides = run(fixes)
        XCTAssertEqual(rides.count, 2)
        let stats = RideStats(rides)
        XCTAssertEqual(stats.verticalFeet, 600 * 3.28084, accuracy: 60)
        XCTAssertEqual(stats.averageMPH, 15 * 2.236936, accuracy: 0.5, "standing and lifts don't count")
        XCTAssertEqual(stats.maxMPH, 15 * 2.236936, accuracy: 0.1)
        XCTAssertEqual(stats.days, 1)
        XCTAssertFalse(rides.flatMap(\.pieces).contains { $0.trail == "Zachary" })
    }

    func testGPSNoiseAddsNothing() {
        let still = (0..<600).map { fix($0, 2800 + ($0 % 2 == 0 ? 4 : -4), 0.3) }
        XCTAssertTrue(run(still).isEmpty)
        var spike = (0..<40).map { fix($0, 2800 - Double($0) * 5, 12) }
        spike[20].speed = 60
        XCTAssertEqual(RideStats(run(spike)).maxMPH, 12 * 2.236936, accuracy: 0.1, "one spike sets no record")
    }

    func testTrailsAreSplitAndCrossingsIgnored() {
        let trails = Array(repeating: "Upper", count: 30) + ["Crossing", "Crossing"] + Array(repeating: "Upper", count: 10) + Array(repeating: "Lower", count: 30)
        let rides = run(trails.enumerated().map { fix($0.offset, 2800 - Double($0.offset) * 4, $0.element == "Lower" ? 20 : 10, $0.element) })
        XCTAssertEqual(rides.count, 1)
        XCTAssertEqual(rides[0].pieces.map(\.trail), ["Upper", "Lower"])
        XCTAssertEqual(RideStats(rides, trail: "Lower").averageMPH, 20 * 2.236936, accuracy: 0.1)
        XCTAssertEqual(rides[0].pieces.reduce(0) { $0 + $1.vertical }, Double(trails.count - 1) * 4, accuracy: 0.01)
    }

    func testAnotherResortOrLostSignalEndsTheRun() {
        let first = (0..<20).map { fix($0, 2800 - Double($0) * 4, 10) }
        XCTAssertEqual(run(first + (20..<40).map { fix($0, 2800 - Double($0) * 4, 10, "Gunbarrel", resort: "Heavenly") }).map(\.resort), ["Kirkwood", "Heavenly"])
        XCTAssertEqual(run(first + (200..<220).map { fix($0, 2800 - Double($0) * 4, 10) }).count, 2)
    }

    @MainActor func testHistorySurvivesRelaunchAndDeletes() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = RideHistory(folder: folder)
        // The first fixes come in before the files are read.
        for second in 0..<20 { history.add(fix(second, 2800 - Double(second) * 5, 12)) }
        await history.load()
        for second in 20..<60 { history.add(fix(second, 2800 - Double(second) * 5, 12)) }
        // Not finished, as after a crash.
        let crashed = RideHistory(folder: folder)
        await crashed.load()
        XCTAssertEqual(crashed.descents.count, 1)
        XCTAssertGreaterThan(crashed.descents[0].stats.verticalFeet, 600)

        history.finish()
        let relaunched = RideHistory(folder: folder)
        await relaunched.load()
        XCTAssertEqual(relaunched.descents.map(\.id), history.descents.map(\.id))
        XCTAssertEqual(relaunched.descents[0].stats.verticalFeet, 295 * 3.28084, accuracy: 0.1)

        relaunched.delete(relaunched.descents)
        let empty = RideHistory(folder: folder)
        await empty.load()
        XCTAssertTrue(empty.descents.isEmpty)
    }

    func testByTrailMatchesPerTrailInit() {
        let day1 = Date(timeIntervalSince1970: 1_700_000_000)
        let day2 = day1.addingTimeInterval(86_400)
        let descents = [
            Descent(resort: "Kirkwood", start: day1, end: day1.addingTimeInterval(120), topAltitude: 2900, pieces: [
                .init(trail: "The Wall", movingSeconds: 40, metres: 600, maxSpeed: 22, vertical: 220, steepest: 38),
                .init(trail: nil, movingSeconds: 15, metres: 120, maxSpeed: 10, vertical: 30, steepest: 20),
                .init(trail: "Zachary", movingSeconds: 50, metres: 900, maxSpeed: 19, vertical: 180, steepest: 24),
            ]),
            Descent(resort: "Kirkwood", start: day2, end: day2.addingTimeInterval(100), topAltitude: 2950, pieces: [
                .init(trail: "The Wall", movingSeconds: 35, metres: 580, maxSpeed: 25, vertical: 240, steepest: 40),
                .init(trail: "Hell's Delight", movingSeconds: 45, metres: 700, maxSpeed: 21, vertical: 260, steepest: 35),
            ]),
        ]
        let singlePass = RideStats.byTrail(in: descents)
        let reference = Set(descents.flatMap { $0.pieces.compactMap(\.trail) })
            .map { (name: $0, stats: RideStats(descents, trail: $0)) }
            .sorted { ($0.stats.runs, $0.stats.verticalFeet) > ($1.stats.runs, $1.stats.verticalFeet) }
        XCTAssertEqual(singlePass.map(\.name), reference.map(\.name))
        XCTAssertEqual(singlePass.map(\.stats), reference.map(\.stats))
    }
}

final class TrimTests: XCTestCase {
    /// As Photos on iOS 26 writes it.
    func testReadsATrimMadeInPhotos() throws {
        func edits(_ json: String) throws -> Data { try (Data(json.utf8) as NSData).compressed(using: .zlib) as Data }
        let trim = #"{"formatVersion":1,"adjustments":[{"formatVersion":1,"enabled":true,"settings":{"endTime":{"flags":1,"value":3089,"timescale":600,"epoch":0},"startTime":{"flags":1,"value":1111,"timescale":600,"epoch":0}},"identifier":"Trim","formatIdentifier":"com.apple.photo"}]}"#
        let range = try XCTUnwrap(PhotoLibrary.trim(in: edits(trim)))
        XCTAssertEqual(range.start.seconds, 1.852, accuracy: 0.001)
        XCTAssertEqual(range.end.seconds, 5.148, accuracy: 0.001)
        XCTAssertNil(PhotoLibrary.trim(in: try edits(#"{"adjustments":[{"identifier":"Crop","enabled":true,"settings":{"angle":2}}]}"#)))
        XCTAssertNil(PhotoLibrary.trim(in: Data("something else".utf8)))
    }

    /// The map appears half a second into the ride. A video that is cut to start later has to show it from its first frame.
    func testOverlayStaysInStepWithATrimmedVideo() async throws {
        let size = CGSize(width: 1080, height: 1920)
        try? Clip.create(at: Date(timeIntervalSince1970: 2000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 2000))
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, audioSettings: nil, location: nil)
        let data = try HUDTests.sample(), snow = try RecorderTests.snow()
        for frame in 0..<45 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), data: frame < 15 ? HUDData() : data)
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }
        let map = try XCTUnwrap(HUDRenderer(size: size).render(data).tiles.last).frame.intersection(CGRect(origin: .zero, size: size))

        for (start, end, isShown) in [(0.0, 0.4, false), (0.7, 1.2, true)] {
            var video = try await clip.video()
            video.trim = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
            try await OverlayExporter.export(clip, video: video)
            let made = AVURLAsset(url: clip.overlayVideo)
            let length = try await made.load(.duration).seconds
            XCTAssertEqual(length, end - start, accuracy: 0.05)
            let darkest = try await RecorderTests.darkest(map, in: clip.overlayVideo, at: .zero)
            if isShown { XCTAssertLessThan(darkest, 175) } else { XCTAssertGreaterThan(darkest, 240) }
            let playable = await video.playable()
            let shown = try await playable.load(.duration).seconds
            XCTAssertEqual(shown, end - start, accuracy: 0.01)
        }
    }
}

final class ExportTests: XCTestCase {
    /// Starting a recording or leaving the app stops an export at any point. It has to end without a crash,
    /// leave nothing half done, and work the next time.
    func testStoppedExportEndsAndCanBeRepeated() async throws {
        let size = CGSize(width: 1080, height: 1920)
        try? Clip.create(at: Date(timeIntervalSince1970: 1000)).delete()  // left over if an earlier test run crashed
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 1000))
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, audioSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
        ], location: nil)
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let snow = try RecorderTests.snow()
        for frame in 0..<150 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), data: hud.data)
            recorder.append(audio: try Self.tone(at: frame))
            try await Task.sleep(for: .milliseconds(8))
        }
        _ = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }

        for delay in [0, 2, 10, 30, 60, 100, 150, 220] {
            let ended = expectation(description: "stopped after \(delay) ms")
            let export = Task {
                try? await OverlayExporter.export(clip)
                ended.fulfill()
            }
            try await Task.sleep(for: .milliseconds(delay))
            export.cancel()
            await fulfillment(of: [ended], timeout: 5)
            let left = try FileManager.default.contentsOfDirectory(atPath: clip.folder.path)
            XCTAssertFalse(left.contains("Overlay in progress.mov"))
            try? FileManager.default.removeItem(at: clip.overlayVideo)
        }

        try await OverlayExporter.export(clip)
        let clean = AVURLAsset(url: clip.cleanVideo), made = AVURLAsset(url: clip.overlayVideo)
        let cleanFrames = try await Self.samples(.video, in: clean), madeFrames = try await Self.samples(.video, in: made)
        XCTAssertGreaterThan(cleanFrames.count, 30)
        XCTAssertEqual(madeFrames, cleanFrames, "every frame, at its own time")
        let cleanAudio = try await Self.samples(.audio, in: clean), madeAudio = try await Self.samples(.audio, in: made)
        XCTAssertGreaterThan(cleanAudio.count, 50)
        XCTAssertEqual(madeAudio, cleanAudio, "all of the sound, in step")
    }

    private static func samples(_ type: AVMediaType, in asset: AVURLAsset) async throws -> [Double] {
        let track = try await asset.loadTracks(withMediaType: type)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            // Sound comes in chunks of any length, so list the packets inside.
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds, length = CMSampleBufferGetDuration(sample).seconds
            let count = CMSampleBufferGetNumSamples(sample)
            for index in 0..<count { times.append(((start + length * Double(index) / Double(count)) * 600).rounded()) }
        }
        return times.sorted()
    }

    /// A thirtieth of a second of sound.
    private static func tone(at frame: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 1, interleaved: true))
        let count = 1470
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: count * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = (0..<count).map { Int16(8000 * sin(Double($0) * 2 * .pi * 440 / 44100)) }
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: count * 2) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription,
                                                             sampleCount: count, presentationTimeStamp: CMTime(value: CMTimeValue(frame * count), timescale: 44100),
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }
}

/// Apple's recorder stores 4K turned, mirrored and in HDR. The overlay has to come out upright and in the right colors.
final class MovieRideTests: XCTestCase {
    /// Stands in for the system's movie recorder.
    private final class Recorder: CameraSource, @unchecked Sendable {
        let mediaQueue = DispatchQueue(label: "test")
        var onVideo: ((CVPixelBuffer, CMTime) -> Void)?, onAudio: ((CMSampleBuffer) -> Void)?, onState: ((CameraState) -> Void)?
        var onZoom: ((CGFloat) -> Void)?, onInterruption: (() -> Void)?
        let recordingSettings = RecordingSettings(video: nil, audio: nil)
        private var end: ((Error?) -> Void)?

        func previewLayer(front: Bool) -> CALayer { CALayer() }
        func usesMovieRecorder(for quality: VideoQuality) -> Bool { true }
        func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                        onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
            end = onEnd
            onStart(CMClockGetTime(CMClockGetHostTimeClock()))
        }
        func stopMovie(front: Bool) { end?(nil) }
        func start() {}
        func stop(then done: (@Sendable () -> Void)?) { done?() }
        func flip() {}
        func setQuality(_ quality: VideoQuality) {}
        func setZoom(_ factor: CGFloat, animated: Bool) {}
        func focus(at point: CGPoint) {}
        func setOrientationLocked(_ locked: Bool) {}
    }

    /// Changes also arrive while the recording is starting; none may be lost.
    func testEveryChangeIsLoggedInOrder() async throws {
        for ride in 0..<20 {
            let clip = try Clip.create(at: Date(timeIntervalSince1970: 3000 + Double(ride)))
            defer { try? clip.delete() }
            let hud = HUDEngine()
            hud.update(HUDData(speedMPH: 0))
            let recording = MovieRide(clip: clip, source: Recorder(), front: false, location: nil, hud: hud) {}
            for speed in 1...40 { hud.update(HUDData(speedMPH: speed)) }
            _ = try await withCheckedThrowingContinuation { next in recording.finish { next.resume(with: $0) } }
            hud.update(HUDData(speedMPH: 99))

            let entries = try JSONDecoder().decode(RideTimeline.self, from: Data(contentsOf: clip.timelineFile)).entries
            let speeds = entries.compactMap(\.data.speedMPH), times = entries.map(\.time)
            XCTAssertEqual(speeds, Array((speeds.first ?? 0)...40), "nothing skipped, and nothing after the end")
            XCTAssertEqual(times.first, 0)
            XCTAssertEqual(times, times.sorted())
        }
    }
}

final class PlacementTests: XCTestCase {
    private let long = 1920, short = 1080

    private func buffer(_ width: Int, _ height: Int, _ format: OSType) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        return try XCTUnwrap(made)
    }

    /// Plain snow, so any difference comes from the HUD.
    private func snow(_ width: Int, _ height: Int, hdr: Bool) throws -> CVPixelBuffer {
        let made = try buffer(width, height, hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(made, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(made, plane)!
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(made, plane) * CVPixelBufferGetHeightOfPlane(made, plane)
            if hdr {
                let value = UInt16(plane == 0 ? 640 : 512) << 6
                base.bindMemory(to: UInt16.self, capacity: bytes / 2).update(repeating: value, count: bytes / 2)
            } else {
                memset(base, plane == 0 ? 180 : 128, bytes)
            }
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        if hdr {
            CVBufferSetAttachment(made, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(made, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(made, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        return made
    }

    /// Brightness from 0 to 1, read in stored order.
    private func luma(_ buffer: CVPixelBuffer) -> (Int, Int) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), height = CVPixelBufferGetHeight(buffer)
        let data = Data(bytes: CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, count: row * height)
        if CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
            return { x, y in Double((Int(data[y * row + x * 2]) | Int(data[y * row + x * 2 + 1]) << 8) >> 6) / 1023 }
        }
        return { x, y in Double(data[y * row + x]) / 255 }
    }

    private func draw(_ hud: HUDFrame, on source: CVPixelBuffer, _ placement: HUDPlacement) throws -> CVPixelBuffer {
        let target = try buffer(CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source), CVPixelBufferGetPixelFormatType(source))
        let commands = try XCTUnwrap(HUDCompositor().enqueue(hud, over: source, into: target, placement: placement), "drawn on the GPU")
        commands.waitUntilCompleted()
        XCTAssertEqual(commands.status, .completed)
        return target
    }

    func testOverlayIsUprightOnTurnedAndMirroredVideo() throws {
        let hud = HUDRenderer(size: CGSize(width: short, height: long)).render(try HUDTests.sample())
        let expected = luma(try draw(hud, on: try snow(short, long, hdr: false), HUDPlacement(size: CGSize(width: short, height: long))))
        let w = CGFloat(long), h = CGFloat(short)
        let transforms: [String: CGAffineTransform] = [
            "right": CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0),
            "left": CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w),
            "mirrored right": CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0),
            "mirrored left, not moved back": CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0),
        ]
        for (name, transform) in transforms {
            let place = HUDPlacement(transform: transform, size: CGSize(width: long, height: short))
            XCTAssertEqual(place.uprightSize, CGSize(width: short, height: long), name)
            let stored = luma(try draw(hud, on: try snow(long, short, hdr: false), place))
            var different = 0, drawn = 0
            for y in stride(from: 0, to: short, by: 3) {
                for x in stride(from: 0, to: long, by: 3) {
                    let up = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5).applying(place.transform)
                    let wanted = expected(Int(up.x), Int(up.y))
                    if abs(wanted - 180.0 / 255) > 0.02 { drawn += 1 }
                    if abs(stored(x, y) - wanted) > 0.012 { different += 1 }
                }
            }
            XCTAssertGreaterThan(drawn, 2000, name)
            XCTAssertEqual(different, 0, name)
        }
    }

    func testOverlayGlowsInHDR() throws {
        let size = CGSize(width: short, height: long)
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let source = try snow(short, long, hdr: true)
        let gpu = luma(try draw(hud, on: source, HUDPlacement(size: size)))
        var brightest = 0.0
        for y in stride(from: 0, to: long, by: 2) {
            for x in stride(from: 0, to: short, by: 2) { brightest = max(brightest, gpu(x, y)) }
        }
        XCTAssertEqual(brightest, (64 + 876 * 0.893) / 1023, accuracy: 0.01, "500 nits, brighter than sunlit snow around it")
        XCTAssertEqual(gpu(short / 2, long / 2), 640.0 / 1023, accuracy: 0.001, "the picture itself is untouched")
    }

    func testHDRChoiceIsRememberedAndOldSettingsStillLoad() throws {
        let old = try JSONDecoder().decode(VideoQuality.self, from: Data(#"{"resolution":"4K","fps":60}"#.utf8))
        XCTAssertEqual(old, VideoQuality(resolution: .uhd, fps: 60, hdr: true))
        let off = VideoQuality(resolution: .uhd, fps: 60, hdr: false)
        XCTAssertEqual(try JSONDecoder().decode(VideoQuality.self, from: JSONEncoder().encode(off)), off)
        XCTAssertFalse(VideoQuality(resolution: .hd, fps: 30, hdr: true).recordsHDR)
    }

    func testTurnedHDRVideoKeepsItsFormat() async throws {
        try? Clip.create(at: Date(timeIntervalSince1970: 2000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 2000))
        defer { try? clip.delete() }
        let transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(short), ty: 0)
        let writer = try AVAssetWriter(outputURL: clip.cleanVideo, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: VideoRecorder.hevcOutputSettings(
            size: CGSize(width: long, height: short), fps: 30, realTime: false, recommended: nil, hdr: true))
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let picture = try snow(long, short, hdr: true)
        for frame in 0..<20 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(adaptor.append(picture, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        var timeline = RideTimeline()
        timeline.record(try HUDTests.sample(), at: 0)
        try JSONEncoder().encode(timeline).write(to: clip.timelineFile)

        try await OverlayExporter.export(clip)
        let track = try await AVURLAsset(url: clip.overlayVideo).loadTracks(withMediaType: .video)[0]
        let (made, formats, kinds) = try await track.load(.preferredTransform, .formatDescriptions, .mediaCharacteristics)
        XCTAssertEqual(made, transform)
        XCTAssertTrue(kinds.contains(.containsHDRVideo))
        XCTAssertEqual(CMFormatDescriptionGetExtension(formats[0], extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.overlayVideo))
        generator.appliesPreferredTrackTransform = true
        let image = try await generator.image(at: .zero).image
        XCTAssertEqual(image.width, short)
        let shot = XCTAttachment(image: UIImage(cgImage: image))
        shot.name = "hdr"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

final class SwipeSelectionTests: XCTestCase {
    private let items = Array(0..<10)

    func testSwipePicksARangeAndLetsGoWhenGoingBack() {
        var selection = SwipeSelection<Int>()
        selection.toggle(9)
        selection.startSwipe(at: 2, in: items)
        selection.continueSwipe(to: 6, in: items)
        XCTAssertEqual(selection.ids, [2, 3, 4, 5, 6, 9])
        selection.continueSwipe(to: 1, in: items)
        XCTAssertEqual(selection.ids, [1, 2, 9])
        selection.endSwipe()
        selection.continueSwipe(to: 5, in: items)
        XCTAssertEqual(selection.ids, [1, 2, 9])
    }

    func testSwipeFromAPickedItemUnpicksAndStopsAtTheLast() {
        var selection = SwipeSelection<Int>()
        for item in items { selection.toggle(item) }
        selection.startSwipe(at: 7, in: items)
        selection.continueSwipe(to: 40, in: items)
        XCTAssertEqual(selection.ids, Set(0..<7))
    }
}
