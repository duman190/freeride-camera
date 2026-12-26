import AVFoundation
import UIKit

/// A recording kept in the app: the clean video plus the ride data, so the overlay can be shown or hidden later.
/// Each clip is a folder in Documents, which also makes it visible in the Files app.
struct Clip: Identifiable, Hashable {
    let folder: URL
    var id: String { folder.lastPathComponent }
    var title: String { id }

    var cleanVideo: URL { folder.appending(path: "Without overlay.mov") }
    /// Moves to Photos after recording; stays here only if Photos couldn't take it.
    var overlayVideo: URL { folder.appending(path: "With overlay.mov") }
    var timelineFile: URL { folder.appending(path: "ride.json") }

    static func create(at date: Date = .now) throws -> Clip {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var folder = URL.documentsDirectory.appending(path: "Ride \(formatter.string(from: date))")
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

    func delete() throws { try FileManager.default.removeItem(at: folder) }

    func thumbnail() async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: cleanVideo))
        generator.maximumSize = CGSize(width: 400, height: 400)
        return (try? await generator.image(at: .zero).image).map { UIImage(cgImage: $0) }
    }
}

/// What the HUD showed, and when.
struct RideTimeline: Codable, Equatable {
    struct Entry: Codable, Equatable {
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
