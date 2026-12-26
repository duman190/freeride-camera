import SwiftUI

/// Packed snow with a fresh layer on top, while more snow falls behind it. One value per day makes bars with a snow
/// hat, two make a ridge with a line through it. The top of the snow marks the value.
struct SnowChart: View {
    let points: [ChartPoint]
    let value: (ChartPoint) -> Double
    /// Drawn as a line inside the snow; without it the chart has bars.
    var second: ((ChartPoint) -> Double)?
    /// How many bars have risen from the ground so far.
    let revealed: Int
    /// The same for a ridge, from 0 to 1.
    let progress: Double
    @Binding var selected: Int?

    private static let visible = 8
    private static let axisWidth: CGFloat = 46, labelHeight: CGFloat = 20, headroom: CGFloat = 6

    var body: some View {
        let scale = Scale(top: points.map(value).max() ?? 0)
        GeometryReader { space in
            let plot = CGSize(width: space.size.width - Self.axisWidth, height: space.size.height - Self.labelHeight - Self.headroom)
            let slot = plot.width / CGFloat(max(4, min(points.count, Self.visible)))
            ZStack(alignment: .topLeading) {
                grid(scale, plot)
                Snowfall()
                    .frame(width: plot.width, height: plot.height + Self.headroom)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(points) { column($0, scale: scale, plot: plot, slot: slot) }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollDisabled(points.count <= Self.visible)
                .defaultScrollAnchor(points.count > Self.visible ? .trailing : .leading)  // the newest first
                .frame(width: plot.width)
            }
        }
    }

    private func column(_ point: ChartPoint, scale: Scale, plot: CGSize, slot: CGFloat) -> some View {
        let isDimmed = selected != nil && selected != point.id
        let height = point.id < revealed ? plot.height * value(point) / scale.end : 0
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            Group {
                if let second {
                    SnowRidge(index: point.id, first: max(0, points.count - Self.visible), slot: slot,
                              tops: points.map { plot.height * value($0) / scale.end },
                              lines: points.map { plot.height * second($0) / scale.end }, progress: progress)
                        .frame(width: slot, height: plot.height + Self.headroom)
                } else {
                    SnowBar(seed: UInt64(point.id + 3))
                        .frame(width: min(38, slot * 0.92), height: max(0, height))
                }
            }
            .opacity(isDimmed ? 0.35 : 1)
            Text(point.label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(height: Self.labelHeight, alignment: .bottom)
        }
        .frame(width: slot, height: plot.height + Self.labelHeight + Self.headroom)
        .contentShape(.rect)
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { selected = selected == point.id ? nil : point.id } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(point.title)
        .accessibilityValue(([value(point)] + (second.map { [$0(point)] } ?? []))
            .map { $0.formatted(.number.precision(.fractionLength(0...1))) }.joined(separator: ", average "))
        .accessibilityAddTraits(.isButton)
    }

    private func grid(_ scale: Scale, _ plot: CGSize) -> some View {
        ForEach(scale.ticks, id: \.self) { tick in
            let y = Self.headroom + plot.height * (1 - tick / scale.end)
            Rectangle().fill(.white.opacity(0.12)).frame(width: plot.width, height: 0.7).position(x: plot.width / 2, y: y)
            Text(tick.formatted()).font(.caption2).foregroundStyle(.secondary).fixedSize()
                .frame(width: Self.axisWidth - 6, alignment: .leading)
                .position(x: plot.width + Self.axisWidth / 2 + 3, y: y)
        }
        .accessibilityHidden(true)
    }

    /// Round numbers for the axis, about four of them.
    struct Scale {
        let ticks: [Double]
        let end: Double

        init(top: Double) {
            let top = max(top, 1), rough = top / 4, power = pow(10, floor(log10(rough)))
            let step = ([1, 2, 2.5, 5].map { $0 * power }.first { $0 >= rough }) ?? 10 * power
            end = top * 1.1
            ticks = Array(stride(from: 0, through: end, by: step))
        }
    }
}

/// Same numbers for the same seed, so a bar looks the same each time it is drawn.
private struct SeededRandom {
    private var state: UInt64
    init(_ seed: UInt64) {
        state = seed &* 7919 &+ 13
        for _ in 0..<4 { _ = next(0, 1) }
    }
    mutating func next(_ low: Double, _ high: Double) -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return low + (high - low) * Double((state >> 33) % 10000) / 10000
    }
}

extension Color {
    static let snow = rgb(214, 230, 247)
    /// Stands out on snow and on the dark list.
    static let ice = rgb(36, 110, 225)
    static let babyBlue = rgb(142, 192, 246)
}

