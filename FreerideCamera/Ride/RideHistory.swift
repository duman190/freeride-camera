import Foundation
import Observation

/// One descent, from the top of a run to the next lift, in SI units.
struct Descent: Codable, Equatable, Identifiable, Sendable {
    /// The part of a descent ridden on one trail.
    struct Piece: Codable, Equatable, Sendable {
        /// Nil away from named trails.
        var trail: String?
        var movingSeconds = 0.0
        var metres = 0.0
        var maxSpeed = 0.0
        var vertical = 0.0
        /// Degrees. Nil for rides from before the app measured it.
        var steepest: Int?
    }

    var id = UUID()
    var resort: String
    var start: Date
    var end: Date
    var topAltitude: Double
    var pieces: [Piece] = []

    var stats: RideStats { RideStats([self]) }
}

/// Totals over any set of descents, in the units shown on screen.
struct RideStats: Equatable, Sendable {
    private(set) var runs = 0
    private(set) var days = 0
    private(set) var verticalFeet = 0.0
    private(set) var bestRunVerticalFeet = 0.0
    private(set) var maxMPH = 0.0
    private(set) var miles = 0.0
    private(set) var movingSeconds = 0.0
    private(set) var topAltitudeFeet = 0.0
    /// Degrees.
    private(set) var steepest: Int?

    var averageMPH: Double { movingSeconds > 0 ? miles / movingSeconds * 3600 : 0 }
    var verticalFeetPerRun: Double { runs > 0 ? verticalFeet / Double(runs) : 0 }
    var verticalFeetPerDay: Double { days > 0 ? verticalFeet / Double(days) : 0 }

    /// With `trail`, counts only the parts ridden on it.
    init(_ descents: [Descent], trail: String? = nil) {
        let calendar = Calendar.current
        var dates = Set<Date>()
        for descent in descents {
            var matched = false
            var verticalM = 0.0
            var maxSpeedMS = 0.0
            var metres = 0.0
            var moving = 0.0
            var runSteepest: Int?
            for piece in descent.pieces {
                if let trail, piece.trail != trail { continue }
                matched = true
                verticalM += piece.vertical
                if piece.maxSpeed > maxSpeedMS { maxSpeedMS = piece.maxSpeed }
                metres += piece.metres
                moving += piece.movingSeconds
                if let slope = piece.steepest {
                    runSteepest = max(runSteepest ?? 0, slope)
                }
            }
            guard matched else { continue }
            runs += 1
            dates.insert(calendar.startOfDay(for: descent.start))
            let vertical = verticalM * 3.28084
            verticalFeet += vertical
            if vertical > bestRunVerticalFeet { bestRunVerticalFeet = vertical }
            let mph = maxSpeedMS * 2.236936
            if mph > maxMPH { maxMPH = mph }
            miles += metres / 1609.344
            movingSeconds += moving
            if let slope = runSteepest { steepest = max(steepest ?? 0, slope) }
            let alt = descent.topAltitude * 3.28084
            if alt > topAltitudeFeet { topAltitudeFeet = alt }
        }
        days = dates.count
    }

    /// Computes stats for every named trail in one single pass (O(total pieces) instead of O(trails * descents * pieces)).
    static func byTrail(in descents: [Descent]) -> [(name: String, stats: RideStats)] {
        struct Accumulator {
            var stats = RideStats([])
            var dates = Set<Date>()
        }
        struct RunTotals {
            var verticalM = 0.0
            var maxSpeedMS = 0.0
            var metres = 0.0
            var moving = 0.0
            var steepest: Int?
        }

        let calendar = Calendar.current
        var byName: [String: Accumulator] = [:]
        var runByTrail: [String: RunTotals] = [:]

        for descent in descents {
            runByTrail.removeAll(keepingCapacity: true)
            for piece in descent.pieces {
                guard let name = piece.trail else { continue }
                var totals = runByTrail[name] ?? RunTotals()
                totals.verticalM += piece.vertical
                if piece.maxSpeed > totals.maxSpeedMS { totals.maxSpeedMS = piece.maxSpeed }
                totals.metres += piece.metres
                totals.moving += piece.movingSeconds
                if let slope = piece.steepest {
                    totals.steepest = max(totals.steepest ?? 0, slope)
                }
                runByTrail[name] = totals
            }
            guard !runByTrail.isEmpty else { continue }
            let day = calendar.startOfDay(for: descent.start)
            let topAlt = descent.topAltitude * 3.28084
            for (name, totals) in runByTrail {
                var acc = byName[name] ?? Accumulator()
                acc.stats.runs += 1
                acc.dates.insert(day)
                let vertical = totals.verticalM * 3.28084
                acc.stats.verticalFeet += vertical
                if vertical > acc.stats.bestRunVerticalFeet { acc.stats.bestRunVerticalFeet = vertical }
                let mph = totals.maxSpeedMS * 2.236936
                if mph > acc.stats.maxMPH { acc.stats.maxMPH = mph }
                acc.stats.miles += totals.metres / 1609.344
                acc.stats.movingSeconds += totals.moving
                if let slope = totals.steepest { acc.stats.steepest = max(acc.stats.steepest ?? 0, slope) }
                if topAlt > acc.stats.topAltitudeFeet { acc.stats.topAltitudeFeet = topAlt }
                byName[name] = acc
            }
        }

        return byName.map { name, acc in
            var stats = acc.stats
            stats.days = acc.dates.count
            return (name: name, stats: stats)
        }.sorted { ($0.stats.runs, $0.stats.verticalFeet) > ($1.stats.runs, $1.stats.verticalFeet) }
    }
}

