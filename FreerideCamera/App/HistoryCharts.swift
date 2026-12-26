import Charts
import SwiftUI

private extension Color {
    /// Checked for color blindness and contrast on the dark list background.
    static let chartBlue = Color(red: 0x33 / 255, green: 0x8C / 255, blue: 0xED / 255)
    static let chartOrange = Color(red: 0xE7 / 255, green: 0x66 / 255, blue: 0x24 / 255)
}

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
    @State private var selected: Double?
    @State private var scroll = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let visible = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Chart", selection: $metric) {
                ForEach(Metric.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            headline
            chart.frame(height: 190)
            if metric == .speed {
                HStack(spacing: 14) {
                    key("Max", .chartBlue)
                    key("Avg", .chartOrange)
                }
            }
        }
        .padding(.vertical, 6)
        .task(id: metric) { await reveal() }
        .onChange(of: points.count) { _, count in revealed = count }  // a run was added or deleted
        .sensoryFeedback(.selection, trigger: picked?.id)
    }

    private var picked: ChartPoint? {
        guard let selected else { return nil }
        let index = Int(selected.rounded())
        return points.indices.contains(index) ? points[index] : nil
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

    private var chart: some View {
        let top = points.map(value).max() ?? 0
        return Chart {
            ForEach(points) { point in
                let grown = point.id < revealed
                if metric == .speed {
                    LineMark(x: .value("Day", point.id), y: .value("Max mph", grown ? point.stats.maxMPH : 0), series: .value("Speed", "Max"))
                        .accessibilityHidden(true)
                        .foregroundStyle(Color.chartBlue)
                    LineMark(x: .value("Day", point.id), y: .value("Avg mph", grown ? point.stats.averageMPH : 0), series: .value("Speed", "Avg"))
                        .accessibilityHidden(true)
                        .foregroundStyle(Color.chartOrange)
                    PointMark(x: .value("Day", point.id), y: .value("Max mph", grown ? point.stats.maxMPH : 0))
                        .foregroundStyle(Color.chartBlue)
                        .symbolSize(70)
                        .accessibilityLabel(point.title)
                        .opacity(emphasis(point))
                    PointMark(x: .value("Day", point.id), y: .value("Avg mph", grown ? point.stats.averageMPH : 0))
                        .foregroundStyle(Color.chartOrange)
                        .symbolSize(70)
                        .accessibilityLabel(point.title)
                        .opacity(emphasis(point))
                } else {
                    BarMark(x: .value("Day", point.id), y: .value(metric.rawValue, grown ? value(point) : 0), width: .fixed(22))
                        .foregroundStyle(Color.chartBlue)
                        .clipShape(.rect(topLeadingRadius: 4, topTrailingRadius: 4))
                        .opacity(emphasis(point))
                        .accessibilityLabel(point.title)
                }
            }
            if let picked {
                RuleMark(x: .value("Day", picked.id))
                    .foregroundStyle(.white.opacity(0.35))
                    .lineStyle(.init(lineWidth: 1))
                    .zIndex(-1)
            }
        }
        // Fixed, so the axis stands still while the bars grow.
        .chartYScale(domain: 0...max(top * 1.1, 1))
        .chartXScale(domain: -0.6...(Double(max(points.count, 4)) - 0.4))
        .chartXAxis {
            AxisMarks(values: points.map(\.id)) { mark in
                AxisValueLabel(centered: false, anchor: .top) {
                    if let index = mark.as(Int.self), points.indices.contains(index) { Text(points[index].label) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine().foregroundStyle(.white.opacity(0.12))
                AxisValueLabel()
            }
        }
        .chartLegend(.hidden)
        .chartXSelection(value: $selected)
        // A tap keeps the day selected, and leaves dragging to scrolling.
        .chartGesture { chart in SpatialTapGesture().onEnded { chart.selectXValue(at: $0.location.x) } }
        .chartScrollableAxes(points.count > Self.visible ? .horizontal : [])
        .chartXVisibleDomain(length: Double(points.count > Self.visible ? Self.visible : max(points.count, 4)) + 0.2)
        .chartScrollPosition(x: $scroll)
        .onAppear { scroll = max(-0.6, Double(points.count - Self.visible) - 0.6) }  // the newest first
    }

    private func value(_ point: ChartPoint) -> Double {
        switch metric {
        case .vertical: point.stats.verticalFeet
        case .speed: point.stats.maxMPH
        case .distance: point.stats.miles
        }
    }

    private func emphasis(_ point: ChartPoint) -> Double { picked == nil || picked?.id == point.id ? 1 : 0.35 }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func reveal() async {
        guard !reduceMotion else { return revealed = points.count }
        revealed = 0
        // Those before the visible part are already there; the rest take half a second together.
        let first = max(0, points.count - Self.visible)
        try? await Task.sleep(for: .milliseconds(120))
        for index in first..<points.count {
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.55, bounce: 0.3)) { revealed = index + 1 }
            try? await Task.sleep(for: .milliseconds(60))
        }
        revealed = points.count
    }
}

/// The fastest trails of a resort, with the average speed as a second bar.
struct TrailSpeedChart: View {
    let trails: [(name: String, stats: RideStats)]
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fastest = trails.sorted { $0.stats.maxMPH > $1.stats.maxMPH }.prefix(6)
        let top = max(fastest.first?.stats.maxMPH ?? 1, 1)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(fastest.enumerated()), id: \.element.name) { index, trail in
                VStack(alignment: .leading, spacing: 4) {
                    Text(trail.name).font(.subheadline)
                    bar(trail.stats.maxMPH, of: top, .chartBlue)
                    bar(trail.stats.averageMPH, of: top, .chartOrange)
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.7, bounce: 0.25).delay(Double(index) * 0.08), value: grown)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(trail.name), max \(whole(trail.stats.maxMPH)), average \(whole(trail.stats.averageMPH)) miles per hour")
            }
            HStack(spacing: 14) {
                key("Max mph", .chartBlue)
                key("Avg mph", .chartOrange)
            }
        }
        .padding(.vertical, 6)
        .onAppear { grown = true }
    }

    private func bar(_ value: Double, of top: Double, _ color: Color) -> some View {
        GeometryReader { space in
            HStack(spacing: 6) {
                UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                    .fill(color)
                    .frame(width: grown ? max(2, (space.size.width - 34) * value / top) : 2)
                Text(whole(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
        }
        .frame(height: 12)
    }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }
    }
}

func whole(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0))) }
