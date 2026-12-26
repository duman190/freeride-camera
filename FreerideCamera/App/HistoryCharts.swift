import SwiftUI

/// One day, or one run of a day.
struct ChartPoint: Identifiable, Equatable {
    let id: Int
    /// Short enough for the axis, such as `12/24`.
    let label: String
    let title: String
    let stats: RideStats
}

/// How riding changed from day to day or run to run. The bars grow in one after another; touching the chart
/// shows the values of that day.
struct ProgressChart: View {
    enum Metric: String, CaseIterable { case vertical = "Vertical", speed = "Speed", distance = "Distance" }

    let points: [ChartPoint]
    @State private var metric = Metric.vertical
    @State private var revealed = 0
    @State private var selected: Int?
    @State private var progress = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let visible = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Chart", selection: $metric) {
                ForEach(Metric.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            headline
            SnowChart(points: points, value: value, second: metric == .speed ? { $0.stats.averageMPH } : nil,
                      revealed: revealed, progress: progress, selected: $selected)
                .frame(height: 190)
            if metric == .speed {
                HStack(spacing: 14) {
                    key("Max", .snow)
                    key("Avg", .babyBlue)
                }
            }
        }
        .padding(.vertical, 6)
        .task(id: metric) { await reveal() }
        .onChange(of: points.count) { _, count in revealed = count }  // a run was added or deleted
        .sensoryFeedback(.selection, trigger: picked?.id)
    }

    private var picked: ChartPoint? {
        selected.flatMap { points.indices.contains($0) ? points[$0] : nil }
    }

    private var headline: some View {
        let point = picked ?? points[points.count - 1]
        let text = switch metric {
        case .vertical: "\(whole(point.stats.verticalFeet)) ft"
        case .speed: "Max \(whole(point.stats.maxMPH)) · Avg \(whole(point.stats.averageMPH)) mph"
        case .distance: "\(point.stats.miles.formatted(.number.precision(.fractionLength(1)))) mi"
        }
        return VStack(alignment: .leading, spacing: 1) {
            Text(point.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text(text)
                .font(.system(.title3, design: .rounded, weight: .bold).monospacedDigit())
                .contentTransition(.numericText())
        }
        .animation(.snappy, value: point.id)
        .accessibilityElement(children: .combine)
    }

    private func value(_ point: ChartPoint) -> Double {
        switch metric {
        case .vertical: point.stats.verticalFeet
        case .speed: point.stats.maxMPH
        case .distance: point.stats.miles
        }
    }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func reveal() async {
        guard !reduceMotion else {
            progress = 1
            return revealed = points.count
        }
        revealed = 0
        progress = 0
        // Those before the visible part are already there; the rest take half a second together.
        let first = max(0, points.count - Self.visible)
        try? await Task.sleep(for: .milliseconds(120))
        withAnimation(.linear(duration: 1.1)) { progress = 1 }
        for index in first..<points.count {
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.55, bounce: 0.3)) { revealed = index + 1 }
            try? await Task.sleep(for: .milliseconds(60))
        }
        revealed = points.count
    }
}

/// The fastest trails of a resort: a white bar for the top speed and a baby blue one for the average, both with snow on top.
struct TrailSpeedChart: View {
    let trails: [(name: String, stats: RideStats)]
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fastest = trails.sorted { $0.stats.maxMPH > $1.stats.maxMPH }.prefix(6)
        let top = max(fastest.first?.stats.maxMPH ?? 1, 1)
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(fastest.enumerated()), id: \.element.name) { index, trail in
                VStack(alignment: .leading, spacing: 5) {
                    Text(trail.name).font(.subheadline)
                    bar(trail.stats.maxMPH, of: top, .snow, seed: 2 * index + 3)
                    bar(trail.stats.averageMPH, of: top, .babyBlue, seed: 2 * index + 4)
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.8, bounce: 0.2).delay(Double(index) * 0.08), value: grown)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(trail.name), max \(whole(trail.stats.maxMPH)), average \(whole(trail.stats.averageMPH)) miles per hour")
            }
            HStack(spacing: 14) {
                key("Max mph", .snow)
                key("Avg mph", .babyBlue)
            }
        }
        .background { Snowfall() }
        .padding(.vertical, 6)
        .onAppear { grown = true }
    }

    private func bar(_ value: Double, of top: Double, _ color: Color, seed: Int) -> some View {
        GeometryReader { space in
            HStack(spacing: 6) {
                SnowTrail(seed: UInt64(seed), color: color)
                    .frame(width: grown ? max(24, (space.size.width - 34) * value / top) : 24)
                Text(whole(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
        }
        .frame(height: SnowTrail.height)
    }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }
}

func whole(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0))) }
