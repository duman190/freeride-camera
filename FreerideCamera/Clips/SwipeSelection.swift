import SwiftUI
import UIKit

/// Items picked by tapping, or by swiping from one to another as in Photos.
struct SwipeSelection<ID: Hashable>: Equatable {
    private(set) var ids: Set<ID> = []
    private var swipe: Swipe?

    private struct Swipe: Equatable {
        let start: Int
        let before: Set<ID>
        /// A swipe that starts on a picked item unpicks.
        let adds: Bool
    }

    mutating func toggle(_ id: ID) { ids.formSymmetricDifference([id]) }

    mutating func startSwipe(at index: Int, in items: [ID]) {
        guard items.indices.contains(index) else { return }
        swipe = Swipe(start: index, before: ids, adds: !ids.contains(items[index]))
        continueSwipe(to: index, in: items)
    }

    /// Everything from the start to here; going back lets go of what was passed.
    mutating func continueSwipe(to index: Int, in items: [ID]) {
        guard let swipe, items.indices.contains(swipe.start), let last = items.indices.last else { return }
        let end = min(max(index, 0), last)
        let passed = items[min(swipe.start, end)...max(swipe.start, end)]
        ids = swipe.adds ? swipe.before.union(passed) : swipe.before.subtracting(passed)
    }

    mutating func endSwipe() { swipe = nil }
}

/// Reports a finger that was held down first, or that moved sideways if `sideways` is on. Points are in global space.
struct SwipeToSelect: UIGestureRecognizerRepresentable {
    enum Phase { case began, moved, ended }
    let sideways: Bool
    var isEnabled = true
    let action: (Phase, CGPoint) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let speed = pan.velocity(in: pan.view)
            return abs(speed.x) > abs(speed.y)  // up and down is for scrolling
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIGestureRecognizer {
        let recognizer: UIGestureRecognizer
        if sideways {
            let pan = UIPanGestureRecognizer()
            pan.maximumNumberOfTouches = 1
            recognizer = pan
        } else {
            let press = UILongPressGestureRecognizer()
            press.minimumPressDuration = 0.35
            recognizer = press
        }
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIGestureRecognizer, context: Context) {
        if recognizer.isEnabled != isEnabled { recognizer.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIGestureRecognizer, context: Context) {
        let point = context.converter.location(in: .global)
        switch recognizer.state {
        case .began: action(.began, point)
        case .changed: action(.moved, point)
        case .ended, .cancelled, .failed: action(.ended, point)
        default: break
        }
    }
}
