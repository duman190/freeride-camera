import AVFoundation
import CoreVideo
import Metal
import XCTest
@testable import FreerideCamera

final class SteepModeTests: XCTestCase {

    // MARK: - F3 / F9: Pure camera capture settings decision

    func testCaptureSettingsAlwaysKeepLensCorrectionAndPickExpectedEIS() {
        let normal = DeviceCamera.captureSettings(
            steep: false, stabilization: .standard, isFront: false, supportsStandard: true, supportsCinematic: true)
        XCTAssertTrue(normal.lensCorrection)
        XCTAssertEqual(normal.stabilization, .cinematic)

        let steepStd = DeviceCamera.captureSettings(
            steep: true, stabilization: .standard, isFront: false, supportsStandard: true, supportsCinematic: true)
        XCTAssertTrue(steepStd.lensCorrection)
        XCTAssertEqual(steepStd.stabilization, .standard)

        let steepCin = DeviceCamera.captureSettings(
            steep: true, stabilization: .cinematic, isFront: false, supportsStandard: true, supportsCinematic: true)
        XCTAssertTrue(steepCin.lensCorrection)
        XCTAssertEqual(steepCin.stabilization, .cinematic)

        let front = DeviceCamera.captureSettings(
            steep: true, stabilization: .standard, isFront: true, supportsStandard: true, supportsCinematic: true)
        XCTAssertTrue(front.lensCorrection)
        XCTAssertEqual(front.stabilization, .cinematic, "front camera must never use rear S stabilization")

        let fallbackStd = DeviceCamera.captureSettings(
            steep: true, stabilization: .standard, isFront: false, supportsStandard: false, supportsCinematic: true)
        XCTAssertEqual(fallbackStd.stabilization, .auto)

        let fallbackCin = DeviceCamera.captureSettings(
            steep: false, stabilization: .cinematic, isFront: false, supportsStandard: true, supportsCinematic: false)
        XCTAssertEqual(fallbackCin.stabilization, .auto)
    }

    // MARK: - F4 / F9: CameraModel S-mode state transitions & zoom lock while recording

    private final class StubCamera: CameraSource, @unchecked Sendable {
        let mediaQueue = DispatchQueue(label: "test.steep.media")
        var onVideo: ((CVPixelBuffer, CMTime) -> Void)?
        var onAudio: ((CMSampleBuffer) -> Void)?
        var onState: ((CameraState) -> Void)?
        var onZoom: ((CGFloat) -> Void)?
        var onInterruption: (() -> Void)?
        let recordingSettings = RecordingSettings(video: nil, audio: nil)

        var steepCalls: [(enabled: Bool, stabilization: SteepStabilization)] = []
        var zoomCalls: [CGFloat] = []
        private var endMovie: ((Error?) -> Void)?

        func previewLayer(front: Bool) -> CALayer { CALayer() }
        func usesMovieRecorder(for quality: VideoQuality) -> Bool { true }
        func startMovie(front: Bool, to url: URL, metadata: [AVMetadataItem],
                        onStart: @escaping @Sendable (CMTime) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) {
            endMovie = onEnd
            onStart(CMClockGetTime(CMClockGetHostTimeClock()))
        }
        func stopMovie(front: Bool) { endMovie?(nil); endMovie = nil }
        func start() {}
        func stop(then done: (@Sendable () -> Void)?) { done?() }
        func flip() {}
        func setQuality(_ quality: VideoQuality) {}
        func setZoom(_ factor: CGFloat, animated: Bool) { zoomCalls.append(factor) }
        func focus(at point: CGPoint) {}
        func setOrientationLocked(_ locked: Bool) {}
        func setSteep(_ enabled: Bool, stabilization: SteepStabilization) {
            steepCalls.append((enabled, stabilization))
        }
    }

