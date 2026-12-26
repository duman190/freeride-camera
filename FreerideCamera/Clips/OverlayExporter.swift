import AVFoundation
import CoreVideo
import Metal
import os

/// Draws the overlay onto a clean video after recording using direct hardware decode -> Metal NV12 tile compositing ->
/// native iPhone HEVC encode with zero-reencode audio passthrough.
enum OverlayExporter {
    /// `progress` runs from 0 to 1. Without `video` it takes the clip's own.
    static func export(_ clip: Clip, video: RideVideo? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let timeline = try await Task.detached(priority: .userInitiated) {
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
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        // As sharp and as large as the original.
        let bitRate = try await Int(videoTrack.load(.estimatedDataRate))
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
            asset: asset, videoTrack: videoTrack, audioTrack: audioTrack, audioFormatHint: audioFormatHint,
            naturalSize: naturalSize, preferredTransform: preferredTransform, fps: fps, bitRate: bitRate, isHDR: isHDR,
            metadata: metadata, timeline: timeline, trim: trim, outputURL: partial,
            progress: { progress(duration > 0 ? min(1, ($0 - start) / duration) : 0) })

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

    /// Owns the reader, writer, renderer and Metal compositor for one export job on dedicated serial queues.
    private final class Pipeline: @unchecked Sendable {
        private let reader: AVAssetReader
        private let videoOutput: AVAssetReaderTrackOutput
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
        private let cancelled = OSAllocatedUnfairLock(initialState: false)

        init(asset: AVAsset, videoTrack: AVAssetTrack, audioTrack: AVAssetTrack?,
             audioFormatHint: CMFormatDescription?, naturalSize: CGSize, preferredTransform: CGAffineTransform,
             fps: Int, bitRate: Int, isHDR: Bool, metadata: [AVMetadataItem], timeline: RideTimeline, trim: CMTimeRange?, outputURL: URL,
             progress: @escaping @Sendable (Double) -> Void) throws {
            self.progress = progress
            self.timeline = timeline
            self.trim = trim
            // Apple's recorder stores the picture as the sensor sees it, with a note on how to turn it.
            placement = HUDPlacement(transform: preferredTransform, size: naturalSize)
            self.renderer = HUDRenderer(size: placement.uprightSize)
            let pixelFormat = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

            reader = try AVAssetReader(asset: asset)
            if let trim { reader.timeRange = trim }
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

            let videoSettings = VideoRecorder.hevcOutputSettings(size: naturalSize, fps: fps, realTime: false, recommended: nil,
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

        /// Only raises a flag: the reader and writer may be in use on other threads, and calling them in the wrong
        /// state crashes. Both loops look at it between frames.
        func cancel() { cancelled.withLock { $0 = true } }

        func run() async throws {
            try checkCancelled()
            guard writer.startWriting() else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
            guard reader.startReading() else {
                writer.cancelWriting()
                throw reader.error ?? VideoRecorder.Failure.cannotWrite
            }
            writer.startSession(atSourceTime: trim?.start ?? .zero)
            do {
                // Side by side, because the writer waits for both to keep them interleaved.
                async let video: Void = onOwnQueue("overlay.export.video") { try self.copyVideo() }
                async let audio: Void = onOwnQueue("overlay.export.audio") { try self.copyAudio() }
                _ = try await (video, audio)
                try checkCancelled()
                guard reader.status != .failed else { throw reader.error ?? VideoRecorder.Failure.cannotWrite }
            } catch {
                // Both loops have ended by now, so nothing else touches the reader or writer.
                reader.cancelReading()
                writer.cancelWriting()
                throw error
            }
            if let trim { writer.endSession(atSourceTime: trim.end) }
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
        }

        private func onOwnQueue(_ label: String, _ work: @escaping @Sendable () throws -> Void) async throws {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: label, qos: .userInitiated).async {
                    let result = Result(catching: work)
                    if case .failure = result { self.cancel() }  // the other loop would wait forever
                    continuation.resume(with: result)
                }
            }
        }

        private func checkCancelled() throws {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
        }

        private func waitUntilReady(_ input: AVAssetWriterInput) throws {
            while !input.isReadyForMoreMediaData {
                try checkCancelled()
                guard writer.status == .writing else { throw writer.error ?? VideoRecorder.Failure.cannotWrite }
                usleep(1000)
            }
            try checkCancelled()
        }

        /// Keeps up to three frames in flight, so decoder, GPU and encoder work at the same time.
        private func copyVideo() throws {
            struct Frame {
                let source: CMSampleBuffer  // stays alive until the GPU has read it
                let target: CVPixelBuffer
                let time: CMTime
                let commands: MTLCommandBuffer?
            }
            var frames: [Frame] = []
            // The GPU may not outlive the buffers it works on.
            defer { frames.forEach { $0.commands?.waitUntilCompleted() } }

            var reported = 0.0
            func writeOldest() throws {
                let frame = frames[0]
                frame.commands?.waitUntilCompleted()
                if let commands = frame.commands, commands.status != .completed {
                    throw commands.error ?? VideoRecorder.Failure.cannotWrite
                }
                try waitUntilReady(videoInput)
                guard adaptor.append(frame.target, withPresentationTime: frame.time) else {
                    throw writer.error ?? VideoRecorder.Failure.cannotWrite
                }
                frames.removeFirst()
                if frame.time.seconds >= reported + 0.25 {
                    reported = frame.time.seconds
                    progress(reported)
                }
            }

            var more = true
            while more {
                try checkCancelled()
                try autoreleasepool {
                    guard let sample = videoOutput.copyNextSampleBuffer() else { return more = false }
                    guard let source = CMSampleBufferGetImageBuffer(sample) else { return }  // a marker without a picture
                    guard let pool = adaptor.pixelBufferPool else { throw VideoRecorder.Failure.cannotWrite }
                    var target: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
                    guard let target else { throw VideoRecorder.Failure.cannotWrite }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    let hud = timeline.data(at: time.seconds).map { renderer.render($0) }
                    frames.append(Frame(source: sample, target: target, time: time,
                                        commands: compositor.enqueue(hud, over: source, into: target, placement: placement)))
                    if frames.count >= 3 { try writeOldest() }
                }
            }
            while !frames.isEmpty { try writeOldest() }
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
