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
                    List {
                        StatsSection(title: "All time", stats: RideStats(history.descents), showsDays: true)
                        Section("Day by day") { ProgressChart(points: dayPoints(history.descents)) }
                        Section("Resorts") {
                            ForEach(groups(history.descents, by: \.resort), id: \.key) { resort, descents in
                                NavigationLink { ResortHistoryView(history: history, resort: resort) } label: {
                                    StatsRow(title: resort, stats: RideStats(descents))
                                }
                            }
                        }
                        DaysSection(history: history, resort: nil)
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
        let trails = Set(descents.flatMap { $0.pieces.compactMap(\.trail) })
            .map { (name: $0, stats: RideStats(descents, trail: $0)) }
            .sorted { ($0.stats.runs, $0.stats.verticalFeet) > ($1.stats.runs, $1.stats.verticalFeet) }
        List {
            StatsSection(title: "Total", stats: RideStats(descents), showsDays: true)
            if !descents.isEmpty { Section("Day by day") { ProgressChart(points: dayPoints(descents)) } }
            if !trails.isEmpty {
                Section("Fastest trails") { TrailSpeedChart(trails: trails) }
                Section("Trails") {
                    ForEach(trails, id: \.name) { StatsRow(title: $0.name, stats: $0.stats) }
                }
            }
            DaysSection(history: history, resort: resort)
        }
        .navigationTitle(resort)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DaysSection: View {
    let history: RideHistory
    let resort: String?

    var body: some View {
        let descents = resort == nil ? history.descents : history.descents.filter { $0.resort == resort }
        Section("Days") {
            ForEach(groups(descents, by: { Calendar.current.startOfDay(for: $0.start) }).sorted { $0.key > $1.key }, id: \.key) { day, runs in
                NavigationLink { DayHistoryView(history: history, day: day, resort: resort) } label: {
                    StatsRow(title: day.formatted(.dateTime.weekday().month().day().year()), stats: RideStats(runs))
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
        let descents = history.descents.filter {
            Calendar.current.isDate($0.start, inSameDayAs: day) && (resort == nil || $0.resort == resort)
        }
        List {
            StatsSection(title: "Total", stats: RideStats(descents), showsDays: false)
            if !descents.isEmpty { Section("Run by run") { ProgressChart(points: runPoints(descents)) } }
            Section {
                ForEach(descents) { descent in
                    let trails = descent.pieces.compactMap(\.trail)
                    StatsRow(title: trails.isEmpty ? "Off trail" : trails.joined(separator: " → "),
                             stats: descent.stats, time: descent.start)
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

/// Oldest first, as charts read.
private func dayPoints(_ descents: [Descent]) -> [ChartPoint] {
    groups(descents, by: { Calendar.current.startOfDay(for: $0.start) }).sorted { $0.key < $1.key }.enumerated().map { index, day in
        ChartPoint(id: index, label: day.key.formatted(.dateTime.month(.defaultDigits).day()),
                   title: day.key.formatted(.dateTime.weekday().month().day().year()), stats: RideStats(day.value))
    }
}

private func runPoints(_ descents: [Descent]) -> [ChartPoint] {
    descents.reversed().enumerated().map { index, descent in
        let trails = descent.pieces.compactMap(\.trail).joined(separator: " → ")
        return ChartPoint(id: index, label: "\(index + 1)", title: "Run \(index + 1)" + (trails.isEmpty ? "" : " · \(trails)"), stats: descent.stats)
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