/// Splits a stream of GPS fixes into descents. Going up (lifts, hiking) is left out.
///
/// Fixes wait until the altitude settles what they were: a new low makes them part of the descent, a clear
/// climb makes them part of the lift ride. Vertical is counted from low to low, so GPS noise adds nothing.
struct DescentDetector {
    struct Fix {
        var time: Date
        var resort: String
        var trail: String?
        /// Metres and metres per second.
        var altitude: Double
        var speed: Double
        /// Degrees.
        var slope: Int?
    }

    /// A climb or drop has to be this many metres to count: more than altitude noise or a roller on the run.
    private static let turn = 12.0
    /// Slower than this is standing still, and doesn't lower the average speed.
    private static let moving = 0.9
    /// GPS silence longer than this ends the descent.
    private static let longestGap: TimeInterval = 60

    private(set) var current: Descent?
    private var waiting: [Fix] = []
    /// The highest point while climbing, the lowest while descending.
    private var turningPoint = 0.0
    private var last: Fix?
    private var trail: String?
    private var candidate: (trail: String?, count: Int) = (nil, 0)

    /// Returns a descent when `fix` shows that it is over.
    mutating func add(_ fix: Fix) -> Descent? {
        var finished: Descent?
        if let last, fix.resort != last.resort || fix.time.timeIntervalSince(last.time) > Self.longestGap { finished = finish() }
        guard last.map({ fix.time > $0.time }) ?? true else { return finished }

        var fix = fix
        fix.trail = steady(fix.trail)
        if last == nil { turningPoint = fix.altitude }
        last = fix
        waiting.append(fix)

        if current != nil {
            if fix.altitude < turningPoint {
                commit()
            } else if fix.altitude - turningPoint >= Self.turn {
                finished = current
                current = nil
                turningPoint = fix.altitude
                waiting = [fix]
            }
        } else if fix.altitude >= turningPoint {
            turningPoint = fix.altitude
            waiting = [fix]
        } else if turningPoint - fix.altitude >= Self.turn {
            current = Descent(resort: fix.resort, start: waiting[0].time, end: fix.time, topAltitude: turningPoint)
            commit()
        }
        return finished
    }

    /// Ends the descent now, for example when the app closes.
    mutating func finish() -> Descent? {
        defer { self = DescentDetector() }
        return snapshot
    }

    /// The descent so far, including the fixes since its lowest point.
    var snapshot: Descent? {
        var copy = self
        guard copy.current != nil else { return nil }
        copy.commit()
        return copy.current
    }

    /// Adds the waiting fixes to the descent. The newest one stays as the start of the next step.
    private mutating func commit() {
        guard var descent = current, let newest = waiting.last else { return }
        for (from, to) in zip(waiting, waiting.dropFirst()) {
            let index = descent.pieces.firstIndex { $0.trail == to.trail } ?? {
                descent.pieces.append(.init(trail: to.trail))
                return descent.pieces.count - 1
            }()
            if to.altitude < turningPoint {
                descent.pieces[index].vertical += turningPoint - to.altitude
                turningPoint = to.altitude
            }
            let seconds = to.time.timeIntervalSince(from.time)
            // After a pause in the signal, nobody knows how fast it went.
            guard to.speed >= Self.moving, seconds <= 5 else { continue }
            descent.pieces[index].movingSeconds += seconds
            descent.pieces[index].metres += to.speed * seconds
            // Two fixes in a row have to agree, so one GPS spike can't set a record.
            descent.pieces[index].maxSpeed = max(descent.pieces[index].maxSpeed, min(from.speed, to.speed))
            if let before = from.slope, let after = to.slope {
                descent.pieces[index].steepest = max(descent.pieces[index].steepest ?? 0, min(before, after))
            }
        }
        descent.end = newest.time
        current = descent
        waiting = [newest]
    }

