import AVFoundation
import Photos

/// Ride videos live in Photos. The app remembers which is which, and draws the overlay over them.
enum PhotoLibrary {
    enum Failure: LocalizedError {
        case accessDenied, videoMissing
        var errorDescription: String? {
            switch self {
            case .accessDenied: "Photos access is off. Turn it on in Settings → Apps → FreerideCam → Photos."
            case .videoMissing: "The video couldn't be opened from Photos."
            }
        }
    }

    /// Limited access is enough: it includes what the app added itself.
    static var canRead: Bool { [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }

    /// Moves a video into Photos, so it is never stored twice. `adding` gets its identifier just before.
    static func move(_ video: URL, name: String, besides original: String? = nil, adding: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard canRead else { throw Failure.accessDenied }
        let original = original.flatMap(asset)
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            options.originalFilename = name + ".mov"
            request.addResource(with: .video, fileURL: video, options: options)
            if let original {
                request.creationDate = original.creationDate
                request.location = original.location
            }
            if let id = request.placeholderForCreatedAsset?.localIdentifier { adding(id) }
        }
    }

    private static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    /// When these were filmed. Leaves out what the app isn't allowed to see.
    static func dates(_ ids: [String]) -> [(id: String, date: Date)] {
        ids.compactMap { id in asset(id).map { (id, $0.creationDate ?? .now) } }
    }

    /// Which of these are still in Photos, not counting Recently Deleted.
    static func existing(_ ids: [String]) -> Set<String> {
        var found: Set<String> = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) }
        return found
    }

    /// The video as filmed, which the ride data fits, and what a trim in Photos left of it.
    /// Downloads it if it is only in iCloud.
    static func video(_ id: String) async throws -> RideVideo {
        guard canRead else { throw Failure.accessDenied }
        guard let asset = asset(id) else { throw Failure.videoMissing }
        let options = PHVideoRequestOptions()
        options.version = .original
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let original: AVAsset = try await withCheckedThrowingContinuation { next in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, info in
                if let video { next.resume(returning: video) } else {
                    next.resume(throwing: info?[PHImageErrorKey] as? Error ?? Failure.videoMissing)
                }
            }
        }
        return RideVideo(asset: original, trim: await trim(of: asset))
    }

    private static func trim(of asset: PHAsset) async -> CMTimeRange? {
        guard PHAssetResource.assetResources(for: asset).contains(where: { $0.type == .adjustmentData }) else { return nil }
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        options.canHandleAdjustmentData = { _ in true }
        return await withCheckedContinuation { next in
            asset.requestContentEditingInput(with: options) { input, _ in
                next.resume(returning: input?.adjustmentData.flatMap { trim(in: $0.data) })
            }
        }
    }

    /// Photos describes its edits in compressed JSON. Apple doesn't document it, so anything unexpected counts as not trimmed.
    static func trim(in edits: Data) -> CMTimeRange? {
        struct Edits: Decodable {
            struct Time: Decodable {
                let value: Int64
                let timescale: Int32
                var time: CMTime { CMTime(value: value, timescale: timescale) }
            }
            struct Settings: Decodable { let startTime, endTime: Time? }
            struct Adjustment: Decodable {
                let identifier: String?
                let enabled: Bool?
                let settings: Settings?
            }
            let adjustments: [Adjustment]
        }
        guard let json = try? (edits as NSData).decompressed(using: .zlib) as Data,
              let trim = try? JSONDecoder().decode(Edits.self, from: json).adjustments.first(where: { $0.identifier == "Trim" }),
              trim.enabled != false, let start = trim.settings?.startTime?.time, let end = trim.settings?.endTime?.time,
              start.isNumeric, end.isNumeric, start >= .zero, end > start else { return nil }
        return CMTimeRange(start: start, end: end)
    }

    /// iOS asks the user first, and keeps them in Recently Deleted for a while.
    static func delete(_ ids: [String]) async throws {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }
}

/// A ride's video as it was filmed, and the part of it to use.
struct RideVideo: @unchecked Sendable {
    let asset: AVAsset
    var trim: CMTimeRange?

    /// What to play. It starts at zero, so the ride data is `trim.start` further on.
    func playable() async -> AVAsset {
        guard let trim else { return asset }
        let part = AVMutableComposition()
        guard (try? await part.insertTimeRange(trim, of: asset, at: .zero)) != nil else { return asset }
        if let turn = try? await asset.loadTracks(withMediaType: .video).first?.load(.preferredTransform) {
            part.tracks(withMediaType: .video).first?.preferredTransform = turn
        }
        return part
    }
}
