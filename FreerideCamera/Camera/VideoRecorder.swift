import AVFoundation
import CoreImage
import CoreLocation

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

    init(url: URL, size: CGSize, fps: Int, audioSettings: [String: Any]?, location: CLLocation?,
         compositor: HUDCompositor?) throws {
        self.url = url
        self.size = size
        self.compositor = compositor
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Written in pieces, so a crash or dead battery loses seconds rather than the whole run.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.metadata = Self.metadata(location)

        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                // Snow texture and speed are hard to compress, so this is a little above the Camera app.
                AVVideoAverageBitRateKey: Int(size.width * size.height * CGFloat(fps) * 0.12),
                AVVideoExpectedSourceFrameRateKey: fps,
            ],
        ])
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
        guard video.isReadyForMoreMediaData else { return }
        guard let compositor else {
            adaptor.append(pixels, withPresentationTime: time)
            return
        }
        guard let pool = adaptor.pixelBufferPool else { return }
        var output: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
        guard let output else { return }
        compositor.draw(hud, over: pixels, into: output)
        adaptor.append(output, withPresentationTime: time)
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
        writer.finishWriting { [writer, url] in
            completion(writer.status == .completed ? .success(url) : .failure(writer.error ?? Failure.cannotWrite))
        }
    }

    private static func metadata(_ location: CLLocation?) -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        var items = [item(.quickTimeMetadataCreationDate, ISO8601DateFormatter().string(from: .now))]
        if let location {
            items.append(item(.quickTimeMetadataLocationISO6709, String(
                format: "%+09.5f%+010.5f%+.1f/", location.coordinate.latitude, location.coordinate.longitude, location.altitude)))
        }
        return items
    }
}
