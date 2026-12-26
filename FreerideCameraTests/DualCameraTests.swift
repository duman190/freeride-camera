import AVFoundation
import XCTest
@testable import FreerideCamera

/// Filming with the back and the front camera at once.
final class DualCameraTests: XCTestCase {
    func testClosestQuality() {
        let both = [VideoQuality(resolution: .hd, fps: 30, hdr: true), VideoQuality(resolution: .hd, fps: 60, hdr: true),
                    VideoQuality(resolution: .uhd, fps: 30, hdr: false), VideoQuality(resolution: .uhd, fps: 30, hdr: true)]
        XCTAssertEqual(VideoQuality(resolution: .uhd, fps: 60, hdr: true).closest(in: both), VideoQuality(resolution: .uhd, fps: 30, hdr: true))
        XCTAssertEqual(VideoQuality(resolution: .uhd, fps: 60, hdr: false).closest(in: both), VideoQuality(resolution: .uhd, fps: 30, hdr: false))
        for quality in both { XCTAssertEqual(quality.closest(in: both), quality) }
        XCTAssertNil(VideoQuality().closest(in: []))
    }

    /// The window stays under the weather, above the map and on the screen, however the phone is held.
    @MainActor func testWindowSitsUnderTheWeather() {
        let screen = CGRect(x: 0, y: 0, width: 430, height: 430 * 16 / 9)
        for rotation in [0, 90, 180, 270] {
            let turned = rotation % 180 != 0
            let size = turned ? CGSize(width: 1920, height: 1080) : CGSize(width: 1080, height: 1920)
            let hud = HUDRenderer(size: size)
            let resort = ResortCatalog.bundled.resort(named: "Kirkwood")!
            let weather = WeatherReport(temperatureF: 20, symbol: "snowflake", condition: "Snow", snow: "5 in overnight")
            // The tiles have room for a glow around them.
            func corner(_ data: HUDData) -> CGRect {
                let glow = 22 * size.width / (turned ? 402 * 16 / 9 : 402)
                return hud.render(data).tiles[1].frame.insetBy(dx: glow, dy: glow)
            }
            let toScreen = CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
                .concatenating(CGAffineTransform(scaleX: 430 / 1080, y: 430 / 1080))
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
                .concatenating(CGAffineTransform(translationX: screen.midX, y: screen.midY))
            let window = PreviewUIView.otherCameraFrame(in: screen, rotation: rotation)
            XCTAssertTrue(screen.contains(window), "\(rotation)")
            let upright = window.applying(toScreen.inverted())
            let top = corner(HUDData(resortName: "Kirkwood", weather: weather))
            XCTAssertGreaterThanOrEqual(upright.minY, top.maxY - 2, "\(rotation)")
            XCTAssertLessThan(upright.minY - top.maxY, 40, "\(rotation)")
            XCTAssertEqual(upright.maxX, top.maxX, accuracy: 3, "\(rotation)")
            let map = corner(HUDData(map: .init(resort: resort, position: .zero, run: nil)))
            XCTAssertLessThan(upright.maxY, map.minY, "\(rotation)")
            XCTAssertEqual(window.height / window.width, 16.0 / 9, accuracy: 0.02, "the shape of the video")
        }
    }

    /// The front camera looks the other way, whichever of the two is the main one.
    func testEachCameraKeepsItsOwnHeading() {
        let back = HUDData(speedMPH: 30, heading: 350)
        XCTAssertEqual(back.seen(byFront: false), back)
        XCTAssertEqual(back.seen(byFront: true).heading, 170)
        XCTAssertEqual(back.seen(byFront: true).seen(byFront: false), back)
        XCTAssertNil(HUDData(speedMPH: 30).seen(byFront: true).heading)
    }

