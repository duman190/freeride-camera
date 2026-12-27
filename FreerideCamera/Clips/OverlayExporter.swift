import AVFoundation
import CoreVideo
import Metal
import os

/// Draws the overlay and the 3D view onto a clean video after recording using direct hardware decode -> Metal NV12 tile compositing ->
/// native iPhone HEVC encode with zero-reencode audio passthrough.
enum OverlayExporter {
    /// `progress` runs from 0 to 1. Without `video` it takes the clip's own.
    static func export(_ clip: Clip, video: RideVideo? = nil, style: ExportStyle = ExportStyle(),
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let timeline = !style.overlay ? RideTimeline() : try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(RideTimeline.self, from: Data(contentsOf: clip.timelineFile))
        }.value

        let source = if let video { video } else { try await clip.video() }
        let asset = source.asset
        let whole = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let trim = source.trim.map { $0.intersection(whole) }.flatMap { $0.isEmpty ? nil : $0 }
        let (start, duration) = ((trim ?? whole).start.seconds, (trim ?? whole).duration.seconds)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoRecorder.Failure.cannotWrite
        }
        var naturalSize = try await videoTrack.load(.naturalSize)
        var preferredTransform = try await videoTrack.load(.preferredTransform)
        // Working out the depth takes most of the time, unless playing it did that already.
        var depthInstruction: Depth3DView.Instruction?, one: CGSize?
        let before = style.is3D && !DepthMaker.isReady(clip, source) ? 0.5 : 0
        // As sharp and as large as the original.
        var bitRate = try await Double(videoTrack.load(.estimatedDataRate))
        if style.is3D || style.besideOriginal {
            let depth = style.is3D ? try await DepthMaker.depth(for: clip, video: source) { progress(min($0, 1) * before) } : nil
            // Two 4K videos next to each other would be too large for most screens and apps: together they are about 4K.
            let (inst, renderSize) = try await Depth3DView.instruction(for: videoTrack, depth: depth, start: start,
                                                                       shortSide: style.besideOriginal ? 1440 : nil,
                                                                       besideOriginal: style.besideOriginal,
                                                                       down: style.tilt.radians)
            bitRate *= max(1, renderSize.width * renderSize.height / (naturalSize.width * naturalSize.height))
            (naturalSize, preferredTransform) = (renderSize, .identity)  // it comes out upright
            depthInstruction = inst
            if style.besideOriginal { one = inst.size }
        }
        let format = try await videoTrack.load(.formatDescriptions).first
        let transfer = format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) }
        let isHDR = transfer as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        let nominalFPS = try await videoTrack.load(.nominalFrameRate)
        let metadata = try await asset.load(.metadata)
        let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first
        let audioFormatHint = try? await audioTrack?.load(.formatDescriptions).first
        let fps = nominalFPS >= 45 ? 60 : max(24, Int(nominalFPS.rounded()))

        // Written under another name first, so a stopped export never looks finished.
        let partial = clip.folder.appending(path: "Overlay in progress.mov")
        try? FileManager.default.removeItem(at: partial)

        let pipeline = try Pipeline(
            asset: asset, videoTrack: videoTrack, depthInstruction: depthInstruction, audioTrack: audioTrack, audioFormatHint: audioFormatHint,
            naturalSize: naturalSize, preferredTransform: preferredTransform, fps: fps, bitRate: Int(bitRate), isHDR: isHDR,
            metadata: metadata, timeline: timeline, one: one, trim: trim, outputURL: partial,
            progress: { progress(before + (1 - before) * (duration > 0 ? min(1, ($0 - start) / duration) : 0)) })

        do {
            try await withTaskCancellationHandler {
                try await pipeline.run()
            } onCancel: {
                pipeline.cancel()
            }
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: clip.overlayVideo)
            try FileManager.default.moveItem(at: partial, to: clip.overlayVideo)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    /// Owns the reader, writer, renderer and Metal compositor for one export job across concurrent decode, encode, and audio queues.
    private final class Pipeline: @unchecked Sendable {
        private struct PendingFrame {
            let source: CMSampleBuffer  // stays alive until the GPU has finished reading it
            let target: CVPixelBuffer
            let time: CMTime
            let commands: MTLCommandBuffer?
        }

        private static let maxInFlight = 4

        private let reader: AVAssetReader
        private let videoOutput: AVAssetReaderOutput
        private let audioOutput: AVAssetReaderTrackOutput?
        private let writer: AVAssetWriter
        private let videoInput: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let audioInput: AVAssetWriterInput?
        private let timeline: RideTimeline
        private let trim: CMTimeRange?
        private let progress: @Sendable (Double) -> Void
        private let renderer: HUDRenderer
        private let placement: HUDPlacement
        private let compositor = HUDCompositor()
        private let depthInstruction: Depth3DView.Instruction?
        private let depthPainter: Depth3DView.Painter?
        private var pixelBufferPool: CVPixelBufferPool?
        /// Where the finished video begins, when the original is beside it, and what is written on the original.
        private let place: CGPoint
        private let original: HUDTile?

        // Coordinates decode -> Metal -> encode circular buffer and cancellation without AVFoundation cross-thread races.
        private let condition = NSCondition()
        private var isCancelled = false
        /// What went wrong first. The other queues then stop with a mere `CancellationError`.
        private var failure: Error?
        private var decodeDone = false
        private var encodeDone = false
        private var ring: [PendingFrame?] = Array(repeating: nil, count: Pipeline.maxInFlight)
        private var ringHead = 0
        private var ringCount = 0

        init(asset: AVAsset, videoTrack: AVAssetTrack, depthInstruction: Depth3DView.Instruction?, audioTrack: AVAssetTrack?,
             audioFormatHint: CMFormatDescription?, naturalSize: CGSize, preferredTransform: CGAffineTransform,
             fps: Int, bitRate: Int, isHDR: Bool, metadata: [AVMetadataItem], timeline: RideTimeline, one: CGSize?,
             trim: CMTimeRange?, outputURL: URL,
             progress: @escaping @Sendable (Double) -> Void) throws {
            self.progress = progress
            self.timeline = timeline
            self.trim = trim
            self.depthInstruction = depthInstruction
            if depthInstruction != nil {
                guard let painter = Depth3DView.Painter() else { throw VideoRecorder.Failure.cannotWrite }
                self.depthPainter = painter
            } else {
                self.depthPainter = nil
            }
            // Apple's recorder stores the picture as the sensor sees it, with a note on how to turn it.
            placement = HUDPlacement(transform: preferredTransform, size: naturalSize)
            let whole = placement.uprightSize, one = one ?? whole
            place = CGPoint(x: whole.width - one.width, y: whole.height - one.height)
            renderer = HUDRenderer(size: one)
            original = one == whole ? nil : renderer.label("Original").moved(by: .zero, extra: place.y)
            let pixelFormat = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

            reader = try AVAssetReader(asset: asset)
            if let trim { reader.timeRange = trim }
            // Direct track decoding avoids AVAssetReaderVideoCompositionOutput overhead & intermediate 4K copies.
            videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            videoOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoOutput) else { throw VideoRecorder.Failure.cannotWrite }
            reader.add(videoOutput)

            var audioOut: AVAssetReaderTrackOutput?
            if let audioTrack {
                // Passthrough raw compressed AAC packets — zero decoding, zero re-encoding, zero quality loss.
                let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                if reader.canAdd(out) {
                    reader.add(out)
                    audioOut = out
                }
            }

            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
            writer.metadata = metadata

            // Native real-time hardware HEVC mode matches Apple Camera's AVE path for ~2x faster 4K60 throughput at the same bitrate.
            let videoSettings = VideoRecorder.hevcOutputSettings(size: naturalSize, fps: fps, realTime: true, recommended: nil,
                                                                 bitRate: bitRate > 1_000_000 ? bitRate : nil, hdr: isHDR)
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = false
            videoInput.transform = preferredTransform
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: Int(naturalSize.width),
                kCVPixelBufferHeightKey as String: Int(naturalSize.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            guard writer.canAdd(videoInput) else { throw VideoRecorder.Failure.cannotWrite }
            writer.add(videoInput)

            var audioIn: AVAssetWriterInput?
            if audioOut != nil {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormatHint)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    audioIn = input
                } else {
                    audioOut = nil
                }
            }
            audioOutput = audioOut
            audioInput = audioIn
        }

        /// Only raises a flag and wakes waiting workers: never touches reader/writer while worker threads are active.
        func cancel(because error: Error = CancellationError()) {
            condition.lock()
            if failure == nil { failure = error }
            isCancelled = true
            condition.broadcast()
            condition.unlock()
        }

        func run() async throws {
            try checkCancelled()
            guard writer.startWriting() else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
            guard reader.startReading() else {
                writer.cancelWriting()
                throw reader.error ?? VideoRecorder.Failure.cannotWrite
            }
            writer.startSession(atSourceTime: trim?.start ?? .zero)
            guard let pool = adaptor.pixelBufferPool else {
                reader.cancelReading()
                writer.cancelWriting()
                throw writer.error ?? VideoRecorder.Failure.cannotWrite
            }
            pixelBufferPool = pool
            do {
                // Concurrent decode+HUD+Metal-submit, GPU-wait+HEVC-encode, and audio passthrough.
                async let decode: Void = onOwnQueue("overlay.export.decode") { try self.decodeVideo() }
                async let encode: Void = onOwnQueue("overlay.export.encode") { try self.encodeVideo() }
                async let audio: Void = onOwnQueue("overlay.export.audio") { try self.copyAudio() }
                _ = try await (decode, encode, audio)
                drainRemainingFrames()
                try checkCancelled()
                guard reader.status != .failed else { throw reader.error ?? VideoRecorder.Failure.cannotWrite }
            } catch {
                // All worker threads have exited; wait for any unconsumed GPU work before cancelling reader/writer.
                drainRemainingFrames()
                reader.cancelReading()
                writer.cancelWriting()
                throw condition.withLock { failure } ?? error
            }
            if let trim { writer.endSession(atSourceTime: trim.end) }
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
        }

        private func onOwnQueue(_ label: String, _ work: @escaping @Sendable () throws -> Void) async throws {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: label, qos: .userInitiated).async {
                    let result = Result(catching: work)
                    if case .failure(let error) = result { self.cancel(because: error) }  // wake sibling queues so none wait forever
                    continuation.resume(with: result)
                }
            }
        }

        private func checkCancelled() throws {
            condition.lock()
            let stopped = isCancelled
            condition.unlock()
            if stopped { throw CancellationError() }
        }

        private func drainRemainingFrames() {
            condition.lock()
            var leftover: [PendingFrame] = []
            leftover.reserveCapacity(ringCount)
            while ringCount > 0 {
                if let frame = ring[ringHead] { leftover.append(frame) }
                ring[ringHead] = nil
                ringHead = (ringHead + 1) % Self.maxInFlight
                ringCount -= 1
            }
            condition.unlock()
            for frame in leftover {
                frame.commands?.waitUntilCompleted()
            }
        }

        private func waitUntilReady(_ input: AVAssetWriterInput) throws {
            while !input.isReadyForMoreMediaData {
                try checkCancelled()
                guard writer.status == .writing else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
                usleep(200)
            }
            try checkCancelled()
        }

        private func placed(_ hud: HUDFrame) -> HUDFrame {
            guard let original else { return hud }
            let extra = placement.uprightSize.height - hud.size.height
            return HUDFrame(size: placement.uprightSize, data: hud.data, tiles: hud.tiles.map { $0.moved(by: place, extra: extra) } + [original])
        }

        /// Decodes frames, renders HUD only on data changes, and submits Metal work ahead of the encoder.
        private func decodeVideo() throws {
            defer {
                condition.lock()
                decodeDone = true
                condition.broadcast()
                condition.unlock()
            }
            guard let pool = pixelBufferPool else { throw VideoRecorder.Failure.cannotWrite }

            var lastData: HUDData?
            var lastHUD: HUDFrame?

            while true {
                // Wait for an open slot in the bounded in-flight ring.
                condition.lock()
                while ringCount >= Self.maxInFlight && !isCancelled && !encodeDone {
                    condition.wait()
                }
                let stop = isCancelled || encodeDone
                condition.unlock()
                if stop {
                    try checkCancelled()
                    return
                }

                var pending: PendingFrame?
                var eof = false
                try autoreleasepool {
                    guard let sample = videoOutput.copyNextSampleBuffer() else {
                        eof = true
                        return
                    }
                    guard let source = CMSampleBufferGetImageBuffer(sample) else { return }  // marker without a picture
                    var target: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
                    guard let target else { throw VideoRecorder.Failure.cannotWrite }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    let data = timeline.data(at: time.seconds)
                    let hud: HUDFrame?
                    if let data {
                        if data == lastData, let cached = lastHUD {
                            hud = cached
                        } else {
                            let rendered = placed(renderer.render(data))
                            lastData = data
                            lastHUD = rendered
                            hud = rendered
                        }
                    } else {
                        hud = original.map { HUDFrame(size: placement.uprightSize, data: HUDData(), tiles: [$0]) }
                    }
                    let commands: MTLCommandBuffer?
                    if let depthInstruction, let depthPainter {
                        guard let cmdBuf = depthPainter.makeCommandBuffer() else { throw VideoRecorder.Failure.cannotWrite }
                        try depthPainter.encode(source, into: target, at: time.seconds - depthInstruction.start, depthInstruction, into: cmdBuf)
                        if let hud, !hud.tiles.isEmpty {
                            if !compositor.encodeOverlayInPlace(hud, into: target, placement: placement, commandBuffer: cmdBuf) {
                                // Fallback for GPUs without tier-2 read_write textures: wait for 3D then CoreImage HUD.
                                cmdBuf.commit()
                                cmdBuf.waitUntilCompleted()
                                compositor.drawCoreImage(hud.tiles, over: target, into: target, placement: placement)
                                pending = PendingFrame(source: sample, target: target, time: time, commands: nil)
                                return
                            }
                        }
                        cmdBuf.commit()
                        commands = cmdBuf
                    } else {
                        commands = compositor.enqueue(hud, over: source, into: target, placement: placement)
                    }
                    pending = PendingFrame(source: sample, target: target, time: time, commands: commands)
                }
                if eof { return }
                guard let pending else { continue }

                condition.lock()
                if isCancelled || encodeDone {
                    condition.unlock()
                    pending.commands?.waitUntilCompleted()
                    try checkCancelled()
                    return
                }
                let tail = (ringHead + ringCount) % Self.maxInFlight
                ring[tail] = pending
                ringCount += 1
                condition.signal()
                condition.unlock()
            }
        }

        /// Awaits Metal completion and appends encoded frames concurrently with decode/HUD work.
        private func encodeVideo() throws {
            defer {
                condition.lock()
                encodeDone = true
                condition.broadcast()
                condition.unlock()
            }

            var reported = -1.0
            while true {
                condition.lock()
                while ringCount == 0 && !decodeDone && !isCancelled {
                    condition.wait()
                }
                if isCancelled {
                    condition.unlock()
                    throw CancellationError()
                }
                if ringCount == 0 {
                    condition.unlock()
                    break
                }
                let frame = ring[ringHead]!
                ring[ringHead] = nil
                ringHead = (ringHead + 1) % Self.maxInFlight
                ringCount -= 1
                condition.signal()
                condition.unlock()

                frame.commands?.waitUntilCompleted()
                if let commands = frame.commands, commands.status != .completed {
                    throw commands.error ?? VideoRecorder.Failure.cannotWrite
                }
                try waitUntilReady(videoInput)
                guard adaptor.append(frame.target, withPresentationTime: frame.time) else {
                    throw writer.error ?? VideoRecorder.Failure.cannotWrite
                }
                if reported < 0 || frame.time.seconds >= reported + 0.25 {
                    reported = frame.time.seconds
                    progress(reported)
                }
            }
            videoInput.markAsFinished()
        }

        private func copyAudio() throws {
            guard let audioOutput, let audioInput else { return }
            while true {
                try waitUntilReady(audioInput)
                let copied = try autoreleasepool {
                    guard let sample = audioOutput.copyNextSampleBuffer() else { return false }
                    guard audioInput.append(sample) else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
                    return true
                }
                if !copied { return audioInput.markAsFinished() }
            }
        }
    }
}