private func rgb(_ red: Double, _ green: Double, _ blue: Double) -> Color {
    Color(red: red / 255, green: green / 255, blue: blue / 255)
}

/// Fills its height, so it grows when that is animated.
private struct SnowBar: View {
    let seed: UInt64

    var body: some View {
        Canvas { context, size in
            guard size.height > 1 else { return }
            var random = SeededRandom(seed)
            let thick = min(20, size.height), overhang = size.width * 0.13
            let hat = Self.hat(in: CGRect(x: 0, y: 0, width: size.width, height: thick), &random)
            let top = thick * 0.45
            let bar = CGRect(x: overhang, y: top, width: size.width - 2 * overhang, height: size.height - top)
            let body = Path(bar)

            context.fill(body, with: .linearGradient(
                Gradient(colors: [rgb(214, 230, 247), rgb(176, 206, 240), rgb(132, 174, 226)]),
                startPoint: CGPoint(x: 0, y: bar.minY), endPoint: CGPoint(x: 0, y: bar.maxY)))
            context.drawLayer { layer in
                layer.clip(to: body)
                // Rounded by light from the left.
                layer.fill(body, with: .linearGradient(
                    Gradient(stops: [.init(color: .white.opacity(0.55), location: 0), .init(color: .white.opacity(0), location: 0.4),
                                     .init(color: rgb(70, 115, 185).opacity(0.38), location: 1)]),
                    startPoint: CGPoint(x: bar.minX, y: 0), endPoint: CGPoint(x: bar.maxX, y: 0)))
                // Counted from the ground, so the sparkles stay put while the bar grows.
                for _ in 0..<60 {
                    let side = random.next(0.6, 1.5), x = random.next(bar.minX, bar.maxX), y = size.height - random.next(0, 200)
                    layer.fill(Path(ellipseIn: CGRect(x: x, y: y, width: side, height: side)), with: .color(.white.opacity(random.next(0.5, 1))))
                }
                layer.drawLayer { shadow in
                    shadow.addFilter(.blur(radius: 3))
                    shadow.fill(hat.offsetBy(dx: 1.5, dy: 5), with: .color(rgb(45, 85, 150).opacity(0.6)))
                }
            }

            context.fill(hat, with: .linearGradient(Gradient(colors: [.white, rgb(246, 250, 255), rgb(205, 223, 244)]),
                                                    startPoint: .zero, endPoint: CGPoint(x: 0, y: thick)))
            context.drawLayer { layer in
                layer.clip(to: hat)
                layer.drawLayer { shade in
                    shade.addFilter(.blur(radius: 2.5))
                    shade.stroke(hat.offsetBy(dx: -1.5, dy: -2), with: .color(rgb(95, 140, 205).opacity(0.55)), lineWidth: 2.5)
                }
                layer.drawLayer { light in
                    light.addFilter(.blur(radius: 1))
                    light.stroke(hat.offsetBy(dx: 0.8, dy: 1.4), with: .color(.white), lineWidth: 2)
                }
            }
        }
    }

    /// A soft heap that hangs over the edge in rounded lobes. Its highest point touches the top of `rect`.
    private static func hat(in rect: CGRect, _ random: inout SeededRandom) -> Path {
        let steps = 60, a = random.next(0, 6.28), b = random.next(0, 6.28), lean = random.next(-0.15, 0.15)
        var above: [Double] = [], below: [Double] = []
        for step in 0...steps {
            let u: Double = -cos(Double.pi * Double(step) / Double(steps))
            let dome: Double = pow(max(0, 1 - pow(abs(u), 2.4)), 0.5)
            above.append(dome * (1 + 0.07 * sin(u * 4.6 + a) + lean * u))
            let full: Double = pow(max(0, 1 - pow(abs(u), 7)), 0.5)
            let lobes: Double = 0.62 + 0.38 * sin(u * 6.6 + b)
            below.append(full * lobes)
        }
        let highest = above.max() ?? 1, middle = rect.minY + rect.height * 0.6
        func x(_ step: Int) -> Double { rect.midX - rect.width / 2 * cos(Double.pi * Double(step) / Double(steps)) }
        var path = Path()
        path.move(to: CGPoint(x: x(0), y: middle))
        for step in 1...steps { path.addLine(to: CGPoint(x: x(step), y: middle - rect.height * 0.6 * above[step] / highest)) }
        for step in stride(from: steps - 1, through: 0, by: -1) {
            path.addLine(to: CGPoint(x: x(step), y: middle + rect.height * 0.4 * below[step]))
        }
        path.closeSubpath()
        return path
    }
}

