import AVFoundation
import UIKit
import VideoToolbox

/// A recording kept in the app: the clean video plus the ride data, so the overlay can be shown or hidden later.
/// Each clip is a folder in Documents, which also makes it visible in the Files app.
struct Clip: Identifiable, Hashable, Sendable {
    let folder: URL
    var id: String { folder.lastPathComponent }
    var title: String { id }

    var cleanVideo: URL { folder.appending(path: "Without overlay.mov") }
    /// Moves to Photos after recording; stays here only if Photos couldn't take it.
    var overlayVideo: URL { folder.appending(path: "With overlay.mov") }
    var timelineFile: URL { folder.appending(path: "ride.json") }
    /// Hidden cached JPEG thumbnail so the Rides gallery and shutter button open instantly without decoding 4K HEVC.
    var thumbnailFile: URL { folder.appending(path: ".thumbnail.jpg") }

    /// Present until the overlay version has reached Photos.
    private var pendingMarker: URL { folder.appending(path: ".overlay-pending") }
    var isPending: Bool {
        get { FileManager.default.fileExists(atPath: pendingMarker.path) }
        nonmutating set {
            if newValue { try? Data().write(to: pendingMarker) } else { try? FileManager.default.removeItem(at: pendingMarker) }
        }
    }

    private static let dateFormatterLock = NSLock()
    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()

    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        return cache
    }()

    static func create(at date: Date = .now) throws -> Clip {
        let stamp = dateFormatterLock.withLock { dateFormatter.string(from: date) }
        var folder = URL.documentsDirectory.appending(path: "Ride \(stamp)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Videos are large, so keep them out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return Clip(folder: folder)
    }

    /// Newest first.
    static func all() -> [Clip] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: .documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        return folders.map(Clip.init).filter {
            FileManager.default.fileExists(atPath: $0.cleanVideo.path)
        }.sorted { $0.id > $1.id }
    }

    /// Off-main-thread version of `all()` so UI transitions never block on filesystem calls.
    static func loadAll() async -> [Clip] {
        await Task.detached(priority: .userInitiated) { all() }.value
    }

    func delete() throws {
        Self.thumbnailCache.removeObject(forKey: id as NSString)
        try FileManager.default.removeItem(at: folder)
    }

    /// Instant in-memory cache lookup for synchronous first-frame rendering in SwiftUI grids.
    func cachedThumbnail() -> UIImage? {
        Self.thumbnailCache.object(forKey: id as NSString)
    }

    func thumbnail() async -> UIImage? {
        if let cached = cachedThumbnail() { return cached }
        let thumbURL = thumbnailFile
        let videoURL = cleanVideo
        let key = id as NSString

        // Fast path: load tiny cached JPEG off the main thread (~0.5 ms).
        let fromDisk: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: thumbURL), let image = UIImage(data: data) else { return nil }
            return image
        }.value
        if let fromDisk {
            Self.thumbnailCache.setObject(fromDisk, forKey: key)
            return fromDisk
        }

        // Fallback for older clips without a cached JPEG: decode once and save to disk.
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.maximumSize = CGSize(width: 400, height: 400)
        generator.appliesPreferredTrackTransform = true
        guard let cg = try? await generator.image(at: .zero).image else { return nil }
        let image = UIImage(cgImage: cg)
        Self.thumbnailCache.setObject(image, forKey: key)
        Task.detached(priority: .utility) {
            if let jpeg = image.jpegData(compressionQuality: 0.78) {
                try? jpeg.write(to: thumbURL, options: .atomic)
            }
        }
        return image
    }

    /// Generates and caches a 400px thumbnail directly from a live camera frame (avoids decoding 4K HEVC after stopping).
    func saveThumbnail(from cgImage: CGImage) {
        let maxSide: CGFloat = 400
        let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return }
        let scale = min(1, maxSide / max(w, h))
        let targetSize = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            UIImage(cgImage: cgImage).draw(in: CGRect(origin: .zero, size: targetSize))
        }
        Self.thumbnailCache.setObject(image, forKey: id as NSString)
        if let jpeg = image.jpegData(compressionQuality: 0.78) {
            try? jpeg.write(to: thumbnailFile, options: .atomic)
        }
    }
}

/// What the HUD showed, and when.
struct RideTimeline: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// Seconds from the first frame.
        let time: Double
        let data: HUDData
    }

    private(set) var entries: [Entry] = []

    mutating func record(_ data: HUDData, at time: Double) {
        if entries.last?.data != data { entries.append(Entry(time: time, data: data)) }
    }

    /// The data on screen at `time`.
    func data(at time: Double) -> HUDData? {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].time <= time { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? entries[low - 1].data : entries.first?.data
    }
}
