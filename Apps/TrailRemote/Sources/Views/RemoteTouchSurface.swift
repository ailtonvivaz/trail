import SwiftUI
import TrailMedia
import TrailMirror
import UIKit

/// One finger of a `MultiTouchSurface` frame.
struct SurfaceContact: Equatable {
    enum Phase {
        case began
        case moved
        case ended
        case cancelled
    }

    /// Free slot 0…`MultiTouchSurface.maximumFingers - 1`, stable while the finger is down.
    let id: UInt8
    let phase: Phase
    /// In the surface's own space.
    let location: CGPoint
}

/// A UIKit surface that takes every finger on it (up to five; a sixth is ignored) and reports one
/// frame per touch event with all the fingers down: the ones the event moved, lifted or began, and
/// the rest as `moved`. Each finger keeps the lowest free id from landing to lifting. A SwiftUI
/// gesture is not used: a parent's recognizer could cancel the touches this surface hands out.
struct MultiTouchSurface: UIViewRepresentable {
    static let maximumFingers = 5

    /// Where off this surface a finger may land and still be its own, in window space; nil for
    /// the whole window (Full Screen).
    var reachArea: () -> CGRect? = { nil }
    /// A finger landed (the keyboard focus follows the touch).
    var onTouchDown: () -> Void = {}
    let onFrame: ([SurfaceContact]) -> Void

