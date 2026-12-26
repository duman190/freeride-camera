import CoreGraphics

/// A zoom button that lands on a lens, or on a sensor's full-resolution crop, so there is no digital upscaling.
struct ZoomOption: Hashable {
    /// What the user reads: 0.5, 1, 2, 5…
    let display: CGFloat
    /// The matching `videoZoomFactor`, where 1 is the widest lens of the camera.
    let factor: CGFloat

    static func text(_ display: CGFloat) -> String {
        let rounded = (display * 10).rounded() / 10
        return rounded == rounded.rounded() ? "\(Int(rounded))" : String(format: "%.1f", rounded)
    }

    /// - Parameters:
    ///   - switchOvers: zoom factors at which the camera moves to its next lens.
    ///   - sensorCrops: zoom factors at which a lens reads the centre of its sensor at full resolution.
    ///   - multiplier: display zoom per unit of zoom factor (0.5 when an ultra-wide lens is present).
    static func options(switchOvers: [CGFloat], sensorCrops: [CGFloat],
                        multiplier: CGFloat, maxFactor: CGFloat) -> [ZoomOption] {
        ([1] + switchOvers + sensorCrops)
            .filter { $0 >= 1 && $0 <= maxFactor }
            .sorted()
            .reduce(into: []) { result, factor in
                // A crop within 10% of a real lens is the same button.
                if let last = result.last, factor / last.factor < 1.1 { return }
                result.append(ZoomOption(display: factor * multiplier, factor: factor))
            }
    }

    /// The button to highlight at `factor`: the longest one already reached.
    static func active(in options: [ZoomOption], at factor: CGFloat) -> ZoomOption? {
        options.last { $0.factor <= factor * 1.01 } ?? options.first
    }
}
