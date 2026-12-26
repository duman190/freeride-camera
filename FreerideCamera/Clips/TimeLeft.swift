import Foundation

/// Guesses when a long job ends from how fast it has gone so far, so a hot phone counts too.
struct TimeLeft: Equatable {
    private let start: Date
    private var end: Date?

    init(start: Date = .now) { self.start = start }

    /// `progress` runs from 0 to 1.
    mutating func update(_ progress: Double, at now: Date = .now) {
        let spent = now.timeIntervalSince(start)
        guard progress >= 0.03, spent >= 2 else { return }  // too early to tell
        end = start.addingTimeInterval(spent / min(progress, 1))
    }

    func text(at now: Date = .now) -> String {
        guard let end else { return "Estimating…" }
        let seconds = end.timeIntervalSince(now)
        if seconds <= 5 { return "A few seconds left" }
        if seconds <= 90 { return "About \(Int((seconds / 5).rounded(.up)) * 5) seconds left" }
        return "About \(Int((seconds / 60).rounded(.up))) minutes left"
    }
}
