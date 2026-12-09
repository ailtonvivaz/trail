import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import TrailLogging

/// Five fingers held still for about a second anywhere on the window: Full Screen's way in (on the
/// mirror) and out. "Still" is each finger within `slop` of where it came down. It watches the
/// window's touches without taking or delaying them, so the fingers keep going to the device until
/// it fires; the caller then cancels the device's touch (`RemoteDeviceWorkspace
/// .cancelPointerForGesture`). Not a system gesture: three and four fingers moving are
/// VoiceOver's and TalkBack's, five pinching is the iPad's Home.
struct FiveFingerHold: UIViewRepresentable {
    static let fingers = 5
    /// How far a finger may drift from where it came down (points). A hand held "still" on glass drifts
    /// more than one finger does: 10 pt missed every hold (17 pt seen).
    static let slop: CGFloat = 30
    static let duration = Duration.seconds(1)

    let enabled: Bool
    let action: () -> Void

    func makeCoordinator() -> Recognizer { Recognizer() }

    func makeUIView(context: Context) -> WindowAttachView {
        let view = WindowAttachView()
        view.isUserInteractionEnabled = false
        context.coordinator.action = action
        context.coordinator.isEnabled = enabled
        view.recognizer = context.coordinator
        return view
    }

    func updateUIView(_ view: WindowAttachView, context: Context) {
        context.coordinator.action = action
        context.coordinator.isEnabled = enabled
    }

    static func dismantleUIView(_ view: WindowAttachView, coordinator: Recognizer) {
        view.detach()
    }

    /// Never recognizes: it only watches, and fails once the last finger lifts so UIKit resets it.
    @MainActor
    final class Recognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var action: () -> Void = {}
        private static let log = TrailLogger(.app, "mirror.five-finger-hold")
        private var starts: [ObjectIdentifier: CGPoint] = [:]
        /// A finger drifted too far: no hold until every finger lifts.
        private var drifted = false
        private var fired = false
        private var timer: Task<Void, Never>?

        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            for touch in touches { starts[ObjectIdentifier(touch)] = touch.location(in: nil) }
            evaluate()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            for touch in touches {
                guard let start = starts[ObjectIdentifier(touch)] else { continue }
                let now = touch.location(in: nil)
                let distance = hypot(now.x - start.x, now.y - start.y)
                if !drifted, distance > FiveFingerHold.slop {
                    drifted = true
                    Self.log.debug("Five-finger hold given up: a finger drifted distance=\(Int(distance), privacy: .public) fingers=\(self.starts.count, privacy: .public)")
                }
            }
            evaluate()
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches) }

        override func reset() {
            super.reset()
            timer?.cancel()
            timer = nil
            starts.removeAll()
            drifted = false
            fired = false
        }

        private func lifted(_ touches: Set<UITouch>) {
            for touch in touches { starts[ObjectIdentifier(touch)] = nil }
            evaluate()
            if starts.isEmpty { state = .failed }
        }

        /// Starts the clock when exactly five fingers are down and still; any change stops it.
        private func evaluate() {
            let holding = starts.count == FiveFingerHold.fingers && !drifted && !fired
            guard holding else {
                timer?.cancel()
                timer = nil
                return
            }
            guard timer == nil else { return }
            timer = Task { [weak self] in
                do {
                    try await Task.sleep(for: FiveFingerHold.duration)
                } catch {
                    // A finger moved, lifted or came: the hold starts over.
                    return
                }
                self?.fire()
            }
        }

        private func fire() {
            timer = nil
            guard starts.count == FiveFingerHold.fingers, !drifted, !fired else { return }
            fired = true
            action()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }

    /// Adds the recognizer to its window once it has one.
    final class WindowAttachView: UIView {
        var recognizer: UIGestureRecognizer?
        private weak var attachedWindow: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window, let recognizer else { return }
            window.addGestureRecognizer(recognizer)
            attachedWindow = window
        }

        func detach() {
            if let recognizer { attachedWindow?.removeGestureRecognizer(recognizer) }
            attachedWindow = nil
        }
    }
}

extension View {
    /// Runs `action` when five fingers are held still for about a second, while `enabled`.
    func fiveFingerHold(enabled: Bool = true, perform action: @escaping () -> Void) -> some View {
        background { FiveFingerHold(enabled: enabled, action: action) }
    }
}
