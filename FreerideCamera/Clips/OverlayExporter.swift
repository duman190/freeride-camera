import AVFoundation
import CoreVideo
import Metal
import os

/// Draws the overlay onto a clean video after recording using direct hardware decode -> Metal NV12 tile compositing ->
/// native iPhone HEVC encode with zero-reencode audio passthrough.
/// Used in 4K, where an iPhone can only write one video at a time without dropping frames.
enum OverlayExporter {
    static func export(_ clip: Clip) async throws {
        let timeline = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(RideTimeline.self, from: Data(contentsOf: clip.timelineFile))
        }.value

        let asset = AVURLAsset(url: clip.cleanVideo)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoRecorder.Failure.cannotWrite
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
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
            naturalSize: naturalSize, preferredTransform: preferredTransform, fps: fps,
            metadata: metadata, timeline: timeline, outputURL: partial)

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
        private let renderer: HUDRenderer
        private let compositor = HUDCompositor()
        private let cancelled = OSAllocatedUnfairLock(initialState: false)
        private let inFlightSlots = DispatchSemaphore(value: 3)
        private let dataAvailable = DispatchSemaphore(value: 0)

        init(asset: AVURLAsset, videoTrack: AVAssetTrack, audioTrack: AVAssetTrack?,
             audioFormatHint: CMFormatDescription?, naturalSize: CGSize, preferredTransform: CGAffineTransform,
             fps: Int, metadata: [AVMetadataItem], timeline: RideTimeline, outputURL: URL) throws {
            self.timeline = timeline
            self.renderer = HUDRenderer(size: naturalSize)

            reader = try AVAssetReader(asset: asset)
            videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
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

            let videoSettings = VideoRecorder.hevcOutputSettings(size: naturalSize, fps: fps, realTime: false, recommended: nil)
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = false
            videoInput.transform = preferredTransform
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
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

        func cancel() {
            cancelled.withLock { $0 = true }
            reader.cancelReading()
            writer.cancelWriting()
            for _ in 0..<4 {
                inFlightSlots.signal()
                dataAvailable.signal()
            }
        }

        func run() async throws {
            guard reader.startReading(), writer.startWriting() else {
                reader.cancelReading()
                writer.cancelWriting()
                throw reader.error ?? writer.error ?? VideoRecorder.Failure.cannotWrite
            }
            writer.startSession(atSourceTime: .zero)

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let group = DispatchGroup()
                let decodeQueue = DispatchQueue(label: "overlay.export.decode", qos: .userInitiated)
                let encodeQueue = DispatchQueue(label: "overlay.export.encode", qos: .userInitiated)

                // Pipeline up to 3 frames in flight so Hardware Decoder, Metal GPU, and Hardware HEVC Encoder overlap.
                struct PendingFrame: @unchecked Sendable {
                    let source: CMSampleBuffer  // keeps source CVPixelBuffer alive until Metal finishes reading
                    let target: CVPixelBuffer
                    let pts: CMTime
                    let commandBuffer: MTLCommandBuffer?
                }
                let queueLock = OSAllocatedUnfairLock(initialState: (frames: [PendingFrame](), decodeDone: false))

                // Producer: decode + HUD render + non-blocking Metal enqueue.
                decodeQueue.async { [self] in
                    while !cancelled.withLock({ $0 }) {
                        inFlightSlots.wait()
                        if cancelled.withLock({ $0 }) {
                            inFlightSlots.signal()
                            break
                        }
                        let produced: PendingFrame? = autoreleasepool {
                            guard let sample = videoOutput.copyNextSampleBuffer() else { return nil }
                            guard let srcPixels = CMSampleBufferGetImageBuffer(sample),
                                  let pool = adaptor.pixelBufferPool else { return nil }
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                            var dstPixels: CVPixelBuffer?
                            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstPixels)
                            guard let dstPixels else { return nil }
                            let hudFrame = timeline.data(at: pts.seconds).map { renderer.render($0) }
                            let cmd = compositor.enqueue(hudFrame, over: srcPixels, into: dstPixels)
                            return PendingFrame(source: sample, target: dstPixels, pts: pts, commandBuffer: cmd)
                        }
                        if let frame = produced {
                            queueLock.withLock { $0.frames.append(frame) }
                            dataAvailable.signal()
                        } else {
                            inFlightSlots.signal()
                            break
                        }
                    }
                    queueLock.withLock { $0.decodeDone = true }
                    dataAvailable.signal()
                }

                // Consumer: wait for GPU completion in strict PTS order and feed AVAssetWriter.
                group.enter()
                var videoDone = false
                videoInput.requestMediaDataWhenReady(on: encodeQueue) { [self] in
                    while !videoDone, videoInput.isReadyForMoreMediaData {
                        if cancelled.withLock({ $0 }) {
                            videoDone = true
                            videoInput.markAsFinished()
                            group.leave()
                            return
                        }
                        let next: (frame: PendingFrame?, done: Bool) = queueLock.withLock { state in
                            if !state.frames.isEmpty {
                                return (state.frames.removeFirst(), false)
                            }
                            return (nil, state.decodeDone)
                        }
                        if let frame = next.frame {
                            frame.commandBuffer?.waitUntilCompleted()
                            _ = adaptor.append(frame.target, withPresentationTime: frame.pts)
                            inFlightSlots.signal()
                        } else if next.done {
                            videoDone = true
                            videoInput.markAsFinished()
                            group.leave()
                            return
                        } else {
                            dataAvailable.wait()
                        }
                    }
                }

                if audioOutput != nil, audioInput != nil {
                    let audioQueue = DispatchQueue(label: "overlay.export.audio", qos: .userInitiated)
                    group.enter()
                    var audioDone = false
                    audioInput?.requestMediaDataWhenReady(on: audioQueue) { [self] in
                        guard let audioOutput = self.audioOutput, let audioInput = self.audioInput else { return }
                        while !audioDone, audioInput.isReadyForMoreMediaData {
                            if cancelled.withLock({ $0 }) {
                                audioDone = true
                                audioInput.markAsFinished()
                                group.leave()
                                return
                            }
                            let finished: Bool = autoreleasepool {
                                guard let sample = audioOutput.copyNextSampleBuffer() else { return true }
                                _ = audioInput.append(sample)
                                return false
                            }
                            if finished {
                                audioDone = true
                                audioInput.markAsFinished()
                                group.leave()
                                return
                            }
                        }
                    }
                }

                group.notify(queue: encodeQueue) { [self] in
                    // Release any waiting producer slot if cancelled early.
                    for _ in 0..<4 { inFlightSlots.signal() }
                    if cancelled.withLock({ $0 }) {
                        writer.cancelWriting()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if reader.status == .failed {
                        writer.cancelWriting()
                        continuation.resume(throwing: reader.error ?? VideoRecorder.Failure.cannotWrite)
                        return
                    }
                    writer.finishWriting { [self] in
                        if writer.status == .completed {
                            continuation.resume()
                        } else {
                            continuation.resume(throwing: writer.error ?? VideoRecorder.Failure.cannotWrite)
                        }
                    }
                }
            }
        }
    }
}
