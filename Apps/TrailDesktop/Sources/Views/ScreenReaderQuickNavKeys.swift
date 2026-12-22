import AppKit
import SwiftUI
import TrailMirror

/// Quick Nav's arrows, taken from the whole window of the device, wherever its focus is: nothing has to be
/// clicked first. A text field keeps its arrows, and a dialog over the window keeps the keyboard.
struct ScreenReaderQuickNavKeys: NSViewRepresentable {
    let reader: ScreenReaderController

    func makeCoordinator() -> Coordinator { Coordinator(reader: reader) }

    func makeNSView(context: Context) -> NSView {
        let view = PassiveView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.follow(reader) }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.detach() }

    private final class PassiveView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        private var reader: ScreenReaderController
        private var quickNav = ScreenReaderQuickNav()
        private weak var view: NSView?
        private var monitor: Any?
        private var resignObserver: (any NSObjectProtocol)?

        init(reader: ScreenReaderController) { self.reader = reader }

        func follow(_ reader: ScreenReaderController) {
            guard reader !== self.reader else { return }
            self.reader = reader
            quickNav.reset()
        }

        func attach(to view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                MainActor.assumeIsolated { self?.takes(event) ?? false } ? nil : event
            }
            // The releases of the keys held now go to whoever takes the keyboard.
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.quickNav.reset() }
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            resignObserver = nil
        }

        /// Whether Quick Nav took the key; the ones it leaves go where they would without it.
        private func takes(_ event: NSEvent) -> Bool {
            guard reader.isEnabled, let arrow = Self.arrow(event) else { return false }
            guard let window = view?.window, event.window == nil || event.window === window,
                  window.attachedSheet == nil, !(window.firstResponder is NSText)
            else {
                quickNav.reset()
                return false
            }
            let outcome = event.type == .keyUp
                ? quickNav.released(arrow, isOn: reader.isQuickNavOn)
                : quickNav.pressed(arrow, modifiers: Self.modifiers(event), isOn: reader.isQuickNavOn)
            switch outcome {
            case .passThrough: return false
            case .taken: break
            case .toggle: reader.setQuickNav(!reader.isQuickNavOn)
            case let .run(command): reader.perform(command)
            }
            return true
        }

        private static func arrow(_ event: NSEvent) -> ScreenReaderArrow? {
            switch event.specialKey {
            case .upArrow: .up
            case .downArrow: .down
            case .leftArrow: .left
            case .rightArrow: .right
            default: nil
            }
        }

        private static func modifiers(_ event: NSEvent) -> EventModifiers {
            let pairs: [(NSEvent.ModifierFlags, EventModifiers)] = [
                (.command, .command), (.control, .control), (.option, .option), (.shift, .shift),
            ]
            return pairs.reduce(into: []) { if event.modifierFlags.contains($1.0) { $0.insert($1.1) } }
        }
    }
}
