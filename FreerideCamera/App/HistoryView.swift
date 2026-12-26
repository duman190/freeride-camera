import SwiftUI

/// Everything ridden so far: totals, then resorts and days to look into.
struct HistoryView: View {
    let history: RideHistory
    let done: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if history.descents.isEmpty {
                    ContentUnavailableView("No runs yet", systemImage: "mountain.2",
                                           description: Text("Runs are tracked while FreerideCam is open at a ski resort, recording or not."))
                } else {
                    let days = makeDayBuckets(history.descents)
                    let resorts = groups(history.descents, by: \.resort)
                    List {
                        StatsSection(title: "All time", stats: RideStats(history.descents), showsDays: true)
                        Section("Day by day") { ProgressChart(points: dayPoints(from: days)) }
                        Section("Resorts") {
                            ForEach(resorts, id: \.key) { resort, descents in
                                NavigationLink { ResortHistoryView(history: history, resort: resort) } label: {
                                    StatsRow(title: resort, stats: RideStats(descents))
                                }
                            }
                        }
                        DaysSection(history: history, resort: nil, days: days)
                    }
                }
            }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) } }
        }
    }
}

private struct ResortHistoryView: View {
    let history: RideHistory
    let resort: String

    var body: some View {
        let descents = history.descents.filter { $0.resort == resort }
        let days = makeDayBuckets(descents)
        let trails = RideStats.byTrail(in: descents)
        List {
            StatsSection(title: "Total", stats: RideStats(descents), showsDays: true)
            if !days.isEmpty { Section("Day by day") { ProgressChart(points: dayPoints(from: days)) } }
            if !trails.isEmpty {
                Section("Fastest trails") { TrailSpeedChart(trails: trails) }
                Section("Trails") {
                    ForEach(trails, id: \.name) { StatsRow(title: $0.name, stats: $0.stats) }
                }
            }
            DaysSection(history: history, resort: resort, days: days)
        }
        .navigationTitle(resort)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DayBucket: Identifiable {
    let day: Date
    let stats: RideStats
    var id: Date { day }
}

private struct DaysSection: View {
    let history: RideHistory
    let resort: String?
    let days: [DayBucket]

    var body: some View {
        Section("Days") {
            ForEach(days) { bucket in
                NavigationLink { DayHistoryView(history: history, day: bucket.day, resort: resort) } label: {
                    StatsRow(title: bucket.day.formatted(.dateTime.weekday().month().day().year()), stats: bucket.stats)
                }
            }
        }
    }
}

private struct DayHistoryView: View {
    let history: RideHistory
    let day: Date
    let resort: String?

    var body: some View {
        let calendar = Calendar.current
        let descents = history.descents.filter {
            calendar.isDate($0.start, inSameDayAs: day) && (resort == nil || $0.resort == resort)
        }
        let runs = descents.map { (descent: $0, stats: $0.stats) }
        List {
            StatsSection(title: "Total", stats: RideStats(descents), showsDays: false)
            if !runs.isEmpty { Section("Run by run") { ProgressChart(points: runPoints(runs)) } }
            Section {
                ForEach(runs, id: \.descent.id) { item in
                    let trails = item.descent.pieces.compactMap(\.trail)
                    StatsRow(title: trails.isEmpty ? "Off trail" : trails.joined(separator: " → "),
                             stats: item.stats, time: item.descent.start)
                }
                .onDelete { history.delete($0.map { descents[$0] }) }
            } header: {
                Text("Runs")
            } footer: {
                if !descents.isEmpty { Text("Swipe left to delete a run.") }
            }
        }
        .navigationTitle(day.formatted(.dateTime.weekday(.wide).month().day()))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private func groups<Key: Hashable>(_ descents: [Descent], by key: (Descent) -> Key) -> [(key: Key, value: [Descent])] {
    Dictionary(grouping: descents, by: key).sorted { $0.value.count > $1.value.count }
}

/// Newest first, computing each day's `RideStats` once for both the chart and the list.
private func makeDayBuckets(_ descents: [Descent]) -> [DayBucket] {
    let calendar = Calendar.current
    return Dictionary(grouping: descents, by: { calendar.startOfDay(for: $0.start) })
        .sorted { $0.key > $1.key }
        .map { DayBucket(day: $0.key, stats: RideStats($0.value)) }
}

/// Oldest first, as charts read.
private func dayPoints(from days: [DayBucket]) -> [ChartPoint] {
    days.reversed().enumerated().map { index, bucket in
        ChartPoint(id: index, label: bucket.day.formatted(.dateTime.month(.defaultDigits).day()),
                   title: bucket.day.formatted(.dateTime.weekday().month().day().year()), stats: bucket.stats)
    }
}

private func runPoints(_ runs: [(descent: Descent, stats: RideStats)]) -> [ChartPoint] {
    runs.reversed().enumerated().map { index, item in
        let trails = item.descent.pieces.compactMap(\.trail).joined(separator: " → ")
        return ChartPoint(id: index, label: "\(index + 1)", title: "Run \(index + 1)" + (trails.isEmpty ? "" : " · \(trails)"), stats: item.stats)
    }
}

private struct StatsSection: View {
    let title: String
    let stats: RideStats
    let showsDays: Bool
    /// The numbers count up once when the page opens.
    @State private var counted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Section(title) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: 3), alignment: .leading, spacing: 16) {
                tile("Top speed", stats.maxMPH, "mph")
                tile("Avg speed", stats.averageMPH, "mph")
                tile("Distance", stats.miles, "mi", digits: 1)
                tile("Vertical", stats.verticalFeet, "ft")
                tile("Avg per run", stats.verticalFeetPerRun, "ft")
                if showsDays {
                    tile("Avg per day", stats.verticalFeetPerDay, "ft")
                } else {
                    tile("Biggest run", stats.bestRunVerticalFeet, "ft")
                }
                tile("Runs", Double(stats.runs))
                if showsDays { tile("Days", Double(stats.days)) }
                tile("Time moving", text: Duration.seconds(stats.movingSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)))
                tile("Highest", stats.topAltitudeFeet, "ft")
                if let steepest = stats.steepest { tile("Steepest", Double(steepest), "°") }
            }
            .padding(.vertical, 6)
            .task {
                if !reduceMotion { try? await Task.sleep(for: .milliseconds(100)) }
                withAnimation(reduceMotion ? nil : .spring(duration: 0.9)) { counted = true }
            }
        }
    }

    private func tile(_ name: String, _ value: Double, _ unit: String? = nil, digits: Int = 0) -> some View {
        let shown = counted ? value : 0
        return tile(name, text: shown.formatted(.number.precision(.fractionLength(digits))), unit: unit)
            .contentTransition(.numericText(value: shown))
    }

    private func tile(_ name: String, text: String, unit: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(text).font(.system(.title3, design: .rounded, weight: .bold).monospacedDigit())
                if let unit { Text(unit).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StatsRow: View {
    let title: String
    let stats: RideStats
    var time: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text("Avg \(whole(stats.averageMPH)) · Max \(whole(stats.maxMPH)) mph · \(whole(stats.verticalFeet)) ft")
                .font(.subheadline.monospacedDigit())
            Text(time?.formatted(date: .omitted, time: .shortened) ?? (stats.runs == 1 ? "1 run" : "\(stats.runs) runs"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
