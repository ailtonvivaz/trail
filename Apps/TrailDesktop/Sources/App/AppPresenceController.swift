import AppKit

/// "In the Dock only while a window is open": with no content window left Trail is an accessory
/// app (no Dock icon, no ⌘Tab) and lives in its menu bar item; any window opening brings the Dock
/// icon back. Every window the menu bar opens goes through `bringForward` or `showWithoutActivating`.
@MainActor
final class AppPresenceController {
    private var observers: [NSObjectProtocol] = []

    func start() {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification,
                     // A window hidden without closing (`orderOut`) changes occlusion.
                     NSWindow.didChangeOcclusionStateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let closing = note.name == NSWindow.willCloseNotification ? note.object as? NSWindow : nil
                MainActor.assumeIsolated { self?.sync(closing: closing) }
            })
        }
    }

    /// A window to work in: key AND main before Trail activates. Activation without
    /// `.activateAllWindows` raises the key and the main window, so a window that is only key
    /// comes up with the main window behind it. `.regular` first, or the window opens behind the
    /// app in front. (Stage Manager still raises the app's whole set; that grouping is the system's.)
    func bringForward(_ window: NSWindow) {
        setPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        window.makeMain()
        NSRunningApplication.current.activate(options: [])
    }

    /// A device's own window from the menu bar: above the other apps, where it opens, without
    /// activating Trail. Activating would let Stage Manager bring the main window up and take the
    /// focus to it, on another display if that is where it lives; a click focuses it.
    func showWithoutActivating(_ window: NSWindow) {
        setPolicy(.regular)
        window.orderFrontRegardless()
    }

    private func sync(closing: NSWindow?) {
        let windows = NSApp.windows.map { window in
            AppPresencePolicy.Window(
                isClosing: window === closing,
                canBecomeMain: window.canBecomeMain,
                isVisible: window.isVisible,
                isMiniaturized: window.isMiniaturized
            )
        }
        setPolicy(AppPresencePolicy.policy(for: windows))
    }

    private func setPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        DesktopLog.runtime.debug("Activation policy \(policy == .regular ? "regular" : "accessory", privacy: .private)")
        NSApp.setActivationPolicy(policy)
    }
}

/// The Dock rule, apart from AppKit so it is testable.
enum AppPresencePolicy {
    struct Window {
        let isClosing: Bool
        let canBecomeMain: Bool
        let isVisible: Bool
        let isMiniaturized: Bool
    }

    /// `.regular` while a content window is open (a minimized one sits in the Dock too); status
    /// item windows, menus and panels cannot become main and do not count.
    static func policy(for windows: [Window]) -> NSApplication.ActivationPolicy {
        let open = windows.contains { !$0.isClosing && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
        return open ? .regular : .accessory
    }
}