    /// Changes trail only after three fixes in a row, so crossing another run doesn't count as riding it.
    private mutating func steady(_ new: String?) -> String? {
        if last == nil { trail = new }
        if new == trail {
            candidate = (new, 0)
        } else {
            candidate = candidate.trail == new ? (new, candidate.count + 1) : (new, 1)
            if candidate.count >= 3 { trail = new }
        }
        return trail
    }
}

/// Every descent recorded on this phone. One small file per day in Documents/History, which installing the app
/// again over itself keeps, and which shows up in the Files app for copying elsewhere.
@MainActor @Observable
final class RideHistory {
    /// Newest first.
    private(set) var descents: [Descent] = []

    private static let fileName: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'.json'"
        return formatter
    }()

    /// Serial background queue shared by both `save` and `read` so disk I/O never blocks `@MainActor`
    /// while preserving strict FIFO ordering across immediate reloads.
    private nonisolated static let ioQueue = DispatchQueue(label: "ride.history.io", qos: .utility)

    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var detector = DescentDetector()
    @ObservationIgnored private var savedAt = Date.distantPast
    @ObservationIgnored private var isLoaded = false

    /// Fake rides, which `RideDemo` makes, stay out of the real history.
    nonisolated static var defaultFolder: URL {
        ProcessInfo.processInfo.environment["DEMO_HISTORY"] == nil
            ? .documentsDirectory.appending(path: "History") : .temporaryDirectory.appending(path: "Demo history")
    }

    init(folder: URL = RideHistory.defaultFolder) {
        self.folder = folder
    }

    /// Reads the files once. Fixes that arrive earlier are kept.
    func load() async {
        guard !isLoaded else { return }
        let folder = folder
        let saved: [Descent] = await withCheckedContinuation { continuation in
            Self.ioQueue.async { continuation.resume(returning: Self.read(folder)) }
        }
        guard !isLoaded else { return }
        isLoaded = true
        let known = Set(descents.map(\.id))
        descents = (descents + saved.filter { !known.contains($0.id) }).sorted { $0.start > $1.start }
        // Anything finished while loading was not written yet.
        let calendar = Calendar.current
        for day in Set(descents.filter { known.contains($0.id) }.map { calendar.startOfDay(for: $0.start) }) {
            save(dayOf: day)
        }
    }

    func add(_ fix: DescentDetector.Fix) {
        if let finished = detector.add(fix) { store(finished) }
        // Save along the way, so a dead battery loses seconds and not the run.
        if fix.time.timeIntervalSince(savedAt) > 15, let current = detector.snapshot {
            savedAt = fix.time
            store(current)
        }
    }

    /// Call when tracking stops.
    func finish() {
        if let last = detector.finish() { store(last) }
    }

    func delete(_ removed: [Descent]) {
        let ids = Set(removed.map(\.id))
        descents.removeAll { ids.contains($0.id) }
        let calendar = Calendar.current
        for day in Set(removed.map { calendar.startOfDay(for: $0.start) }) { save(dayOf: day) }
    }

    private func store(_ descent: Descent) {
        if let index = descents.firstIndex(where: { $0.id == descent.id }) {
            descents[index] = descent
        } else {
            descents.insert(descent, at: 0)
        }
        save(dayOf: descent.start)
    }

    private func save(dayOf date: Date) {
        guard isLoaded else { return }  // writing now would replace a day that isn't read yet
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: date)
        let file = folder.appending(path: Self.fileName.string(from: day))
        let rides = descents.filter { calendar.isDate($0.start, inSameDayAs: day) }
        let folder = folder
        Self.ioQueue.async {
            if rides.isEmpty {
                try? FileManager.default.removeItem(at: file)
                return
            }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try? encoder.encode(rides).write(to: file, options: .atomic)
        }
    }

    private nonisolated static func read(_ folder: URL) -> [Descent] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.pathExtension == "json" }.flatMap { file in
            (try? decoder.decode([Descent].self, from: Data(contentsOf: file))) ?? []
        }
    }
}
