import AVFoundation
import os
import UIKit
import VideoToolbox

/// One recorded ride: the ride data, kept in the app, and the clean video, kept in Photos. The overlay is drawn from the
/// data, so it can be shown, hidden or exported at any time. Each clip is a folder in Documents, also visible in Files.
struct Clip: Identifiable, Hashable, Sendable {
    let folder: URL
    var id: String { folder.lastPathComponent }
    var title: String { id }

    /// Here while recording and until Photos has it. Rides from older versions keep it.
    var cleanVideo: URL { folder.appending(path: "Without overlay.mov") }
    /// An export on its way to Photos.
    var overlayVideo: URL { folder.appending(path: "With overlay.mov") }
    var timelineFile: URL { folder.appending(path: "ride.json") }
    /// Hidden cached JPEG thumbnail so the Rides gallery and shutter button open instantly without decoding 4K HEVC.
    var thumbnailFile: URL { folder.appending(path: ".thumbnail.jpg") }

    /// The video's place in Photos, and its size in bytes.
    private struct PhotoLink: Codable, Sendable {
        let id: String
        let size: Int64
    }
    /// In-memory cache of `.photo.json` by folder path so listing, sizing, and deleting avoid 4x redundant disk reads.
    private static let photoLinkCache = OSAllocatedUnfairLock<[String: PhotoLink?]>(initialState: [:])
    private static func clearPhotoLinkCache() {
        photoLinkCache.withLock { $0.removeAll(keepingCapacity: true) }
    }

    private var photoLinkFile: URL { folder.appending(path: ".photo.json") }
    private var photoLink: PhotoLink? {
        let key = folder.path
        if let cached = Self.photoLinkCache.withLock({ $0[key] }) {
            return cached
        }
        let decoded = (try? Data(contentsOf: photoLinkFile)).flatMap { try? JSONDecoder().decode(PhotoLink.self, from: $0) }
        Self.photoLinkCache.withLock { $0[key] = decoded }
        return decoded
    }

    var hasLocalVideo: Bool { FileManager.default.fileExists(atPath: cleanVideo.path) }
    /// Set once Photos has the video and the app no longer does.
    var photoID: String? { hasLocalVideo ? nil : photoLink?.id }

