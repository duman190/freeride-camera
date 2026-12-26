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

final class WeatherTests: XCTestCase {
    private var times: [String] {
        ["2026-12-24", "2026-12-25", "2026-12-26"].flatMap { day in (0..<24).map { String(format: "\(day)T%02d:00", $0) } }
    }
    private func snow(_ hours: [String: Double]) -> [Double?] { times.map { hours[$0] ?? 0 } }

    func testLastNightThenTonight() {
        let fall = snow(["2026-12-24T23:00": 6, "2026-12-25T03:00": 4.2, "2026-12-25T22:00": 3, "2026-12-25T12:00": 9])
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T10:15", times: times, snowfall: fall), "10\" overnight")
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T16:15", times: times, snowfall: fall), "3\" tonight")
    }

    func testForecastWhenLastNightWasDry() {
        let fall = snow(["2026-12-26T02:00": 7])
        XCTAssertEqual(WeatherService.snowSummary(now: "2026-12-25T10:15", times: times, snowfall: fall), "7\" tonight")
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
        XCTAssertGreaterThanOrEqual(catalog.resorts.count, 30)
        XCTAssertEqual(name(38.6847, -120.0652), "Kirkwood", "village")
        XCTAssertEqual(name(38.9353, -119.9400), "Heavenly", "California base")
        XCTAssertEqual(name(38.932067, -119.892956), "Heavenly", "Mott Canyon")
        XCTAssertEqual(name(39.1970, -120.2357), "Palisades Tahoe", "neighbour of Alpine Meadows")
        XCTAssertEqual(name(39.1643, -120.2387), "Alpine Meadows", "neighbour of Palisades Tahoe")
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
}

final class HUDTests: XCTestCase {
    static func sample() throws -> HUDData {
        let kirkwood = try XCTUnwrap(ResortCatalog.bundled.resorts.first { $0.name == "Kirkwood" })
        let run = try XCTUnwrap(kirkwood.runs.first { $0.name == "Hell's Delight" })
        return HUDData(speedMPH: 38, altitudeFeet: 9214, resortName: "Kirkwood",
                       weather: WeatherReport(temperatureF: 20, symbol: "cloud.snow.fill", condition: "Snowing", snow: "10\" overnight"),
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
}