    #if targetEnvironment(simulator)
    /// Two whole videos, and swapping the cameras meanwhile shows in neither.
    func testFilmsTwoRidesAtOnce() async throws {
        let camera = SimulatedCamera(quality: VideoQuality(resolution: .hd, fps: 30), dual: true)
        camera.start()
        defer { camera.stop() }
        let hud = HUDEngine(), date = Date(timeIntervalSince1970: 5000)
        hud.update(HUDData(speedMPH: 1, heading: 90))
        try await Task.sleep(for: .seconds(0.5))
        let clips = [try Clip.create(at: date, camera: "back"), try Clip.create(at: date, camera: "front")]
        defer { for clip in clips { try? clip.delete() } }
        XCTAssertNotEqual(clips[0], clips[1])
        let rides = zip(clips, [false, true]).map { MovieRide(clip: $0, source: camera, front: $1, location: nil, hud: hud) { XCTFail("ended early") } }
        try await Task.sleep(for: .seconds(1))
        camera.flip()
        hud.update(HUDData(speedMPH: 1, heading: 90).seen(byFront: true))
        try await Task.sleep(for: .seconds(0.5))
        hud.update(HUDData(speedMPH: 2, heading: 100).seen(byFront: true))
        try await Task.sleep(for: .seconds(0.5))
        let results = await withCheckedContinuation { next in MovieRide.finish(rides) { next.resume(returning: $0) } }
        XCTAssertEqual(try results.map { try $0.get() }, clips)

        for (clip, headings) in zip(clips, [[90, 100], [270, 280]]) {
            let entries = try JSONDecoder().decode(RideTimeline.self, from: Data(contentsOf: clip.timelineFile)).entries
            XCTAssertEqual(entries.map(\.data.heading), headings)
            let video = AVURLAsset(url: clip.cleanVideo)
            let length = try await video.load(.duration).seconds
            XCTAssertGreaterThan(length, 1)
            let size = try await video.loadTracks(withMediaType: .video)[0].load(.naturalSize)
            XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        }
    }
    #else
    /// The real cameras, in the settings the app offers.
    func testFilmsWithBothCameras() async throws {
        try XCTSkipUnless(DualCamera.isSupported)
        let camera = DualCamera(quality: VideoQuality(resolution: .uhd, fps: 60, hdr: true))
        let states = States()
        camera.onState = { states.latest = $0 }
        camera.start()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(states.latest?.quality, VideoQuality(resolution: .uhd, fps: 30, hdr: true), "4K 60 isn't possible with two")
        XCTAssertFalse(try XCTUnwrap(states.latest).isFront)
        for quality in [VideoQuality(resolution: .uhd, fps: 30, hdr: true), VideoQuality(resolution: .uhd, fps: 30, hdr: false),
                        VideoQuality(resolution: .hd, fps: 60, hdr: true), VideoQuality(resolution: .hd, fps: 30, hdr: true)] {
            camera.setQuality(quality)
            try await Task.sleep(for: .seconds(1.5))
            XCTAssertEqual(states.latest?.quality, quality)
            let hud = HUDEngine()
            let clips = [try Clip.create(at: Date(timeIntervalSince1970: 6000), camera: "back"), try Clip.create(at: Date(timeIntervalSince1970: 6000), camera: "front")]
            defer { for clip in clips { try? clip.delete() } }
            let rides = zip(clips, [false, true]).map { MovieRide(clip: $0, source: camera, front: $1, location: nil, hud: hud) { XCTFail("ended early") } }
            try await Task.sleep(for: .seconds(2))
            camera.flip()  // must not disturb the videos
            try await Task.sleep(for: .seconds(2))
            let results = await withCheckedContinuation { next in MovieRide.finish(rides) { next.resume(returning: $0) } }
            for result in results {
                let clip = try result.get(), video = AVURLAsset(url: clip.cleanVideo)
                let track = try await video.loadTracks(withMediaType: .video)[0]
                let (size, format) = try await track.load(.naturalSize, .formatDescriptions)
                XCTAssertEqual(size, CGSize(width: quality.longSide, height: quality.shortSide))
                XCTAssertEqual(format[0].extensions[.transferFunction] == .transferFunction(.itu_R_2100_HLG), quality.recordsHDR)
                let times = try await pictureTimes(track, in: video)
                let gaps = zip(times, times.dropFirst()).map { $1 - $0 }
                let sound = try await loudness(of: video)
                print("BOTH \(clip.id) \(quality) \(times.count) pictures in \(times.last! - times[0]) s, longest gap \(gaps.max()!), sound \(sound)")
                XCTAssertGreaterThan(times.count, 3 * quality.fps)
                XCTAssertLessThan(gaps.max()!, 2.5 / Double(quality.fps), "no lost pictures")
                XCTAssertGreaterThan(sound, 0, "not silent")
                let kept = XCTAttachment(contentsOfFile: clip.cleanVideo)
                kept.name = "\(clip.id) \(quality.resolution.rawValue) \(quality.fps) \(quality.hdr).mov"
                kept.lifetime = .keepAlways
                add(kept)
            }
        }
        XCTAssertFalse(try XCTUnwrap(states.latest).isFront, "flipped four times")
        await withCheckedContinuation { next in camera.stop { next.resume() } }
    }

    private final class States: @unchecked Sendable { var latest: CameraState? }

    private func pictureTimes(_ track: AVAssetTrack, in video: AVAsset) async throws -> [Double] {
        let reader = try AVAssetReader(asset: video), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
        }
        return times.sorted()
    }

    /// The loudest moment, from 0 to 32767.
    private func loudness(of video: AVAsset) async throws -> Int {
        let track = try await video.loadTracks(withMediaType: .audio)[0]
        let reader = try AVAssetReader(asset: video)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(output)
        reader.startReading()
        var peak = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var values = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: values.count * 2, destination: &values)
            peak = max(peak, values.map { abs(Int($0)) }.max() ?? 0)
        }
        return peak
    }
    #endif
}