/// One day's slice of a snowy ridge. Slices meet without a seam and load only when scrolled to.
private struct SnowRidge: View, Animatable {
    let index: Int
    /// The first day that rises; earlier ones are out of sight.
    let first: Int
    let slot: CGFloat
    /// Heights in points, one per day.
    let tops: [Double], lines: [Double]
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    /// Room beside the slice, so blurs and strokes don't end at its edge.
    private static let margin: CGFloat = 16

    var body: some View {
        Canvas { context, size in
            context.translateBy(x: Self.margin, y: 0)
            draw(context, ground: size.height)
        }
        .padding(.horizontal, -Self.margin)
        .clipShape(.rect)
        .frame(width: slot)
        .clipped()
    }

    /// Days rise one after another.
    private func grown(_ heights: [Double], _ day: Int) -> Double {
        let count = Double(tops.count - first), start = Double(max(0, day - first)) / count * 0.5
        let part = min(1, max(0, (progress - start) / 0.5))
        return heights[day] * (day < first ? 1 : 1 - pow(1 - part, 3))
    }

    /// The height at `x` from the left of this slice, rolling gently from day to day.
    private func height(_ heights: [Double], at x: Double) -> Double {
        let position = x / slot - 0.5 + Double(index)
        let day = min(max(Int(position.rounded(.down)), 0), heights.count - 1), next = min(day + 1, heights.count - 1)
        let t = min(1, max(0, position - Double(day)))
        return grown(heights, day) + (grown(heights, next) - grown(heights, day)) * t * t * (3 - 2 * t)
    }

    private func draw(_ context: GraphicsContext, ground: Double) {
        // From the first day to the last, not beyond.
        let left = index == 0 ? slot / 2 : -Self.margin
        let right = index == tops.count - 1 ? slot / 2 : slot + Self.margin
        let xs = Array(stride(from: left, to: right, by: 1.5)) + [right]
        func curve(_ heights: [Double]) -> [CGPoint] { xs.map { CGPoint(x: $0, y: ground - height(heights, at: $0)) } }
        let top = curve(tops)

        if tops.count > 1 {
            var hill = Path()
            hill.addLines([CGPoint(x: left, y: ground)] + top + [CGPoint(x: right, y: ground)])
            hill.closeSubpath()
            context.fill(hill, with: .linearGradient(Gradient(colors: [rgb(200, 221, 245), rgb(160, 195, 236), rgb(118, 163, 220)]),
                                                     startPoint: CGPoint(x: 0, y: ground - (tops.max() ?? 0)), endPoint: CGPoint(x: 0, y: ground)))

            // Fresh snow along the surface, hanging down in lobes and thinning out at both ends.
            let under = xs.enumerated().map { step, x in
                let along = x + Double(index) * slot
                let ends = min(1, (along - slot / 2) / 8, (Double(tops.count) * slot - slot / 2 - along) / 8)
                let depth = 8 + 2.6 * sin(along * 0.33) + 1.6 * sin(along * 0.19 + 2)
                return CGPoint(x: x, y: min(ground, top[step].y + depth * max(0, ends).squareRoot()))
            }
            var fresh = Path()
            fresh.addLines(top + under.reversed())
            fresh.closeSubpath()
            context.drawLayer { layer in
                layer.clip(to: hill)
                var random = SeededRandom(UInt64(index + 3))
                for _ in 0..<50 {
                    let side = random.next(0.6, 1.5), x = random.next(0, slot), y = ground - random.next(0, 200)
                    layer.fill(Path(ellipseIn: CGRect(x: x, y: y, width: side, height: side)), with: .color(.white.opacity(random.next(0.5, 1))))
                }
                layer.addFilter(.blur(radius: 3))
                layer.fill(fresh.offsetBy(dx: 1, dy: 4), with: .color(rgb(45, 85, 150).opacity(0.55)))
            }
            context.fill(fresh, with: .color(rgb(247, 250, 255)))
            context.drawLayer { layer in
                layer.clip(to: fresh)
                layer.addFilter(.blur(radius: 1.5))
                var edge = Path()
                edge.addLines(under)
                layer.stroke(edge, with: .color(rgb(120, 160, 215).opacity(0.7)), lineWidth: 3)
            }

            var line = Path()
            line.addLines(curve(lines))
            context.stroke(line, with: .color(.ice), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }

        let average = CGPoint(x: slot / 2, y: ground - grown(lines, index))
        context.fill(Self.ball(average, 5.5), with: .color(.white))
        context.fill(Self.ball(average, 4), with: .color(.ice))

        let ball = Self.ball(CGPoint(x: slot / 2, y: ground - grown(tops, index)), 6.5)
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: rgb(45, 85, 150).opacity(0.7), radius: 2, y: 1))
            layer.fill(ball, with: .color(.white))
        }
        context.fill(ball, with: .radialGradient(Gradient(colors: [.white, rgb(240, 246, 254), rgb(175, 202, 236)]),
                                                 center: CGPoint(x: slot / 2 - 2, y: ground - grown(tops, index) - 2.5), startRadius: 0, endRadius: 10))
    }

    private static func ball(_ center: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
    }
}

