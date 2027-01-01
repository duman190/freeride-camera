import Accelerate
@preconcurrency import AVFoundation
import CoreML

/// Works out, on the phone, how near everything in a video is.
///
/// The model is Video Depth Anything Small (Apache-2.0). It looks at 32 pictures together, which keeps the depth steady.
enum DepthMaker {
    enum Failure: LocalizedError {
        case tooLong, noVideo, model
        var errorDescription: String? {
            switch self {
            case .tooLong: "3D works on videos of up to \(Int(DepthMaker.longest / 60)) minutes. Trim this one in Photos first."
            case .noVideo: "The video couldn't be read."
            case .model: "The depth couldn't be worked out."
            }
        }
    }

    static let longest = 180.0
    /// Pictures per second that the model looks at. The ones between are filled in, which takes half the time and looks the same.
    private static let looks = DepthFile.fps / 2

    /// Kept where iOS may clear it when storage runs low: it can always be made again.
    private static func folder(_ clip: Clip) -> URL { .cachesDirectory.appending(path: "Depth/\(clip.id)") }
    static func forget(_ clip: Clip) { try? FileManager.default.removeItem(at: folder(clip)) }

    /// A new trim needs new depth.
    static func file(_ clip: Clip, _ video: RideVideo) -> URL {
        let part = video.trim.map { "\(Int($0.start.seconds * 1000))-\(Int($0.duration.seconds * 1000))" } ?? "all"
        return folder(clip).appending(path: "\(part).depth")
    }

    static func isReady(_ clip: Clip, _ video: RideVideo) -> Bool { FileManager.default.fileExists(atPath: file(clip, video).path) }

    private static let turns = Turns()
    private actor Turns {
        private var isTaken = false
        func take() async throws {
            while isTaken { try await Task.sleep(for: .milliseconds(100)) }
            isTaken = true
        }
        func give() { isTaken = false }
    }

    static func depth(for clip: Clip, video: RideVideo, progress: @escaping @Sendable (Double) -> Void) async throws -> DepthFile {
        // One at a time: it needs a lot of memory, and the player and an export may want the same.
        try await turns.take()
        defer { Task { await turns.give() } }
        let url = file(clip, video)
        if let ready = try? DepthFile(url) { return ready }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await make(from: video.playable(), to: url, progress: progress)
        return try DepthFile(url)
    }

