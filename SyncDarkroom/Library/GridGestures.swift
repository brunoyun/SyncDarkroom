import SwiftUI
import UIKit

/// Adds a long-press-then-drag recognizer to the enclosing UIScrollView. Place it as the
/// background of the grid: reported locations are in this view's (the grid's) coordinates.
///
/// A UIKit recognizer is needed because SwiftUI drag gestures inside a ScrollView stop it
/// from scrolling. A long press only begins once the finger has been still for a moment,
/// so normal swipes keep scrolling.
struct LongPressDragProbe: UIViewRepresentable {
    var onBegan: (CGPoint) -> Void
    var onChanged: (CGPoint) -> Void
    var onEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        context.coordinator.onBegan = onBegan
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.probe = view
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
            if let scrollView = ancestor as? UIScrollView { coordinator?.attach(to: scrollView) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onBegan: ((CGPoint) -> Void)?
        var onChanged: ((CGPoint) -> Void)?
        var onEnded: (() -> Void)?
        weak var probe: UIView?
        private weak var scrollView: UIScrollView?
        private var recognizer: UILongPressGestureRecognizer?
        private var displayLink: CADisplayLink?
        private var lastTick: CFTimeInterval = 0

        func attach(to scrollView: UIScrollView) {
            guard self.scrollView !== scrollView else { return }
            detach()
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handle(_:)))
            recognizer.minimumPressDuration = 0.35
            recognizer.allowableMovement = 12
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
            self.scrollView = scrollView
            self.recognizer = recognizer
        }

        func detach() {
            stopAutoScroll()
            if let recognizer { scrollView?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            scrollView = nil
        }

        @objc private func handle(_ recognizer: UILongPressGestureRecognizer) {
            guard let probe else { return }
            let location = recognizer.location(in: probe)
            switch recognizer.state {
            case .began:
                // Only when the press lands on the photo grid.
                guard probe.bounds.contains(location) else {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                    return
                }
                scrollView?.panGestureRecognizer.isEnabled = false
                onBegan?(location)
                startAutoScroll()
            case .changed:
                onChanged?(location)
            case .ended, .cancelled, .failed:
                stopAutoScroll()
                scrollView?.panGestureRecognizer.isEnabled = true
                onEnded?()
            default:
                break
            }
        }

        // MARK: Auto-scroll

        /// While the finger rests near the top or bottom edge, scroll smoothly: slowly at the
        /// start of the edge zone, faster the closer the finger gets to the edge.
        private func startAutoScroll() {
            guard displayLink == nil else { return }
            lastTick = 0
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopAutoScroll() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let scrollView, let recognizer, let probe else { return }
            let dt = lastTick == 0 ? 1.0 / 60 : min(0.05, link.timestamp - lastTick)
            lastTick = link.timestamp
            // Finger position within the visible part of the scroll view.
            let y = recognizer.location(in: scrollView).y - scrollView.contentOffset.y
            let insets = scrollView.adjustedContentInset
            let top = insets.top, bottom = scrollView.bounds.height - insets.bottom
            let zone: CGFloat = 90
            var direction: CGFloat = 0
            var depth: CGFloat = 0
            if y > bottom - zone {
                direction = 1
                depth = min(1, (y - (bottom - zone)) / zone)
            } else if y < top + zone {
                direction = -1
                depth = min(1, ((top + zone) - y) / zone)
            }
            guard direction != 0 else { return }
            // 40 pt/s at the start of the zone (about a row every 6 s), up to 600 pt/s at the edge.
            let speed = 40 + 560 * depth * depth
            let minY = -insets.top
            let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
            let newY = min(maxY, max(minY, scrollView.contentOffset.y + direction * speed * dt))
            guard abs(newY - scrollView.contentOffset.y) > 0.01 else { return }
            scrollView.contentOffset.y = newY
            // The content moved under a resting finger: report the new spot.
            onChanged?(recognizer.location(in: probe))
        }

        // Let the long press coexist with buttons (photo taps) underneath.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(other is UIPanGestureRecognizer)
        }
    }
}