    @MainActor
    func testZoomAndPinchAreIgnoredWhileRecordingInSteepMode() async throws {
        let defaultsKey = "steepStabilization"
        let saved = UserDefaults.standard.string(forKey: defaultsKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: defaultsKey) }
            else { UserDefaults.standard.removeObject(forKey: defaultsKey) }
        }
        UserDefaults.standard.removeObject(forKey: defaultsKey)

        let stub = StubCamera()
        let model = CameraModel(source: stub)
        let options = ZoomOption.options(switchOvers: [2, 10], sensorCrops: [4], multiplier: 0.5, maxFactor: 30)
        stub.onState?(CameraState(zoomOptions: options, zoom: 2, maxZoom: 30, displayMultiplier: 0.5))

        // Enter S mode (defaults to .standard)
        XCTAssertEqual(model.steepStabilization, .standard)
        model.selectSteep()
        XCTAssertTrue(model.camera.isSteep)
        XCTAssertEqual(model.zoom, 1)
        XCTAssertEqual(stub.steepCalls.last?.enabled, true)
        XCTAssertEqual(stub.steepCalls.last?.stabilization, .standard)

        // Toggle stabilization before recording
        model.selectSteepStabilization(.cinematic)
        XCTAssertEqual(model.steepStabilization, .cinematic)
        XCTAssertEqual(stub.steepCalls.last?.stabilization, .cinematic)

        // Start recording in S mode -> zoom buttons, pinches, and stab changes must all be ignored (F4)
        model.toggleRecording()
        XCTAssertTrue(model.isRecording)
        let steepCountBefore = stub.steepCalls.count
        let zoomCountBefore = stub.zoomCalls.count

        model.select(options[1])          // 1x tap
        model.pinchZoom(4.0)              // pinch
        model.selectSteepStabilization(.standard)
        XCTAssertTrue(model.camera.isSteep)
        XCTAssertEqual(model.zoom, 1)
        XCTAssertEqual(stub.steepCalls.count, steepCountBefore, "must not leave S or switch EIS while recording")
        XCTAssertEqual(stub.zoomCalls.count, zoomCountBefore, "must not zoom while recording in S")

        // Stop recording and clean up the temporary clip folder
        let beforeFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)) ?? [])
        model.stopRecording()
        try await Task.sleep(for: .milliseconds(150))
        let afterFolders = Set((try? FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)) ?? [])
        for name in afterFolders.subtracting(beforeFolders) {
            try? FileManager.default.removeItem(at: URL.documentsDirectory.appending(path: name))
        }

        // Outside recording, tapping a normal zoom exits S cleanly
        model.select(options[1])
        XCTAssertFalse(model.camera.isSteep)
        XCTAssertEqual(stub.steepCalls.last?.enabled, false)
        XCTAssertEqual(stub.zoomCalls.last, options[1].factor)

        // While recording outside S, zooming works normally and S stays disabled
        model.toggleRecording()
        XCTAssertTrue(model.isRecording)
        model.selectSteep()
        XCTAssertFalse(model.camera.isSteep, "cannot enter S mid-recording")
        model.select(options[2])
        XCTAssertEqual(model.zoom, options[2].factor)
        model.pinchZoom(5.0)
        XCTAssertEqual(model.zoom, 5.0)

        let beforeFolders2 = Set((try? FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)) ?? [])
        model.stopRecording()
        try await Task.sleep(for: .milliseconds(150))
        let afterFolders2 = Set((try? FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path)) ?? [])
        for name in afterFolders2.subtracting(beforeFolders2) {
            try? FileManager.default.removeItem(at: URL.documentsDirectory.appending(path: name))
        }
    }

    // MARK: - F5 / F6 / F7: Projected-horizon guide math

    func testHorizonGuideAllFourOrientationsLevelAndAimedDown() throws {
        let previewSize = CGSize(width: 450, height: 800)  // 9:16 portrait preview bounds
        let fov = 106.2

        // (screenRotation, level gravity, aimed-down pitch degrees, aimed-down gravity)
        let cases: [(rot: Int, level: HorizonGuide.Gravity, pitchDeg: Double, aimed: HorizonGuide.Gravity)] = {
            let pPort = 30.0 * .pi / 180
            let pLand = 20.0 * .pi / 180
            return [
                (0,   .init(x: 0, y: -1, z: 0), 30, .init(x: 0, y: -cos(pPort), z: -sin(pPort))),
                (90,  .init(x: -1, y: 0, z: 0), 20, .init(x: -cos(pLand), y: 0, z: -sin(pLand))),
                (180, .init(x: 0, y: 1, z: 0),  30, .init(x: 0, y: cos(pPort), z: -sin(pPort))),
                (270, .init(x: 1, y: 0, z: 0),  20, .init(x: cos(pLand), y: 0, z: -sin(pLand))),
            ]
        }()

        for c in cases {
            let landscape = c.rot % 180 != 0
            let uprightW = landscape ? previewSize.height : previewSize.width
            let uprightH = landscape ? previewSize.width : previewSize.height

            let levelProj = HorizonGuide.project(
                gravity: c.level, screenRotation: c.rot, previewSize: previewSize,
                previewLongSideFOVDegrees: fov, recordingCropFactor: 1.05)
            XCTAssertEqual(levelProj.roll, 0, accuracy: 1e-6, "rot \(c.rot) level roll")
            XCTAssertEqual(levelProj.pitch, 0, accuracy: 1e-6, "rot \(c.rot) level pitch")
            XCTAssertEqual(try XCTUnwrap(levelProj.yRecorded), 0.5, accuracy: 1e-6, "rot \(c.rot) level y")
            let (la, lb) = try XCTUnwrap(levelProj.lineSegment, "rot \(c.rot) level line")
            XCTAssertEqual(la.y, uprightH * 0.5, accuracy: 1e-3, "rot \(c.rot) horizontal center")
            XCTAssertEqual(lb.y, uprightH * 0.5, accuracy: 1e-3, "rot \(c.rot) horizontal center")
            // Clipped to free middle third (F7)
            XCTAssertEqual(min(la.x, lb.x), uprightW * HorizonGuide.middleMinX, accuracy: 1e-3, "rot \(c.rot) middle left")
            XCTAssertEqual(max(la.x, lb.x), uprightW * HorizonGuide.middleMaxX, accuracy: 1e-3, "rot \(c.rot) middle right")

            let aimedProj = HorizonGuide.project(
                gravity: c.aimed, screenRotation: c.rot, previewSize: previewSize,
                previewLongSideFOVDegrees: fov, recordingCropFactor: 1.05)
            XCTAssertEqual(aimedProj.roll, 0, accuracy: 1e-6, "rot \(c.rot) aimed roll")
            XCTAssertEqual(aimedProj.pitch * 180 / .pi, c.pitchDeg, accuracy: 1e-6, "rot \(c.rot) aimed pitch")
            let yRec = try XCTUnwrap(aimedProj.yRecorded)
            XCTAssertLessThan(yRec, 0.35, "rot \(c.rot) horizon high in frame")
            XCTAssertGreaterThan(yRec, 0.15, "rot \(c.rot) horizon inside frame")
            let (aa, ab) = try XCTUnwrap(aimedProj.lineSegment, "rot \(c.rot) aimed line")
            XCTAssertEqual(aa.y, ab.y, accuracy: 1e-3, "rot \(c.rot) unrolled aimed line is horizontal")
            XCTAssertLessThan(aa.y, uprightH * 0.5, "rot \(c.rot) aimed line above center")
        }
    }

    func testHorizonLineTiltsWithRollAndHidesWhenAimedStraightDown() throws {
        let previewSize = CGSize(width: 450, height: 800)
        // Rolled 15 deg clockwise in portrait while aimed 25 deg down
        let roll = 15.0 * .pi / 180, pitch = 25.0 * .pi / 180
        let g = HorizonGuide.Gravity(x: sin(roll) * cos(pitch), y: -cos(roll) * cos(pitch), z: -sin(pitch))
        let proj = HorizonGuide.project(
            gravity: g, screenRotation: 0, previewSize: previewSize,
            previewLongSideFOVDegrees: 106.2, recordingCropFactor: 1.05)
        XCTAssertEqual(proj.roll, roll, accuracy: 1e-6)
        let (a, b) = try XCTUnwrap(proj.lineSegment)
        let slope = (b.y - a.y) / (b.x - a.x)
        // Phone turned clockwise -> real horizon tilts counterclockwise on screen (dy/dx < 0 in UIKit y-down)
        XCTAssertEqual(slope, -tan(roll), accuracy: 1e-4)

        // Aimed straight down (gx^2 + gy^2 < 0.05) skips drawing (F5)
        let down = HorizonGuide.project(
            gravity: .init(x: 0.05, y: -0.05, z: -0.997), screenRotation: 0, previewSize: previewSize,
            previewLongSideFOVDegrees: 106.2, recordingCropFactor: 1.05)
        XCTAssertNil(down.lineSegment)
        XCTAssertNil(down.yRecorded)
    }

    func testSeparatePreviewAndRecordingFOVsKeepLineAndBandExact() throws {
        // F6: when the recording crops more than preview (e.g. 1.20x), the band drawn on preview
        // sits closer to center, and the drawn horizon line crosses its exact top/bottom edges when yRecorded hits 0.25 / 0.30.
        let previewSize = CGSize(width: 450, height: 800)
        let fov = 106.2
        let crop = 1.20

        for rot in [0, 90, 270] {
            let landscape = rot % 180 != 0
            let uprightH = landscape ? previewSize.width : previewSize.height
            let tanHalfLong = tan(fov * .pi / 360)
            let tanHalfVFOVPreview = landscape ? tanHalfLong * (450.0 / 800.0) : tanHalfLong
            let tanHalfVFOVRec = tanHalfVFOVPreview / crop

            for targetY in [HorizonGuide.targetTopRecorded, HorizonGuide.targetBottomRecorded] {
                let tanPitch = 2 * (0.5 - targetY) * tanHalfVFOVRec
                let pitch = atan(tanPitch)
                let g: HorizonGuide.Gravity = switch rot {
                case 90:  .init(x: -cos(pitch), y: 0, z: -sin(pitch))
                case 270: .init(x: cos(pitch), y: 0, z: -sin(pitch))
                default:  .init(x: 0, y: -cos(pitch), z: -sin(pitch))
                }
                let proj = HorizonGuide.project(
                    gravity: g, screenRotation: rot, previewSize: previewSize,
                    previewLongSideFOVDegrees: fov, recordingCropFactor: crop)
                XCTAssertEqual(try XCTUnwrap(proj.yRecorded), targetY, accuracy: 1e-6)
                let expectedBandPreview = targetY == HorizonGuide.targetTopRecorded ? proj.bandTopPreview : proj.bandBottomPreview
                // Band must sit inward (closer to 0.5) compared to recorded edge because preview is wider than recording.
                XCTAssertGreaterThan(expectedBandPreview, targetY)
                let (a, b) = try XCTUnwrap(proj.lineSegment)
                let drawnNormY = Double((a.y + b.y) * 0.5 / uprightH)
                XCTAssertEqual(drawnNormY, expectedBandPreview, accuracy: 1e-5,
                               "rot \(rot) drawn line must align with preview band edge when yRecorded == \(targetY)")
            }
        }
    }

    func testAlignmentHysteresisAndBuzzCooldown() {
        var state = HorizonGuide.AlignmentState()
        XCTAssertFalse(state.update(yRecorded: 0.40, now: 0))
        XCTAssertFalse(state.isAligned)

        // Enter 25%–30% -> turns green and buzzes once
        XCTAssertTrue(state.update(yRecorded: 0.27, now: 10.0))
        XCTAssertTrue(state.isAligned)

        // Stays green inside 22%–33% hysteresis margin without buzzing again
        XCTAssertFalse(state.update(yRecorded: 0.325, now: 10.2))
        XCTAssertTrue(state.isAligned)
        XCTAssertFalse(state.update(yRecorded: 0.225, now: 10.4))
        XCTAssertTrue(state.isAligned)

        // Leaves 22%–33% -> turns amber
        XCTAssertFalse(state.update(yRecorded: 0.34, now: 10.6))
        XCTAssertFalse(state.isAligned)

        // Re-enters within 2 s cooldown -> turns green, no buzz
        XCTAssertFalse(state.update(yRecorded: 0.27, now: 11.5))
        XCTAssertTrue(state.isAligned)

        // Leaves and re-enters after 2 s cooldown -> buzzes again
        XCTAssertFalse(state.update(yRecorded: 0.20, now: 11.8))
        XCTAssertFalse(state.isAligned)
        XCTAssertTrue(state.update(yRecorded: 0.28, now: 12.1))
        XCTAssertTrue(state.isAligned)

        // Nil resets alignment
        XCTAssertFalse(state.update(yRecorded: nil, now: 12.2))
        XCTAssertFalse(state.isAligned)
    }

    // MARK: - 3D Tilt ExportStyle & GPU Rendering Verification

    func testExportStyleTiltDefaultsAndBackwardsCompatibility() throws {
        XCTAssertEqual(Depth3DView.defaultTilt, .off)
        XCTAssertEqual(Depth3DView.defaultDown, 0)
        XCTAssertEqual(Depth3DView.Tilt.low.radians, 0.06, accuracy: 1e-6)
        XCTAssertEqual(Depth3DView.Tilt.high.radians, 0.12, accuracy: 1e-6)

        XCTAssertEqual(ExportStyle(overlay: true, is3D: true, tilt: .off).name, " overlay 3D")
        XCTAssertEqual(ExportStyle(overlay: true, is3D: true, tilt: .low).name, " overlay 3D tilt-low")
        XCTAssertEqual(ExportStyle(overlay: true, is3D: true, tilt: .high).name, " overlay 3D tilt-high")
        XCTAssertEqual(ExportStyle(overlay: true, is3D: false, tilt: .high).name, " overlay")

        // Legacy saved `.overlay-wanted` without `tilt` decodes cleanly to `.off`
        let legacy = try JSONDecoder().decode(ExportStyle.self, from: Data(#"{"overlay":true,"is3D":true,"besideOriginal":false}"#.utf8))
        XCTAssertEqual(legacy.tilt, .off)

        let roundTrip = ExportStyle(overlay: false, is3D: true, besideOriginal: true, tilt: .high)
        XCTAssertEqual(try JSONDecoder().decode(ExportStyle.self, from: JSONEncoder().encode(roundTrip)), roundTrip)
    }

    func testDepth3DTiltOffPreservesTopHorizonWhileHighCropsTop() throws {
        guard let painter = Depth3DView.Painter() else {
            throw XCTSkip("Metal unavailable in this environment")
        }
        // Test both portrait and landscape frames with a bright sky band in the top 15% and dark ground below.
        for (name, size) in [("portrait", CGSize(width: 540, height: 960)), ("landscape", CGSize(width: 960, height: 540))] {
            let w = Int(size.width), h = Int(size.height)
            let depthURL = FileManager.default.temporaryDirectory.appending(path: "steep-test-depth-\(name).bin")
            defer { try? FileManager.default.removeItem(at: depthURL) }
            let depthW = w < h ? 18 : 32, depthH = w < h ? 32 : 18
            try DepthFile.write(to: depthURL, width: depthW, height: depthH, count: 1) { _ in
                [UInt8](repeating: 0, count: depthW * depthH)
            }
            let depth = try DepthFile(depthURL)

            let src = try makeStripedNV12(width: w, height: h, splitY: Int(Double(h) * 0.16))
            let outOff = try makeBlankNV12(width: w, height: h)
            let outHigh1 = try makeBlankNV12(width: w, height: h)
            let outHigh2 = try makeBlankNV12(width: w, height: h)

            let placement = HUDPlacement(size: size)
            let instOff = Depth3DView.Instruction(
                track: 1, depth: depth, start: 0, placement: placement, storedSize: size,
                samples: 1, size: size, place: .zero, down: Depth3DView.Tilt.off.radians)
            let instHigh = Depth3DView.Instruction(
                track: 1, depth: depth, start: 0, placement: placement, storedSize: size,
                samples: 1, size: size, place: .zero, down: Depth3DView.Tilt.high.radians)

            let cmdOff = try painter.draw(src, into: outOff, at: 0, instOff)
            cmdOff.commit(); cmdOff.waitUntilCompleted()
            let cmdHigh1 = try painter.draw(src, into: outHigh1, at: 0, instHigh)
            cmdHigh1.commit(); cmdHigh1.waitUntilCompleted()
            let cmdHigh2 = try painter.draw(src, into: outHigh2, at: 0, instHigh)
            cmdHigh2.commit(); cmdHigh2.waitUntilCompleted()

            // Top row (y = 8% of height) in Tilt.off stays bright sky; Tilt.high crops past 16% so it samples dark ground!
            let yProbe = Int(Double(h) * 0.08)
            let lumaOff = readLuma(outOff, x: w / 2, y: yProbe)
            let lumaHigh = readLuma(outHigh1, x: w / 2, y: yProbe)
            XCTAssertGreaterThan(lumaOff, 200, "\(name): tilt Off should preserve top sky/horizon")
            XCTAssertLessThan(lumaHigh, 100, "\(name): tilt High (0.12) crops top sky/horizon")

            // Repeated Tilt.high renders are pixel-identical
            XCTAssertEqual(lumaBytes(outHigh1), lumaBytes(outHigh2), "\(name): tilt High output is deterministic")
        }
    }

    func testDepthNormalizationIgnoresBriefCloseUpGloveWipe() throws {
        // Simulate 100 sampled frames: 98 normal downhill frames (0.0..1.0) + 2 frames where a glove blocks the lens (8.0).
        let lows = Array(repeating: Float(0.05), count: 98) + [Float(2.0), Float(2.5)]
        let highs = Array(repeating: Float(1.0), count: 98) + [Float(8.0), Float(9.0)]
        let bounds = try XCTUnwrap(DepthMaker.normalizationBounds(frameLows: lows, frameHighs: highs))
        XCTAssertEqual(bounds.low, 0.05, accuracy: 1e-4)
        XCTAssertEqual(bounds.high, 1.0, accuracy: 1e-4, "brief glove wipe must not crush downhill depth scale")
    }

    func testBilateralReliefAvoidsBrightAndDarkHaloAroundForegroundTree() throws {
        guard let painter = Depth3DView.Painter() else {
            throw XCTSkip("Metal unavailable in this environment")
        }
        let w = 540, h = 960
        let size = CGSize(width: w, height: h)
        let depthURL = FileManager.default.temporaryDirectory.appending(path: "halo-free-tree-depth.bin")
        defer { try? FileManager.default.removeItem(at: depthURL) }
        let dw = 54, dh = 96
        // Background snow at depth 110; dark foreground tree rectangle in center at depth 220 (step jump = 110/255 = 0.43).
        try DepthFile.write(to: depthURL, width: dw, height: dh, count: 1) { _ in
            var pts = [UInt8](repeating: 110, count: dw * dh)
            for y in 36..<60 {
                for x in 18..<36 { pts[y * dw + x] = 220 }
            }
            return pts
        }
        let depth = try DepthFile(depthURL)

        let src = try makeBlankNV12(width: w, height: h)
        CVPixelBufferLockBaseAddress(src, [])
        let yBase = CVPixelBufferGetBaseAddressOfPlane(src, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
        for y in 0..<h {
            memset(yBase + y * yStride, 140, w)  // flat mid-shaded snow
            if y >= 360 && y < 600 {
                memset(yBase + y * yStride + 180, 28, 180)  // dark pine tree
            }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(src, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(src, 1) * CVPixelBufferGetHeightOfPlane(src, 1))
        CVPixelBufferUnlockBaseAddress(src, [])

        let out = try makeBlankNV12(width: w, height: h)
        let inst = Depth3DView.Instruction(
            track: 1, depth: depth, start: 0, placement: HUDPlacement(size: size), storedSize: size,
            samples: 1, size: size, place: .zero, down: 0)
        let cmd = try painter.draw(src, into: out, at: 0, inst)
        cmd.commit(); cmd.waitUntilCompleted()

        // Probe snow 30..80 px outside the right edge of the tree (where the old Gaussian tail produced a strong dark moat / bright halo).
        for dx in stride(from: 40, through: 90, by: 10) {
            let luma = Int(readLuma(out, x: 360 + dx, y: 480))
            XCTAssertEqual(luma, 140, accuracy: 4, "snow \(dx)px outside foreground tree should not have a relief halo")
        }
    }

    private func makeBlankNV12(width: Int, height: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
        return try XCTUnwrap(pb)
    }

    private func makeStripedNV12(width: Int, height: Int, splitY: Int) throws -> CVPixelBuffer {
        let pb = try makeBlankNV12(width: width, height: height)
        CVPixelBufferLockBaseAddress(pb, [])
        let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for y in 0..<height {
            memset(yBase + y * yStride, y < splitY ? 225 : 40, width)
        }
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
        memset(uvBase, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    private func readLuma(_ pb: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        return base[y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0) + x]
    }

    private func lumaBytes(_ pb: CVPixelBuffer) -> Data {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        var out = Data(capacity: w * h)
        for y in 0..<h {
            out.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: w)
        }
        return out
    }
}
