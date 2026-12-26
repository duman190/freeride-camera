import Foundation

/// How near everything is, 30 pictures per second, one byte per point (255 = nearest). Rows are stored as differences
/// and compressed, so any moment can be opened at once.
struct DepthFile: Sendable {
    static let fps = 30.0

    private struct Header: Codable {
        let width, height: Int
        /// Where each picture ends, counted from the first one.
        let ends: [Int]
    }

    private let header: Header
    private let data: Data
    private let start: Int
    var width: Int { header.width }
    var height: Int { header.height }
    var count: Int { header.ends.count }

    init(_ url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count > 8 else { throw CocoaError(.fileReadCorruptFile) }
        let size = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        guard size > 0, size <= data.count - 8 else { throw CocoaError(.fileReadCorruptFile) }
        header = try JSONDecoder().decode(Header.self, from: data[8..<8 + size])
        start = 8 + size
        guard let end = header.ends.last, start + end == data.count else { throw CocoaError(.fileReadCorruptFile) }
    }

    func index(at time: Double) -> Int { min(max(Int((time * Self.fps + 0.01).rounded(.down)), 0), count - 1) }

    func picture(_ index: Int) throws -> [UInt8] {
        let from = start + (index > 0 ? header.ends[index - 1] : 0), to = start + header.ends[index]
        var points = [UInt8](try (Data(data[from..<to]) as NSData).decompressed(using: .lzfse) as Data)
        guard points.count == width * height else { throw CocoaError(.fileReadCorruptFile) }
        points.withUnsafeMutableBufferPointer { points in
            for i in points.indices where i % width != 0 { points[i] &+= points[i - 1] }
        }
        return points
    }

    /// `picture` is asked for every picture in turn.
    static func write(to url: URL, width: Int, height: Int, count: Int, picture: (Int) throws -> [UInt8]) throws {
        let body = url.appendingPathExtension("body"), whole = url.appendingPathExtension("part")
        defer { for file in [body, whole] { try? FileManager.default.removeItem(at: file) } }
        try Data().write(to: body)
        var ends: [Int] = []
        let output = try FileHandle(forWritingTo: body)
        for index in 0..<count {
            try autoreleasepool {
                var points = try picture(index)
                points.withUnsafeMutableBufferPointer { points in
                    for i in points.indices.reversed() where i % width != 0 { points[i] &-= points[i - 1] }
                }
                let packed = try (Data(points) as NSData).compressed(using: .lzfse) as Data
                try output.write(contentsOf: packed)
                ends.append((ends.last ?? 0) + packed.count)
            }
        }
        try output.close()
        let header = try JSONEncoder().encode(Header(width: width, height: height, ends: ends))
        try (withUnsafeBytes(of: UInt64(header.count)) { Data($0) } + header).write(to: whole)
        let result = try FileHandle(forWritingTo: whole)
        try result.seekToEnd()
        let input = try FileHandle(forReadingFrom: body)
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty { try result.write(contentsOf: part) }
        try result.close()
        try input.close()
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: whole, to: url)  // so a stopped one never looks finished
    }
}
