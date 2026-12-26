import AVFoundation
import XCTest
@testable import FreerideCamera

final class DepthTests: XCTestCase {
    /// A video of `count` pictures, stored lying on its side as the iPhone does when `turned`.
    private func video(_ size: CGSize, count: Int, turned: Bool = false) async throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        if turned { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<count {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for y in 0..<Int(size.height) { for x in 0..<Int(size.width) { luma[y * row + x] = UInt8(40 + (x + frame * 4) / 16 % 2 * 60 + y * 80 / Int(size.height)) } }
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * Int(size.height) / 2)
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        return url
    }

    /// Nearer towards the bottom, with something near in the middle.
    private func picture(_ width: Int, _ height: Int, _ index: Int) -> [UInt8] {
        (0..<width * height).map { (i: Int) -> UInt8 in
            let x = i % width, y = i / width
            if abs(x - width / 2) < width / 8 { return 200 }
            return UInt8((y * 180 / height + index) % 256)
        }
    }

    func testDepthFileKeepsEveryPicture() throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).depth")
        defer { try? FileManager.default.removeItem(at: url) }
        try DepthFile.write(to: url, width: 280, height: 504, count: 7) { self.picture(280, 504, $0 * 30) }
        let file = try DepthFile(url)
        XCTAssertEqual([file.width, file.height, file.count], [280, 504, 7])
        for index in 0..<7 { XCTAssertEqual(try file.picture(index), picture(280, 504, index * 30)) }
        XCTAssertEqual([file.index(at: -1), file.index(at: 0), file.index(at: 0.1), file.index(at: 99)], [0, 0, 3, 6])
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try DepthFile(url))
    }

    /// The export has every picture at its own time, stands upright, and shows the 3D view with the overlay on top.
    func testExportsIn3D() async throws {
        try? Clip.create(at: Date(timeIntervalSince1970: 3000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 3000))
        defer { try? clip.delete() }
        for turned in [true, false] {
            try? FileManager.default.removeItem(at: clip.cleanVideo)
            try FileManager.default.moveItem(at: try await video(CGSize(width: 1280, height: 720), count: 45, turned: turned), to: clip.cleanVideo)
            var video = try await clip.video()
            video.trim = CMTimeRange(start: CMTime(value: 300, timescale: 600), end: CMTime(value: 900, timescale: 600))
            let depth = DepthMaker.file(clip, video), width = turned ? 280 : 504, height = turned ? 504 : 280
            try FileManager.default.createDirectory(at: depth.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DepthFile.write(to: depth, width: width, height: height, count: 30) { _ in self.picture(width, height, 0) }

            var frames: [[UInt8]] = []
            for is3D in [false, true] {
                // The clip has no ride data, like a video that was added from Photos.
                try await OverlayExporter.export(clip, video: video, style: ExportStyle(overlay: false, is3D: is3D))
                let made = AVURLAsset(url: clip.overlayVideo)
                let track = try await made.loadTracks(withMediaType: .video)[0]
                let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
                let shown = CGRect(origin: .zero, size: size).applying(turn).size
                XCTAssertEqual(shown, turned ? CGSize(width: 720, height: 1280) : CGSize(width: 1280, height: 720))
                let length = try await made.load(.duration).seconds
                XCTAssertEqual(length, 1, accuracy: 0.05)
                let reader = try AVAssetReader(asset: made), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                reader.add(output); reader.startReading()
                var count = 0
                while let sample = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(sample) }
                XCTAssertEqual(count, 30, "3D \(is3D)")
                let generator = AVAssetImageGenerator(asset: made)
                generator.appliesPreferredTrackTransform = true
                let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
                var gray = [UInt8](repeating: 0, count: 90 * 90)
                CGContext(data: &gray, width: 90, height: 90, bitsPerComponent: 8, bytesPerRow: 90, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                    .draw(image, in: CGRect(x: 0, y: 0, width: 90, height: 90))
                frames.append(gray)
                try FileManager.default.removeItem(at: clip.overlayVideo)
            }
            let difference = zip(frames[0], frames[1]).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / 8100
            XCTAssertGreaterThan(difference, 2)
            for frame in frames { XCTAssertTrue((40...220).contains(frame.reduce(0) { $0 + Int($1) } / 8100)) }
        }
    }

    /// The exporter prepares frames while earlier ones are still being drawn. Each has to keep its own depth.
    func testFramesUnderWayKeepTheirOwnDepth() async throws {
        let url = try await video(CGSize(width: 1280, height: 720), count: 1), asset = AVURLAsset(url: url)
        let file = url.appendingPathExtension("depth")
        defer { for file in [url, file] { try? FileManager.default.removeItem(at: file) } }
        try DepthFile.write(to: file, width: 504, height: 280, count: 8) { self.picture(504, 280, $0 * 12) }
        let tracks = try await asset.loadTracks(withMediaType: .video), track = try XCTUnwrap(tracks.first)
        let (instruction, size) = try await Depth3DView.instruction(for: track, depth: DepthFile(file))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let source = try XCTUnwrap(output.copyNextSampleBuffer()?.imageBuffer)

        func draw(atOnce: Int) throws -> [Data] {
            let painter = try XCTUnwrap(Depth3DView.Painter())
            var drawn: [Data] = []
            for first in stride(from: 0, to: 8, by: atOnce) {
                let frames = try (first..<min(8, first + atOnce)).map { index in
                    var made: CVPixelBuffer?
                    CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                        [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
                    let target = try XCTUnwrap(made)
                    return (try painter.draw(source, into: target, at: (Double(index) + 0.5) / DepthFile.fps, instruction), target)
                }
                for (commands, _) in frames { commands.commit() }
                for (commands, target) in frames {
                    commands.waitUntilCompleted()
                    CVPixelBufferLockBaseAddress(target, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(target, .readOnly) }
                    let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(target, 0)), row = CVPixelBufferGetBytesPerRowOfPlane(target, 0)
                    drawn.append((0..<Int(size.height)).reduce(into: Data()) { $0.append(Data(bytes: base + $1 * row, count: Int(size.width))) })
                }
            }
            return drawn
        }
        let alone = try draw(atOnce: 1)
        XCTAssertEqual(Set(alone).count, 8, "every depth picture looks different")
        XCTAssertTrue(try draw(atOnce: 5) == alone)
    }

    /// Before and after: an upright video side by side, a wide one over and under, with the untouched one first.
    func testExportsBesideTheOriginal() async throws {
        try? Clip.create(at: Date(timeIntervalSince1970: 6000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 6000))
        defer { try? clip.delete() }
        var timeline = RideTimeline()
        timeline.record(try HUDTests.sample(), at: 0)
        try JSONEncoder().encode(timeline).write(to: clip.timelineFile)
        for turned in [true, false] {
            try? FileManager.default.removeItem(at: clip.cleanVideo)
            try FileManager.default.moveItem(at: try await self.video(CGSize(width: 1280, height: 720), count: 20, turned: turned), to: clip.cleanVideo)
            let video = try await clip.video()
            for is3D in [false, true] {
                let file = DepthMaker.file(clip, video), width = turned ? 280 : 504, height = turned ? 504 : 280
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try DepthFile.write(to: file, width: width, height: height, count: 20) { _ in self.picture(width, height, 0) }
                try await OverlayExporter.export(clip, video: video, style: ExportStyle(overlay: true, is3D: is3D, besideOriginal: true))
                let whole = try await picture(of: clip.overlayVideo), before = try await picture(of: clip.cleanVideo)
                XCTAssertEqual([whole.width, whole.height], turned ? [1440, 1280] : [1280, 1440])
                let one = CGRect(x: 0, y: 0, width: before.width, height: before.height)
                let first = gray(try XCTUnwrap(whole.cropping(to: one)))
                let second = gray(try XCTUnwrap(whole.cropping(to: one.offsetBy(dx: turned ? one.width : 0, dy: turned ? 0 : one.height))))
                let original = gray(before)
                // The word is in the top tenth.
                XCTAssertLessThan(difference(first[900...], original[900...]), 3, "turned \(turned) 3D \(is3D)")
                XCTAssertGreaterThan(difference(first[..<900], original[..<900]), 0.5, "Original")
                XCTAssertGreaterThan(difference(second[900...], original[900...]), 2, "overlay")
                try FileManager.default.removeItem(at: clip.overlayVideo)
            }
        }
    }

    private func picture(of url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        (generator.requestedTimeToleranceBefore, generator.requestedTimeToleranceAfter) = (.zero, .zero)
        return try await generator.image(at: CMTime(value: 1, timescale: 3)).image
    }

    private func gray(_ image: CGImage) -> [UInt8] {
        var gray = [UInt8](repeating: 0, count: 90 * 90)
        CGContext(data: &gray, width: 90, height: 90, bitsPerComponent: 8, bytesPerRow: 90, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            .draw(image, in: CGRect(x: 0, y: 0, width: 90, height: 90))
        return gray
    }

    private func difference(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Double {
        zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }

    /// The model itself. Longer than one window, so two have to fit together.
    func testMakesDepthForEveryPicture() async throws {
        let url = try await video(CGSize(width: 640, height: 360), count: 80), out = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).depth")
        defer { try? FileManager.default.removeItem(at: out) }
        try await DepthMaker.make(from: AVURLAsset(url: url), to: out)
        let file = try DepthFile(out)
        XCTAssertEqual([file.width, file.height, file.count], [504, 280, 80])
        XCTAssertGreaterThan(Set(try file.picture(20)).count, 20)
    }

    func testStoppedDepthLeavesNothing() async throws {
        let url = try await video(CGSize(width: 640, height: 360), count: 40), out = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).depth")
        let work = Task { try await DepthMaker.make(from: AVURLAsset(url: url), to: out) }
        try await Task.sleep(for: .milliseconds(50))
        work.cancel()
        do { try await work.value; XCTFail("went on") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
    }

    func testAddedVideosAreListedOnceAndStayInPhotos() async throws {
        let before = Set(Clip.all()), date = Date(timeIntervalSince1970: 5000)
        XCTAssertEqual(try Clip.add(photos: [("test-a", date), ("test-b", date), ("test-a", date)]), 2)
        XCTAssertEqual(try Clip.add(photos: [("test-b", date)]), 0)
        let added = Clip.all().filter { !before.contains($0) }
        XCTAssertEqual(Set(added.compactMap(\.photoID)), ["test-a", "test-b"])
        XCTAssertTrue(added.allSatisfy { $0.isImported && !$0.isPending && !$0.hasLocalVideo })
        try await Clip.delete(added)  // would ask, and fail here, if it wanted to delete them from Photos
        XCTAssertEqual(Set(Clip.all()), before)
    }

    func testWantedExportIsRemembered() throws {
        try? Clip.create(at: Date(timeIntervalSince1970: 4000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 4000))
        defer { try? clip.delete() }
        XCTAssertNil(clip.wantedExport)
        clip.wantedExport = ExportStyle(overlay: false, is3D: true)
        XCTAssertEqual(clip.wantedExport, ExportStyle(overlay: false, is3D: true))
        try Data().write(to: clip.folder.appending(path: ".overlay-wanted"))  // as older versions wrote it
        XCTAssertEqual(clip.wantedExport, ExportStyle(overlay: true, is3D: false))
        clip.wantedExport = nil
        XCTAssertNil(clip.wantedExport)
        XCTAssertEqual(ExportStyle(overlay: true, is3D: true).name, " overlay 3D")
    }

    func testTimeLeftFollowsTheActualSpeed() {
        let start = Date(timeIntervalSince1970: 0)
        var left = TimeLeft(start: start)
        XCTAssertEqual(left.text(at: start), "Estimating…")
        left.update(0.01, at: start + 1)
        XCTAssertEqual(left.text(at: start + 1), "Estimating…")
        left.update(0.25, at: start + 10)
        XCTAssertEqual(left.text(at: start + 10), "About 30 seconds left")
        XCTAssertEqual(left.text(at: start + 21), "About 20 seconds left", "counts down between reports")
        left.update(0.25, at: start + 50)
        XCTAssertEqual(left.text(at: start + 50), "About 3 minutes left", "it became slower")
        left.update(1, at: start + 60)
        XCTAssertEqual(left.text(at: start + 61), "A few seconds left")
    }

    /// For a real iPhone: seconds and memory.
    func testSpeed() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("only means something on an iPhone")
        #else
        let url = try await video(CGSize(width: 1920, height: 1080), count: 120, turned: true)
        let out = URL.temporaryDirectory.appending(path: "speed.depth")
        for run in 1...2 {
            let start = Date.now, free = os_proc_available_memory()
            let lowest = LowestMemory()
            try await DepthMaker.make(from: AVURLAsset(url: url), to: out)
            print("SPEED run \(run): \(Date.now.timeIntervalSince(start)) s for 4 s of video, used \((free - lowest.stop()) / 1_000_000) MB of \(free / 1_000_000)")
        }
        XCTAssertEqual(try DepthFile(out).count, 120)
        #endif
    }

    /// For a real iPhone: 4K60 HDR & 1080p60 export wall-clock speed across overlay, 3D, and side-by-side modes.
    func testExportSpeed() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("only means something on an iPhone")
        #else
        try? Clip.create(at: Date(timeIntervalSince1970: 7000)).delete()
        let clip = try Clip.create(at: Date(timeIntervalSince1970: 7000))
        defer { try? clip.delete() }
        var timeline = RideTimeline()
        var sample = try HUDTests.sample()
        for i in 0..<60 {
            sample.heading = (338 + i) % 360
            timeline.record(sample, at: Double(i) / 15.0)
        }
        try JSONEncoder().encode(timeline).write(to: clip.timelineFile)

        // Generate a realistic 4-second 4K 60fps (240 frames) 10-bit HLG HDR turned portrait clip.
        let writer = try AVAssetWriter(outputURL: clip.cleanVideo, fileType: .mov)
        let size = CGSize(width: 3840, height: 2160)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: VideoRecorder.hevcOutputSettings(
            size: size, fps: 60, realTime: false, recommended: nil, hdr: true))
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let buf = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buf, [])
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buf, 0)!.assumingMemoryBound(to: UInt16.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(buf, 0) / 2
        for y in 0..<Int(size.height) {
            for x in 0..<Int(size.width) {
                let v = UInt16(300 + ((x / 32 + y / 32) % 2) * 260) << 6
                yBase[y * yRow + x] = v
            }
        }
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(buf, 1)!.assumingMemoryBound(to: UInt16.self)
        let uvCount = (CVPixelBufferGetBytesPerRowOfPlane(buf, 1) / 2) * (Int(size.height) / 2)
        uvBase.update(repeating: UInt16(512) << 6, count: uvCount)
        CVPixelBufferUnlockBaseAddress(buf, [])
        CVBufferSetAttachment(buf, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        CVBufferSetAttachment(buf, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        for frame in 0..<240 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 60)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        let rideVideo = try await clip.video()
        let depthURL = DepthMaker.file(clip, rideVideo)
        try FileManager.default.createDirectory(at: depthURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try DepthFile.write(to: depthURL, width: 280, height: 504, count: 120) { self.picture(280, 504, $0) }

        let modes: [(String, ExportStyle)] = [
            ("4K60 HDR Overlay", ExportStyle(overlay: true, is3D: false, besideOriginal: false)),
            ("4K60 HDR 3D+Overlay", ExportStyle(overlay: true, is3D: true, besideOriginal: false)),
            ("4K60 HDR 3D+Overlay SideBySide", ExportStyle(overlay: true, is3D: true, besideOriginal: true)),
            ("4K60 HDR 3D only", ExportStyle(overlay: false, is3D: true, besideOriginal: false)),
        ]
        for (name, style) in modes {
            try? FileManager.default.removeItem(at: clip.overlayVideo)
            let start = Date.now
            try await OverlayExporter.export(clip, video: rideVideo, style: style)
            let elapsed = Date.now.timeIntervalSince(start)
            let bytes = (try? clip.overlayVideo.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let mbps = Double(bytes) * 8 / 4.0 / 1_000_000
            print("EXPORT_SPEED \(name): \(String(format: "%.2f", elapsed)) s for 4.0 s video (\(String(format: "%.1f", 240.0 / elapsed)) fps, \(String(format: "%.1f", mbps)) Mbps)")
            try? FileManager.default.removeItem(at: clip.overlayVideo)
        }
        #endif
    }

    private final class LowestMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var lowest = os_proc_available_memory(), isOn = true
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ lowest = min(lowest, os_proc_available_memory()); return isOn }) { usleep(5000) }
            }
        }
        func stop() -> Int { lock.withLock { isOn = false; return lowest } }
    }
}