/// A bar lying down, with fresh snow along its top. Fills its width, so it grows when that is animated.
struct SnowTrail: View {
    static let height: CGFloat = 24
    let seed: UInt64
    /// `.snow` or `.babyBlue`
    let color: Color

    var body: some View {
        Canvas { context, size in
            var random = SeededRandom(seed)
            let a = random.next(0, 6.28), b = random.next(0, 6.28), c = random.next(0, 6.28)
            let end = size.width - 3  // the snow hangs over by this much
            let bar = CGRect(x: 0, y: 6, width: end, height: size.height - 6)
            let body = Path(roundedRect: bar, cornerRadii: .init(bottomTrailing: 4, topTrailing: 4))

            // Rolling on top, hanging down in lobes, and rounded off at both ends.
            var above: [CGPoint] = [], below: [CGPoint] = []
            for x in Array(stride(from: 0, to: size.width, by: 1)) + [size.width] {
                let left: Double = min(1.0, Double(x) / 5.0), right: Double = min(1.0, Double(size.width - x) / 8.0)
                let ends: Double = (1 - pow(1 - left, 2)).squareRoot() * (1 - pow(1 - right, 2)).squareRoot()
                let rise: Double = 5.5 + 1.1 * sin(x * 0.07 + a) + 0.7 * sin(x * 0.17 + b)
                let hang: Double = 4.2 + 2.1 * sin(x * 0.31 + c) + 1.2 * sin(x * 0.17 + a)
                above.append(CGPoint(x: x, y: 7.5 - rise * ends))
                below.append(CGPoint(x: x, y: 7.5 + hang * ends))
            }
            var snow = Path()
            snow.addLines(above + below.reversed())
            snow.closeSubpath()

            context.fill(body, with: .linearGradient(
                Gradient(colors: color == .babyBlue ? [rgb(168, 208, 250), rgb(116, 173, 238)] : [rgb(246, 249, 254), rgb(222, 232, 246)]),
                startPoint: CGPoint(x: 0, y: bar.minY), endPoint: CGPoint(x: 0, y: bar.maxY)))
            context.drawLayer { layer in
                layer.clip(to: body)
                for _ in 0..<50 {
                    let side = random.next(0.6, 1.5), x = random.next(0, 340), y = random.next(bar.minY, bar.maxY)
                    layer.fill(Path(ellipseIn: CGRect(x: x, y: y, width: side, height: side)), with: .color(.white.opacity(random.next(0.5, 1))))
                }
                layer.addFilter(.blur(radius: 2.5))
                layer.fill(snow.offsetBy(dx: 1, dy: 3), with: .color(rgb(45, 85, 150).opacity(0.55)))
            }
            context.fill(snow, with: .color(rgb(247, 250, 255)))
            context.drawLayer { layer in
                layer.clip(to: snow)
                layer.addFilter(.blur(radius: 1.5))
                var edge = Path()
                edge.addLines(below)
                layer.stroke(edge, with: .color(rgb(120, 160, 215).opacity(0.7)), lineWidth: 2.5)
            }
        }
        .frame(height: Self.height)
    }
}

/// Snowflakes drifting down. They hang still when Reduce Motion is on.
struct Snowfall: View {
    private struct Flake { let x, start, speed, size, sway, phase, opacity: Double }
    private static let flakes: [Flake] = {
        var random = SeededRandom(5)
        return (0..<46).map { _ in
            let near = random.next(0, 1)  // near ones are larger, brighter and faster
            return Flake(x: random.next(0, 1), start: random.next(0, 1), speed: 14 + 20 * near, size: 1.4 + 2.4 * near,
                         sway: random.next(2, 7), phase: random.next(0, 6.28), opacity: 0.25 + 0.45 * near)
        }
    }()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            Canvas { context, size in
                let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 100_000)
                for flake in Self.flakes {
                    let fall = (flake.start * size.height + time * flake.speed).truncatingRemainder(dividingBy: size.height)
                    let x = flake.x * size.width + flake.sway * sin(time * 0.8 + flake.phase)
                    let edge = min(1, fall / 12, (size.height - fall) / 12)  // no popping in or out
                    context.fill(Path(ellipseIn: CGRect(x: x, y: fall, width: flake.size, height: flake.size)),
                                 with: .color(.white.opacity(flake.opacity * max(0, edge))))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
