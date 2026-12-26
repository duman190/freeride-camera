import AVFoundation
import CoreImage
import CoreLocation
import os
import VideoToolbox

/// Writes one video. With a compositor it draws the HUD onto every frame; without one, frames stay clean. Use it only on the camera's media queue.
final class VideoRecorder: @unchecked Sendable {
    enum Failure: LocalizedError {
        case cannotWrite, noFrames
        var errorDescription: String? {
            switch self {
            case .cannotWrite: "The video file couldn't be created."
            case .noFrames: "The recording stopped before the first frame."
            }
        }
    }

    let url: URL
    private(set) var startTime: CMTime?
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let compositor: HUDCompositor?
    private let size: CGSize
    private let log = Logger(subsystem: "FreerideCamera", category: "recorder")
    private var writtenFrames = 0
    private var droppedFrames = 0

    /// Matches Apple's native iPhone Camera HEVC encoding settings (codec `hvc1`, Main Profile, B-frames,
    /// Open GOP, scene-adaptive VBR QP bounds, and native bitrates) when `recommended` isn't available.
    static func hevcOutputSettings(size: CGSize, fps: Int, realTime: Bool, recommended: [String: Any]?,
                                   bitRate wanted: Int? = nil, hdr: Bool = false) -> [String: Any] {
        let colorProperties: [String: Any] = hdr ? [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
        ] : [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        if var settings = recommended {
            settings[AVVideoCodecKey] = AVVideoCodecType.hevc
            settings[AVVideoWidthKey] = Int(size.width)
            settings[AVVideoHeightKey] = Int(size.height)
            settings[AVVideoColorPropertiesKey] = colorProperties
            return settings
        }

        // Apple iPhone 15 Pro native HEVC average bitrates (measured from AVCaptureVideoDataOutput.recommendedVideoSettings):
        //   1080p 30:  7.65 Mbps | 1080p 60: 11.65 Mbps
        //   4K    30: 22.50 Mbps | 4K    60: 47.85 Mbps
        let pixels = Int(size.width * size.height)
        let bitRate: Int = wanted ?? {
            if pixels >= 3840 * 2160 {
                return fps >= 50 ? 47_850_000 : 22_500_000
            } else if pixels >= 1920 * 1080 {
                return fps >= 50 ? 11_650_000 : 7_650_000
            } else {
                return max(2_500_000, Int(Double(pixels * max(fps, 24)) * 0.095))
            }
        }()

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
            AVVideoAllowFrameReorderingKey: true,
            AVVideoProfileLevelKey: hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
        ]
        #if !targetEnvironment(simulator)
        compression[kVTCompressionPropertyKey_RealTime as String] = realTime
        compression[kVTCompressionPropertyKey_AllowOpenGOP as String] = true
        compression[kVTCompressionPropertyKey_MinAllowedFrameQP as String] = 15
        compression[kVTCompressionPropertyKey_MaxAllowedFrameQP as String] = 41
        if fps >= 60 {
            compression[kVTCompressionPropertyKey_BaseLayerFrameRate as String] = 30
        }
        #endif

        return [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: colorProperties,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    init(url: URL, size: CGSize, fps: Int, videoSettings: [String: Any]? = nil, audioSettings: [String: Any]?,
         location: CLLocation?, compositor: HUDCompositor?) throws {
        self.url = url
        self.size = size
        self.compositor = compositor
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Written in pieces, so a crash or dead battery loses seconds rather than the whole run.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.metadata = Self.metadata(location)

        let outputSettings = Self.hevcOutputSettings(size: size, fps: fps, realTime: true, recommended: videoSettings)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        guard writer.canAdd(video) else { throw Failure.cannotWrite }
        writer.add(video)

        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            audio = writer.canAdd(input) ? input : nil
            if let audio { writer.add(audio) }
        } else {
            audio = nil
        }
        guard writer.startWriting() else { throw writer.error ?? Failure.cannotWrite }
    }

    /// False once the file can no longer be written, for example when storage is full.
    var isHealthy: Bool { writer.status == .writing }

    func append(_ pixels: CVPixelBuffer, at time: CMTime, hud: HUDFrame?) {
        // A frame of another size can still be in flight just after the phone turns.
        guard isHealthy, CVPixelBufferGetWidth(pixels) == Int(size.width),
              CVPixelBufferGetHeight(pixels) == Int(size.height) else { return }
        if startTime == nil {
            writer.startSession(atSourceTime: time)
            startTime = time
        }
        guard video.isReadyForMoreMediaData else {
            droppedFrames += 1
            return
        }
        guard let compositor else {
            if adaptor.append(pixels, withPresentationTime: time) { writtenFrames += 1 }
            return
        }
        guard let pool = adaptor.pixelBufferPool else { return }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return }
        compositor.draw(hud, over: pixels, into: output)
        if adaptor.append(output, withPresentationTime: time) { writtenFrames += 1 }
    }

    func append(audio sample: CMSampleBuffer) {
        guard isHealthy, let audio, let startTime,
              CMSampleBufferGetPresentationTimeStamp(sample) >= startTime,
              audio.isReadyForMoreMediaData else { return }
        audio.append(sample)
    }

    func finish(completion: @escaping (Result<URL, Error>) -> Void) {
        guard isHealthy, startTime != nil else {
            let error = writer.error ?? Failure.noFrames
            if writer.status == .writing { writer.cancelWriting() }
            return completion(.failure(error))
        }
        video.markAsFinished()
        audio?.markAsFinished()
        let written = writtenFrames, dropped = droppedFrames, log = log
        writer.finishWriting { [writer, url] in
            log.info("Finished \(url.lastPathComponent): \(written) frames written, \(dropped) dropped")
            completion(writer.status == .completed ? .success(url) : .failure(writer.error ?? Failure.cannotWrite))
        }
    }

    private static let isoFormatterLock = NSLock()
    private static let isoFormatter = ISO8601DateFormatter()

    static func metadata(_ location: CLLocation?) -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        let nowString = isoFormatterLock.withLock { isoFormatter.string(from: .now) }
        var items = [item(.quickTimeMetadataCreationDate, nowString)]
        if let location {
            items.append(item(.quickTimeMetadataLocationISO6709, String(
                format: "%+09.5f%+010.5f%+.1f/", location.coordinate.latitude, location.coordinate.longitude, location.altitude)))
        }
        return items
    }
}