    /// Still has to go to Photos.
    var isPending: Bool {
        get { hasMarker(".overlay-pending") }
        nonmutating set { setMarker(".overlay-pending", newValue) }
    }
    /// The version the user asked for. Survives leaving the app.
    var wantedExport: ExportStyle? {
        get {
            guard let data = try? Data(contentsOf: folder.appending(path: ".overlay-wanted")) else { return nil }
            return (try? JSONDecoder().decode(ExportStyle.self, from: data)) ?? ExportStyle()  // empty in older versions
        }
        nonmutating set {
            let file = folder.appending(path: ".overlay-wanted")
            if let newValue { try? JSONEncoder().encode(newValue).write(to: file) } else { try? FileManager.default.removeItem(at: file) }
        }
    }
    /// A video that was already in Photos. It isn't the app's to delete.
    var isImported: Bool {
        get { hasMarker(".imported") }
        nonmutating set { setMarker(".imported", newValue) }
    }
    private func hasMarker(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appending(path: name).path) }
    private func setMarker(_ name: String, _ on: Bool) {
        let file = folder.appending(path: name)
        if on { try? Data().write(to: file) } else { try? FileManager.default.removeItem(at: file) }
    }

    /// Hands the video over to Photos. If that fails it stays here.
    func moveToPhotos() async throws {
        guard hasLocalVideo else { return isPending = false }
        // Photos had it already when the app was closed at the wrong moment.
        if let link = photoLink, PhotoLibrary.canRead, !PhotoLibrary.existing([link.id]).isEmpty {
            try FileManager.default.removeItem(at: cleanVideo)
            return isPending = false
        }
        let bytes = Int64((try? cleanVideo.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let linkFile = photoLinkFile
        let cacheKey = folder.path
        do {
            try await PhotoLibrary.move(cleanVideo, name: title) { id in
                let link = PhotoLink(id: id, size: bytes)
                if (try? JSONEncoder().encode(link).write(to: linkFile, options: .atomic)) != nil {
                    Self.photoLinkCache.withLock { $0[cacheKey] = link }
                } else {
                    _ = Self.photoLinkCache.withLock { $0.removeValue(forKey: cacheKey) }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: linkFile)
            Self.photoLinkCache.withLock { $0[cacheKey] = .some(nil) }
            throw error
        }
        // Without a readable link the ride couldn't find its video again, so then it keeps its own.
        if let link = photoLink, !PhotoLibrary.existing([link.id]).isEmpty { try? FileManager.default.removeItem(at: cleanVideo) }
        isPending = false
    }

    func video() async throws -> RideVideo {
        if let photoID { return try await PhotoLibrary.video(photoID) }
        return RideVideo(asset: AVURLAsset(url: cleanVideo))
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

    private static func folderName(_ date: Date) -> String { "Ride " + dateFormatterLock.withLock { dateFormatter.string(from: date) } }

    /// `camera` tells apart two rides filmed at once.
    static func create(at date: Date = .now, camera: String? = nil) throws -> Clip {
        var folder = URL.documentsDirectory.appending(path: folderName(date) + (camera.map { " " + $0 } ?? ""))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Videos are large, so keep them out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return Clip(folder: folder)
    }

    /// Adds videos that are in Photos already, without copying them. Returns how many are new here.
    static func add(photos: [(id: String, date: Date)]) throws -> Int {
        clearPhotoLinkCache()
        var known = Set(all().compactMap(\.photoID)), added = 0
        for photo in photos where known.insert(photo.id).inserted {
            var date = photo.date  // two videos can be from the same second
            while FileManager.default.fileExists(atPath: URL.documentsDirectory.appending(path: folderName(date)).path) { date += 1 }
            let clip = try create(at: date)
            do {
                clip.isImported = true
                try JSONEncoder().encode(PhotoLink(id: photo.id, size: 0)).write(to: clip.photoLinkFile, options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: clip.folder)
                throw error
            }
            added += 1
        }
        clearPhotoLinkCache()
        return added
    }

    /// Newest first.
    static func all() -> [Clip] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: .documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        return folders.map(Clip.init).filter { $0.hasLocalVideo || $0.photoLink != nil }.sorted { $0.id > $1.id }
    }

    /// Reads off the main thread, and leaves out rides whose video was deleted from Photos. Their data stays,
    /// so they come back if the video is recovered there.
    static func loadAll() async -> [Clip] {
        await Task.detached(priority: .userInitiated) {
            clearPhotoLinkCache()
            let folders = (try? FileManager.default.contentsOfDirectory(
                at: .documentsDirectory, includingPropertiesForKeys: nil)) ?? []
            var entries: [(clip: Clip, photoID: String?)] = []
            entries.reserveCapacity(folders.count)
            for folder in folders {
                let clip = Clip(folder: folder)
                if clip.hasLocalVideo {
                    entries.append((clip, nil))
                } else if let id = clip.photoLink?.id {
                    entries.append((clip, id))
                }
            }
            entries.sort { $0.clip.id > $1.clip.id }
            guard PhotoLibrary.canRead else { return entries.map(\.clip) }
            let photoIDs = entries.compactMap(\.photoID)
            guard !photoIDs.isEmpty else { return entries.map(\.clip) }
            let existing = PhotoLibrary.existing(photoIDs)
            return entries.compactMap { entry in
                entry.photoID.map(existing.contains) ?? true ? entry.clip : nil
            }
        }.value
    }

    /// Bytes this clip takes on the phone, in the app and in Photos.
    var size: Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let photoBytes: Int64 = hasLocalVideo ? 0 : (photoLink?.size ?? 0)
        return files.reduce(photoBytes) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Removes rides together with their videos in Photos, except videos that were added from there. Nothing is removed if the user says no to iOS.
    static func delete(_ clips: [Clip]) async throws {
        let ids = clips.filter { !$0.isImported }.compactMap(\.photoID)
        if !ids.isEmpty, PhotoLibrary.canRead { try await PhotoLibrary.delete(ids) }
        for clip in clips { try? clip.delete() }
    }

    func delete() throws {
        Self.thumbnailCache.removeObject(forKey: id as NSString)
        let key = folder.path
        _ = Self.photoLinkCache.withLock { $0.removeValue(forKey: key) }
        DepthMaker.forget(self)
        try FileManager.default.removeItem(at: folder)
    }

    /// Instant in-memory cache lookup for synchronous first-frame rendering in SwiftUI grids.
    func cachedThumbnail() -> UIImage? {
        Self.thumbnailCache.object(forKey: id as NSString)
    }

    func thumbnail() async -> UIImage? {
        if let cached = cachedThumbnail() { return cached }
        let thumbURL = thumbnailFile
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
        guard let video = try? await video().asset else { return nil }
        let generator = AVAssetImageGenerator(asset: video)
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

/// What an exported version shows.
struct ExportStyle: Codable, Equatable, Sendable {
    var overlay = true
    var is3D = false
    /// Next to the untouched video, to show before and after.
    var besideOriginal = false
    /// Downward camera pitch in the 3D view (`Off` by default for all clips).
    var tilt: Depth3DView.Tilt = .off
    /// Added to the name of the video in Photos.
    var name: String {
        let tiltTag = is3D && tilt != .off ? " tilt-\(tilt.rawValue)" : ""
        return (overlay ? " overlay" : "") + (is3D ? " 3D" : "") + tiltTag + (besideOriginal ? " before and after" : "")
    }

    init(overlay: Bool = true, is3D: Bool = false, besideOriginal: Bool = false, tilt: Depth3DView.Tilt = .off) {
        (self.overlay, self.is3D, self.besideOriginal, self.tilt) = (overlay, is3D, besideOriginal, tilt)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        overlay = try c.decodeIfPresent(Bool.self, forKey: .overlay) ?? true
        is3D = try c.decodeIfPresent(Bool.self, forKey: .is3D) ?? false
        besideOriginal = try c.decodeIfPresent(Bool.self, forKey: .besideOriginal) ?? false
        tilt = try c.decodeIfPresent(Depth3DView.Tilt.self, forKey: .tilt) ?? .off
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
