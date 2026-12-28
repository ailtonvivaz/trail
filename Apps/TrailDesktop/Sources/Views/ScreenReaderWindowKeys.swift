import AppKit
import SwiftUI
import TrailMirror

/// The screen reader's keys, taken from the whole window of the device, wherever its focus is: nothing has to
/// be clicked first. A dialog over the window keeps the keyboard, and a text field its arrows.
///
/// The shortcuts are the Screen Reader menu's. They are taken here because a menu that was drawn with the
/// reader off keeps its items disabled for as long as the keys keep coming after the reader is on.
struct ScreenReaderWindowKeys: NSViewRepresentable {
    let workspace: DeviceWorkspaceController

    func makeCoordinator() -> Coordinator { Coordinator(workspace: workspace) }

    func makeNSView(context: Context) -> NSView {
        let view = PassiveView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.follow(workspace) }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.detach() }

    private final class PassiveView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        private var workspace: DeviceWorkspaceController
        private var reader: ScreenReaderController { workspace.screenReader }
        private var quickNav = ScreenReaderQuickNav()
        private weak var view: NSView?
        private var monitor: Any?
        private var resignObserver: (any NSObjectProtocol)?

        init(workspace: DeviceWorkspaceController) { self.workspace = workspace }

        func follow(_ workspace: DeviceWorkspaceController) {
            guard workspace !== self.workspace else { return }
            self.workspace = workspace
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

        /// Whether the reader took the key; the ones it leaves go where they would without it.
        private func takes(_ event: NSEvent) -> Bool {
            guard let window = view?.window, event.window == nil || event.window === window,
                  window.attachedSheet == nil
            else {
                quickNav.reset()
                return false
            }
            if takesShortcut(event) { return true }
            guard let arrow = Self.arrow(event) else { return false }
            guard workspace.isReady, reader.isEnabled, !(window.firstResponder is NSText) else {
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
            case let .run(command):
                guard reader.supports(command) else { return false }
                workspace.performScreenReader(command)
                workspace.giveMirrorKeyboard()
            }
            return true
        }

        private func takesShortcut(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, workspace.isReady,
                  let character = event.charactersIgnoringModifiers?.lowercased().first,
                  let shortcut = ScreenReaderShortcut(character: character, modifiers: Self.modifiers(event)),
                  workspace.supportsReaderShortcut(shortcut),
                  shortcut == .toggle || reader.isEnabled || reader.pendingEnabled == true
            else { return false }
            // Keys held down repeat; one press is one command.
            if !event.isARepeat {
                workspace.run(shortcut)
                // A text field of the window keeps what is typed in it.
                if shortcut != .shortcutList, !(view?.window?.firstResponder is NSText) { workspace.giveMirrorKeyboard() }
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