    func makeUIView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        view.reachArea = reachArea
        view.onTouchDown = onTouchDown
        view.onFrame = onFrame
        return view
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        view.reachArea = reachArea
        view.onTouchDown = onTouchDown
        view.onFrame = onFrame
    }

    final class SurfaceView: UIView {
        var reachArea: () -> CGRect? = { nil }
        var onTouchDown: () -> Void = {}
        var onFrame: ([SurfaceContact]) -> Void = { _ in }
        private var touches: [UInt8: UITouch] = [:]
        private var ids: [ObjectIdentifier: UInt8] = [:]

        /// The fingers here are the device's: iOS's own three-finger copy, paste and undo stay off
        /// (UIKit has no SwiftUI counterpart; this is the responder the fingers land on).
        override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

        /// The navigation whose swipe back is held off while this surface is on screen.
        private weak var heldNavigation: UINavigationController?

        /// A swipe right on the mirror is the device's, never this app's Back: iOS's edge and content
        /// swipes that pop the navigation stay off while a mirror surface is on screen.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            installFrameReach()
            if window == nil {
                if let heldNavigation { SwipeBackHold.release(heldNavigation) }
                heldNavigation = nil
            } else if heldNavigation == nil, let navigation = Self.navigationController(from: self) {
                SwipeBackHold.hold(navigation)
                heldNavigation = navigation
            }
        }

        private var frameReach: FrameReachObserver?

        /// The mirror around the screen (the frame, the canvas) is outside this view, so a finger
        /// that lands there never hit-tests here: a window-level observer hands it over. A swipe in
        /// from the edge starts there; the router touches the device only once it crosses in.
        private func installFrameReach() {
            if let frameReach, frameReach.view !== window {
                frameReach.view?.removeGestureRecognizer(frameReach)
                self.frameReach = nil
            }
            guard let window, frameReach == nil else { return }
            let observer = FrameReachObserver(surface: self)
            window.addGestureRecognizer(observer)
            frameReach = observer
        }

        /// Whether a finger that landed off this view is this surface's: inside `reachArea`, and
        /// this surface is the one on top at the nearest point of the screen (Full Screen covers
        /// the canvas's surface, which then leaves the finger alone). A pill or button over the
        /// mirror still gets its tap; only a drag from it into the screen reaches the device.
        fileprivate func adopts(_ touch: UITouch) -> Bool {
            let location = touch.location(in: self)
            guard let window, !bounds.contains(location),
                  bounds.width > 2, bounds.height > 2, !(touch.view is UIControl)
            else { return false }
            if let area = reachArea(), !area.contains(touch.location(in: window)) { return false }
            let nearest = CGPoint(
                x: min(max(location.x, bounds.minX + 1), bounds.maxX - 1),
                y: min(max(location.y, bounds.minY + 1), bounds.maxY - 1)
            )
            guard let hit = window.hitTest(convert(nearest, to: window), with: nil) else { return false }
            return hit.isDescendant(of: self)
        }

        private static func navigationController(from view: UIView) -> UINavigationController? {
            var responder: UIResponder? = view
            while let current = responder {
                if let navigation = current as? UINavigationController { return navigation }
                if let controller = current as? UIViewController, let navigation = controller.navigationController {
                    return navigation
                }
                responder = current.next
            }
            return nil
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            var landed = false
            for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
                guard let id = (0 ..< UInt8(MultiTouchSurface.maximumFingers)).first(where: { self.touches[$0] == nil })
                else { continue }
                self.touches[id] = touch
                ids[ObjectIdentifier(touch)] = id
                landed = true
            }
            if landed { onTouchDown() }
            report(touches)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { report(touches) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { report(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { report(touches) }

        private func report(_ changed: Set<UITouch>) {
            var contacts: [SurfaceContact] = []
            var inEvent = Set<UInt8>()
            var finished: [UITouch] = []
            for touch in changed {
                guard let id = ids[ObjectIdentifier(touch)] else { continue }
                inEvent.insert(id)
                let phase: SurfaceContact.Phase
                switch touch.phase {
                case .began: phase = .began
                case .ended: phase = .ended
                case .cancelled: phase = .cancelled
                default: phase = .moved
                }
                if phase == .ended || phase == .cancelled { finished.append(touch) }
                contacts.append(SurfaceContact(id: id, phase: phase, location: touch.location(in: self)))
            }
            for (id, touch) in touches where !inEvent.contains(id) {
                contacts.append(SurfaceContact(id: id, phase: .moved, location: touch.location(in: self)))
            }
            for touch in finished {
                if let id = ids.removeValue(forKey: ObjectIdentifier(touch)) { touches[id] = nil }
            }
            guard !contacts.isEmpty else { return }
            onFrame(contacts.sorted { $0.id < $1.id })
        }
    }
}

/// Watches every finger in the window, never taking one, and hands a `SurfaceView` the fingers
/// that land on the frame around its screen (`SurfaceView.adopts`). It never recognizes: other
/// gestures and the views under the finger see the touch as before.
private final class FrameReachObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var surface: MultiTouchSurface.SurfaceView?
    private var adopted = Set<ObjectIdentifier>()

    init(surface: MultiTouchSurface.SurfaceView) {
        self.surface = surface
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let surface else {
            state = .failed
            return
        }
        var taken = Set<UITouch>()
        for touch in touches {
            if surface.adopts(touch) {
                adopted.insert(ObjectIdentifier(touch))
                taken.insert(touch)
            } else {
                ignore(touch, for: event)
            }
        }
        if !taken.isEmpty { surface.touchesBegan(taken, with: event) }
        failIfIdle()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        let mine = own(touches)
        if !mine.isEmpty { surface?.touchesMoved(mine, with: event) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let mine = own(touches)
        mine.forEach { adopted.remove(ObjectIdentifier($0)) }
        if !mine.isEmpty { surface?.touchesEnded(mine, with: event) }
        failIfIdle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        let mine = own(touches)
        mine.forEach { adopted.remove(ObjectIdentifier($0)) }
        if !mine.isEmpty { surface?.touchesCancelled(mine, with: event) }
        failIfIdle()
    }

    override func reset() {
        super.reset()
        adopted.removeAll()
    }

    private func own(_ touches: Set<UITouch>) -> Set<UITouch> {
        touches.filter { adopted.contains(ObjectIdentifier($0)) }
    }

    /// Nothing of this surface's is down: stop watching this sequence of touches.
    private func failIfIdle() {
        if adopted.isEmpty { state = .failed }
    }
}

/// The touch drawn under each finger on the mirror: one `TouchTrail` per finger id, the drawing the
/// Desktop and the exports use (a finger's look is the same with one or five down).
struct RemoteTouchTrails: Equatable {
    private var trails: [UInt8: TouchTrail] = [:]

    var isEmpty: Bool { trails.isEmpty }

    /// When the last finger lifted: changes whenever a lift needs a new fade-out timer.
    var lastLift: TimeInterval? { trails.values.compactMap(\.liftTime).max() }

    mutating func began(_ id: UInt8, at point: CGPoint, time: TimeInterval) {
        var trail = TouchTrail()
        trail.began(at: point, time: time)
        trails[id] = trail
    }

    mutating func moved(_ id: UInt8, to point: CGPoint, time: TimeInterval) {
        trails[id]?.moved(to: point, time: time)
    }

    mutating func ended(_ id: UInt8, at point: CGPoint, time: TimeInterval) {
        trails[id]?.ended(at: point, time: time)
    }

    mutating func remove(_ id: UInt8) { trails[id] = nil }
    mutating func clear() { trails.removeAll() }

    /// Drops the lifted trails that have faded.
    mutating func removeFaded(at time: TimeInterval) {
        trails = trails.filter { _, trail in
            guard let lift = trail.liftTime else { return true }
            return time - lift < TouchTrail.tailSeconds
        }
    }

    fileprivate func visible(at time: TimeInterval) -> [TouchTrail] {
        trails.values.filter { $0.isVisible(at: time) }
    }
}

/// Draws `RemoteTouchTrails` over a screen; `place` maps an upright normalized device point to this
/// view's space. It redraws only while something shows; once the lifts have faded the trails are
/// cleared, which stops the timeline.
struct RemoteTouchTrailsView: View {
    @Binding var trails: RemoteTouchTrails
    let place: (CGPoint) -> CGPoint

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: trails.isEmpty)) { timeline in
            Canvas { context, _ in
                let time = timeline.date.timeIntervalSinceReferenceDate
                for trail in trails.visible(at: time) {
                    context.withCGContext { cg in
                        trail.draw(
                            in: cg,
                            at: time,
                            color: UIColor.tintColor.cgColor,
                            reduceMotion: reduceMotion,
                            place: place
                        )
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: trails.lastLift) { await clearOnceFaded() }
    }

    private func clearOnceFaded() async {
        guard let lift = trails.lastLift else { return }
        let remaining = lift + TouchTrail.tailSeconds - MirrorTouchClock.now
        do {
            try await Task.sleep(for: .seconds(max(0, remaining)))
        } catch {
            // A newer lift replaced this timer; it clears what has faded itself.
            return
        }
        trails.removeFaded(at: MirrorTouchClock.now)
    }
}

/// Counts the mirror surfaces holding a navigation's swipe back off, so one leaving (the canvas while
/// Full Screen covers it) never turns it back on under another.
@MainActor
enum SwipeBackHold {
    private static var holds: [ObjectIdentifier: Int] = [:]

    static func hold(_ navigation: UINavigationController) {
        let key = ObjectIdentifier(navigation)
        holds[key, default: 0] += 1
        set(navigation, enabled: false)
    }

    static func release(_ navigation: UINavigationController) {
        let key = ObjectIdentifier(navigation)
        let remaining = (holds[key] ?? 1) - 1
        holds[key] = remaining > 0 ? remaining : nil
        if remaining <= 0 { set(navigation, enabled: true) }
    }

    private static func set(_ navigation: UINavigationController, enabled: Bool) {
        navigation.interactivePopGestureRecognizer?.isEnabled = enabled
        navigation.interactiveContentPopGestureRecognizer?.isEnabled = enabled
    }
}
