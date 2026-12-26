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

final class HUDTests: XCTestCase {
    static func sample() throws -> HUDData {
        let kirkwood = try XCTUnwrap(ResortCatalog.bundled.resorts.first { $0.name == "Kirkwood" })
        let run = try XCTUnwrap(kirkwood.runs.first { $0.name == "Hell's Delight" })
        return HUDData(speedMPH: 38, altitudeFeet: 9214, resortName: "Kirkwood",
                       weather: WeatherReport(temperatureF: 20, symbol: "cloud.snow.fill", condition: "Snowing", snow: "10\" snow overnight"),
                       heading: 338, map: .init(resort: kirkwood, position: run.points[1], run: run.name))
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

    static func darkest(_ rect: CGRect, in video: URL) async throws -> UInt8 {
        let image = try await AVAssetImageGenerator(asset: AVURLAsset(url: video)).image(at: CMTime(value: 10, timescale: 30)).image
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

    func testCleanCopyHasNoOverlay() async throws {
        let size = CGSize(width: 1080, height: 1920)
        let clip = try Clip.create(at: .distantPast)
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, audioSettings: nil, location: nil, compositor: HUDCompositor())
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let snow = try RecorderTests.snow()
        for frame in 0..<30 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), hud: hud)
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }
        for tile in hud.tiles {
            let area = tile.frame.intersection(CGRect(origin: .zero, size: size))
            let clean = try await RecorderTests.darkest(area, in: clip.cleanVideo)
            let overlay = try await RecorderTests.darkest(area, in: clip.overlayVideo)
            XCTAssertGreaterThan(clean, 240)
            XCTAssertLessThan(overlay, 175)
        }
        XCTAssertTrue(Clip.all().map(\.id).contains(clip.id))
    }

    /// 4K rides are recorded clean and get their overlay afterwards.
    func testOverlayAddedAfterRecording() async throws {
        XCTAssertFalse(VideoQuality(resolution: .uhd, fps: 30).canRecordTwice)
        let size = CGSize(width: 1080, height: 1920)
        let clip = try Clip.create(at: .distantFuture)
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, withOverlay: false, audioSettings: nil, location: nil, compositor: HUDCompositor())
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let snow = try RecorderTests.snow()
        for frame in 0..<30 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), hud: hud)
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = try await withCheckedThrowingContinuation { next in recorder.finish { next.resume(with: $0) } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.overlayVideo.path))

        try await OverlayExporter.export(clip)
        for tile in hud.tiles {
            let value = try await RecorderTests.darkest(tile.frame.intersection(CGRect(origin: .zero, size: size)), in: clip.overlayVideo)
            XCTAssertLessThan(value, 175)
        }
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
}

final class ExportTests: XCTestCase {
    /// Starting a recording or leaving the app stops an export at any point. It has to end without a crash,
    /// leave nothing half done, and work the next time.
    func testStoppedExportEndsAndCanBeRepeated() async throws {
        let size = CGSize(width: 1080, height: 1920)
        try? Clip.create(at: Date(timeIntervalSince1970: 1000)).delete()  // left over if an earlier test run crashed
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 1000))
        defer { try? clip.delete() }
        let recorder = try RideRecorder(clip: clip, size: size, fps: 30, withOverlay: false, audioSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
        ], location: nil, compositor: HUDCompositor())
        let hud = HUDRenderer(size: size).render(try HUDTests.sample())
        let snow = try RecorderTests.snow()
        for frame in 0..<150 {
            recorder.append(snow, at: CMTime(value: CMTimeValue(frame), timescale: 30), hud: hud)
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
        print("SOUND", cleanAudio.count, madeAudio.count, cleanAudio.prefix(3), madeAudio.prefix(3), cleanAudio.suffix(2), madeAudio.suffix(2))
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