    static func make(from asset: AVAsset, to url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let length = try await asset.load(.duration)
        guard length.seconds <= longest else { throw Failure.tooLong }
        let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
        let placement = HUDPlacement(transform: turn, size: size)
        let isUpright = placement.uprightSize.height >= placement.uprightSize.width
        let width = isUpright ? 280 : 504, height = isUpright ? 504 : 280
        let input = CGSize(width: width, height: height)

        // Upright and exactly as large as the model wants them.
        let scaled = AVMutableVideoComposition()
        scaled.renderSize = input
        scaled.frameDuration = CMTime(value: 1, timescale: CMTimeScale(looks))
        scaled.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        scaled.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        scaled.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(placement.transform.concatenating(CGAffineTransform(
            scaleX: input.width / placement.uprightSize.width, y: input.height / placement.uprightSize.height)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: length)
        instruction.layerInstructions = [layer]
        scaled.instructions = [instruction]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.videoComposition = scaled
        output.alwaysCopiesSampleData = false
        reader.add(output)

        let stop = Stop()
        nonisolated(unsafe) let unsafeReader = reader
        nonisolated(unsafe) let unsafeOutput = output
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
                DispatchQueue(label: "depth", qos: .userInitiated).async {
                    next.resume(with: Result {
                        let job = Job(reader: unsafeReader, output: unsafeOutput, width: width, height: height, url: url,
                                      expected: max(1, length.seconds * DepthFile.fps), stop: stop, progress: progress)
                        defer { job.end() }
                        try job.run(DepthMaker.model(isUpright: isUpright))
                    })
                }
            }
        } onCancel: {
            stop.now()
        }
    }

    private final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var isStopped = false
        func now() { lock.withLock { isStopped = true } }
        func check() throws { if lock.withLock({ isStopped }) { throw CancellationError() } }
    }

    private static func model(isUpright: Bool) throws -> MLModel {
        guard let url = Bundle.main.url(forResource: "VideoDepth", withExtension: "mlmodelc") else { throw Failure.model }
        let configuration = MLModelConfiguration()
        configuration.functionName = isUpright ? "portrait" : "landscape"
        #if targetEnvironment(simulator)
        configuration.computeUnits = .cpuOnly
        #else
        configuration.computeUnits = .cpuAndGPU
        #endif
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Robust clip-wide depth bounds from per-frame `p2` and `p98` samples so a brief glove or board wipe
    /// near the lens never crushes the entire run's 3D depth range.
    static func normalizationBounds(frameLows: [Float], frameHighs: [Float]) -> (low: Float, high: Float)? {
        guard !frameLows.isEmpty, !frameHighs.isEmpty else { return nil }
        let lows = frameLows.sorted()
        let highs = frameHighs.sorted()
        let low = lows[min(lows.count / 10, lows.count - 1)]
        let high = highs[min(highs.count * 90 / 100, highs.count - 1)]
        guard low.isFinite, high.isFinite else { return nil }
        return (low, high)
    }

    /// One video. The next pictures are read while the GPU works on the ones before.
    private final class Job {
        let reader: AVAssetReader, output: AVAssetReaderOutput
        let width, height: Int
        let url: URL
        let expected: Double
        let stop: Stop
        let progress: (Double) -> Void
        var points: Int { width * height }

        private let raw: URL
        private var rawFile: FileHandle?
        private var count = 0
        private var frameLows: [Float] = []
        private var frameHighs: [Float] = []
        private var last: [Float]?

        init(reader: AVAssetReader, output: AVAssetReaderOutput, width: Int, height: Int, url: URL, expected: Double,
             stop: Stop, progress: @escaping (Double) -> Void) {
            (self.reader, self.output, self.width, self.height, self.url) = (reader, output, width, height, url)
            (self.expected, self.stop, self.progress) = (expected, stop, progress)
            raw = .temporaryDirectory.appending(path: "\(UUID().uuidString).depth")
        }

        func end() {
            if reader.status == .reading { reader.cancelReading() }
            try? rawFile?.close()
            try? FileManager.default.removeItem(at: raw)
        }

        private func start() throws {
            guard reader.startReading() else { throw reader.error ?? Failure.noVideo }
            try Data().write(to: raw)
            rawFile = try FileHandle(forWritingTo: raw)
        }

        private func next() throws -> CVPixelBuffer? {
            try stop.check()
            while let sample = output.copyNextSampleBuffer() {
                if let picture = CMSampleBufferGetImageBuffer(sample) { return picture }
            }
            if reader.status == .failed { throw reader.error ?? Failure.noVideo }
            return nil
        }

        private static let byteToFloat16: [Float16] = (0..<256).map { Float16($0) / 255 }

        /// Also fills in the picture between this one and the last.
        private func keep(_ depth: [Float]) throws {
            if let last {
                var mid = [Float](repeating: 0, count: points)
                var half: Float = 0.5
                vDSP_vasm(last, 1, depth, 1, &half, &mid, 1, vDSP_Length(points))
                try store(mid)
            }
            try store(depth)
            last = depth
        }

        private func store(_ depth: [Float]) throws {
            let n = points
            var small = [Float16](repeating: 0, count: n)
            depth.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) in
                small.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) in
                    var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcRaw.baseAddress!),
                                               height: 1, width: vImagePixelCount(n), rowBytes: n * 4)
                    var dstBuf = vImage_Buffer(data: dstRaw.baseAddress!,
                                               height: 1, width: vImagePixelCount(n), rowBytes: n * 2)
                    vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
                }
            }
            if count % 6 == 0 {
                let sampleCount = (n + 12) / 13
                var frameSample: [Float] = []
                frameSample.reserveCapacity(sampleCount)
                small.withUnsafeBufferPointer { buf in
                    var i = 0
                    while i < n {
                        frameSample.append(Float(buf[i]))
                        i += 13
                    }
                }
                if !frameSample.isEmpty {
                    frameSample.sort()
                    frameLows.append(frameSample[frameSample.count * 2 / 100])
                    frameHighs.append(frameSample[min(frameSample.count * 98 / 100, frameSample.count - 1)])
                }
            }
            try small.withUnsafeBytes { try rawFile?.write(contentsOf: $0) }
            count += 1
            if count % 5 == 0 { progress(min(0.99, Double(count) / expected)) }
        }

        /// One scale for the whole video, so nothing pumps.
        private func save() throws {
            if let last { try store(last) }
            try rawFile?.close()
            rawFile = nil
            guard count > 0, let bounds = DepthMaker.normalizationBounds(frameLows: frameLows, frameHighs: frameHighs) else {
                throw Failure.noVideo
            }
            let (low, high) = bounds
            var scale = 255 / max(high - low, 1e-6)
            var offset = -low * scale + 0.5  // +0.5 for fast truncation rounding via vDSP_vfixu8
            var minVal: Float = 0, maxVal: Float = 255
            let all = try Data(contentsOf: raw, options: .alwaysMapped)
            let n = points
            var floatScratch = [Float](repeating: 0, count: n)
            try DepthFile.write(to: url, width: width, height: height, count: count) { index in
                try stop.check()
                return all.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [UInt8] in
                    let srcPtr = bytes.baseAddress!.advanced(by: index * n * 2)
                    floatScratch.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) in
                        var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcPtr),
                                                   height: 1, width: vImagePixelCount(n), rowBytes: n * 2)
                        var dstBuf = vImage_Buffer(data: dstRaw.baseAddress!,
                                                   height: 1, width: vImagePixelCount(n), rowBytes: n * 4)
                        vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
                    }
                    vDSP_vsmsa(floatScratch, 1, &scale, &offset, &floatScratch, 1, vDSP_Length(n))
                    vDSP_vclip(floatScratch, 1, &minVal, &maxVal, &floatScratch, 1, vDSP_Length(n))
                    var out = [UInt8](repeating: 0, count: n)
                    vDSP_vfixu8(floatScratch, 1, &out, 1, vDSP_Length(n))
                    return out
                }
            }
            progress(1)
        }

        /// What the model sees at once.
        private final class Window: @unchecked Sendable {
            let frames: MLMultiArray
            var isFirst = false, isLast = false
            /// Where the new pictures begin, and how many there are.
            var begin = 0, fresh = 0
            init(_ shape: [Int]) throws { frames = try MLMultiArray(shape: shape as [NSNumber], dataType: .float16) }
        }
        private let length = 32, overlap = 10, blend = 8
        private var anchors: [[Float]] = [], waiting: [[Float]] = []

        /// As in the model's own `infer_video_depth`: windows of 32 pictures. Each starts with ten the previous window saw,
        /// two from longer ago to match the scale and eight to blend over.
        func run(_ model: MLModel) throws {
            let shape = [length, 3, height, width]
            var spare = [try Window(shape), try Window(shape)]
            try start()
            var window = try prepare(spare.removeLast(), after: nil), done: (Window, MLMultiArray)?
            while let current = window {
                let work = Prediction(model, current.frames)
                defer { work.wait() }  // it still reads the pictures
                if let (window, result) = done {
                    try autoreleasepool { try finish(window, result) }
                    spare.append(window)
                }
                let next = current.isLast ? nil : try autoreleasepool { try prepare(spare.popLast() ?? Window(shape), after: current) }
                done = (current, try work.result())
                window = next
            }
            if let (window, result) = done { try finish(window, result) }
            for depth in waiting { try keep(depth) }  // the video ended exactly with a window
            try save()
        }

        private final class Prediction: @unchecked Sendable {
            private let group = DispatchGroup()
            private var answer: Result<MLMultiArray, Error> = .failure(Failure.model)

            init(_ model: MLModel, _ frames: MLMultiArray) {
                nonisolated(unsafe) let (model, frames) = (model, frames)
                DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
                    answer = Result {
                        try autoreleasepool {
                            let input = try MLDictionaryFeatureProvider(dictionary: ["frames": MLFeatureValue(multiArray: frames)])
                            guard let depth = try model.prediction(from: input).featureValue(for: "depth")?.multiArrayValue else { throw Failure.model }
                            return depth
                        }
                    }
                }
            }

            func wait() { group.wait() }
            func result() throws -> MLMultiArray {
                wait()
                return try answer.get()
            }
        }

        /// Reads the next pictures. Nil when there are none left.
        private func prepare(_ window: Window, after before: Window?) throws -> Window? {
            let part = 3 * points  // one picture
            let seenBefore = [0, 12, 24, 25, 26, 27, 28, 29, 30, 31]
            (window.isFirst, window.isLast, window.begin, window.fresh) = (before == nil, false, before == nil ? 0 : overlap, 0)
            try window.frames.withUnsafeMutableBytes { bytes, strides in
                guard strides == [part, points, width, 1] else { throw Failure.model }
                let all = bytes.bindMemory(to: Float16.self).baseAddress!
                before?.frames.withUnsafeBytes { bytes in
                    let old = bytes.bindMemory(to: Float16.self).baseAddress!
                    for (to, from) in seenBefore.enumerated() { (all + to * part).update(from: old + from * part, count: part) }
                }
                for slot in window.begin..<length {
                    if !window.isLast, let picture = try next() {
                        fill(all + slot * part, from: picture)
                        window.fresh += 1
                    } else {
                        window.isLast = true
                        guard window.fresh > 0 else { break }
                        (all + slot * part).update(from: all + (slot - 1) * part, count: part)  // hold the last one
                    }
                }
            }
            return window.fresh > 0 ? window : nil
        }

        /// Brings a window's depth to the scale of the one before and blends the two.
        private func finish(_ window: Window, _ result: MLMultiArray) throws {
            try stop.check()
            var scale: Float = 1, shift: Float = 0
            if !window.isFirst { (scale, shift) = fit([depth(result, 0), depth(result, 1)], to: anchors) }
            var zero: Float = 0
            func aligned(_ slot: Int) -> [Float] {
                var depth = self.depth(result, slot)
                if !window.isFirst {
                    vDSP_vsmsa(depth, 1, &scale, &shift, &depth, 1, vDSP_Length(points))
                    vDSP_vthr(depth, 1, &zero, &depth, 1, vDSP_Length(points))
                }
                return depth
            }
            var blended = [Float](repeating: 0, count: points)
            for (index, old) in waiting.enumerated() {
                let new = aligned(overlap - blend + index)
                var k = Float(index) / Float(blend - 1)
                vDSP_vintb(old, 1, new, 1, &k, &blended, 1, vDSP_Length(points))
                try keep(blended)
            }
            anchors = [anchors.first ?? aligned(0), aligned(12)]
            waiting = []
            for slot in window.begin..<(window.begin + window.fresh) {
                let depth = aligned(slot)
                if !window.isLast, slot >= length - blend { waiting.append(depth) } else { try keep(depth) }
            }
        }

        private func fill(_ target: UnsafeMutablePointer<Float16>, from picture: CVPixelBuffer) {
            CVPixelBufferLockBaseAddress(picture, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
            let row = CVPixelBufferGetBytesPerRow(picture)
            let from = CVPixelBufferGetBaseAddress(picture)!.assumingMemoryBound(to: UInt8.self)
            let dstR = target
            let dstG = target + points
            let dstB = target + 2 * points
            let w = width, h = height
            // Single pass over BGRA pixels using precomputed Float16 LUT (3x less memory reads, zero divisions).
            Self.byteToFloat16.withUnsafeBufferPointer { lutBuf in
                let lut = lutBuf.baseAddress!
                for y in 0..<h {
                    let srcRow = from + y * row
                    let dstOff = y * w
                    for x in 0..<w {
                        let px = srcRow + x * 4
                        dstB[dstOff + x] = lut[Int(px[0])]
                        dstG[dstOff + x] = lut[Int(px[1])]
                        dstR[dstOff + x] = lut[Int(px[2])]
                    }
                }
            }
        }

        private func depth(_ result: MLMultiArray, _ slot: Int) -> [Float] {
            let strides = result.strides.map(\.intValue)
            let n = points, w = width, h = height
            return result.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let from = bytes.bindMemory(to: Float16.self).baseAddress! + slot * strides[0]
                if strides[2] == w && strides[3] == 1 {
                    var out = [Float](repeating: 0, count: n)
                    out.withUnsafeMutableBytes { (dstRaw: UnsafeMutableRawBufferPointer) in
                        var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: from),
                                                   height: 1, width: vImagePixelCount(n), rowBytes: n * 2)
                        var dstBuf = vImage_Buffer(data: dstRaw.baseAddress!,
                                                   height: 1, width: vImagePixelCount(n), rowBytes: n * 4)
                        vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
                    }
                    return out
                }
                return [Float](unsafeUninitializedCapacity: n) { depth, made in
                    let dst = depth.baseAddress!
                    let s2 = strides[2], s3 = strides[3]
                    for y in 0..<h {
                        let dstRow = dst + y * w
                        let srcRow = from + y * s2
                        for x in 0..<w { dstRow[x] = Float(srcRow[x * s3]) }
                    }
                    made = n
                }
            }
        }

        /// The scale and shift that bring `depth` closest to `target`.
        private func fit(_ depth: [[Float]], to target: [[Float]]) -> (Float, Float) {
            var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            let count = points
            for (a, b) in zip(depth, target) {
                a.withUnsafeBufferPointer { aBuf in
                    b.withUnsafeBufferPointer { bBuf in
                        let pa = aBuf.baseAddress!, pb = bBuf.baseAddress!
                        var i = 0
                        while i < count {
                            let x = Double(pa[i]), y = Double(pb[i])
                            n += 1; sx += x; sy += y; sxx += x * x; sxy += x * y
                            i += 3
                        }
                    }
                }
            }
            let d = n * sxx - sx * sx
            guard d > 0 else { return (1, 0) }
            let scale = (n * sxy - sx * sy) / d
            return (Float(scale), Float((sy - scale * sx) / n))
        }
    }
}
