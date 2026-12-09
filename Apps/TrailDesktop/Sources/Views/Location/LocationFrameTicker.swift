import AppKit
import MapKit
import SwiftUI

/// Calls `onFrame` once per frame of the display the view is on, while `active`, and `onInput` when the person
/// puts a hand on the map (it sits behind the map, with the map's frame; the events still reach the map).
struct LocationFrameTicker: NSViewRepresentable {
    enum Input { case pressed, released, gesture }

    let active: Bool
    let onFrame: (CFTimeInterval) -> Void
    let onInput: (Input) -> Void

    func makeNSView(context: Context) -> TickerView { TickerView() }

    func updateNSView(_ view: TickerView, context: Context) {
        view.onFrame = onFrame
        view.onInput = onInput
        view.active = active
    }

    static func dismantleNSView(_ view: TickerView, coordinator: ()) { view.stop() }

    final class TickerView: NSView {
        var onFrame: ((CFTimeInterval) -> Void)?
        var onInput: ((Input) -> Void)?
        var active = false { didSet { link?.isPaused = !active } }
        private var link: CADisplayLink?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            // The view's own link follows the display the window is on (and its refresh rate).
            let link = displayLink(target: self, selector: #selector(step(_:)))
            link.isPaused = !active
            link.add(to: .main, forMode: .common)
            self.link = link
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp, .scrollWheel, .magnify, .smartMagnify, .rotate]
            ) { [weak self] event in
                self?.saw(event)
                return event
            }
        }

        func stop() {
            link?.invalidate()
            link = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func saw(_ event: NSEvent) {
            guard active else { return }
            // A release counts wherever it lands: the drag may have left the map.
            if event.type == .leftMouseUp { onInput?(.released); return }
            guard event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)),
                  onMap(event.locationInWindow) else { return }
            onInput?(event.type == .leftMouseDown ? .pressed : .gesture)
        }

        /// The point hits the map itself, not a control floating on it (our zoom buttons move the camera themselves).
        private func onMap(_ point: CGPoint) -> Bool {
            var view = window?.contentView?.hitTest(point)
            while let current = view {
                if current is MKMapView { return true }
                view = current.superview
            }
            return false
        }

        @objc private func step(_ link: CADisplayLink) { onFrame?(link.timestamp) }
    }
}
