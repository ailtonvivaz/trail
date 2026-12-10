import AppKit

/// "In the Dock only while a window is open": with no content window left Trail is an accessory
/// app (no Dock icon, no ⌘Tab) and lives in its menu bar item; any window opening brings the Dock
/// icon back. Every window the menu bar opens goes through `bringForward` or `showWithoutActivating`.
@MainActor
final class AppPresenceController {
    private var observers: [NSObjectProtocol] = []
    /// The accessory switch waiting out `AppPresencePolicy.accessoryGrace`; any later sync or
    /// window brought forward replaces or cancels it.
    private var pendingAccessory: DispatchWorkItem?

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
        switch AppPresencePolicy.step(current: NSApp.activationPolicy(), wanted: wantedPolicy(closing: closing)) {
        case .keep:
            cancelPendingAccessory()
        case .applyNow(let policy):
            setPolicy(policy)
        case .confirmAfterGrace:
            scheduleAccessory()
        }
    }

    /// Leaves the Dock only if no content window came back in the meantime: the closing window is
    /// gone by then, so the windows are read again without it. One wait, from the first close: the
    /// notifications of windows that do not count (the menu bar item's, menus) never restart it.
    private func scheduleAccessory() {
        guard pendingAccessory == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingAccessory = nil
                if self.wantedPolicy(closing: nil) == .accessory { self.setPolicy(.accessory) }
            }
        }
        pendingAccessory = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AppPresencePolicy.accessoryGrace, execute: work)
    }

    private func wantedPolicy(closing: NSWindow?) -> NSApplication.ActivationPolicy {
        let windows = NSApp.windows.map { window in
            AppPresencePolicy.Window(
                isClosing: window === closing,
                canBecomeMain: window.canBecomeMain,
                isVisible: window.isVisible,
                isMiniaturized: window.isMiniaturized
            )
        }
        return AppPresencePolicy.policy(for: windows, appIsHidden: NSApp.isHidden)
    }

    private func cancelPendingAccessory() {
        pendingAccessory?.cancel()
        pendingAccessory = nil
    }

    private func setPolicy(_ policy: NSApplication.ActivationPolicy) {
        cancelPendingAccessory()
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

    /// How long the last content window must stay closed before the Dock icon goes. A window that
    /// closes and another that opens right after (a window replaced, reopened from the menu bar)
    /// would otherwise remove the icon and add it back mid-animation, and the Dock can keep that
    /// icon collapsed to zero width while Trail is `.regular` again.
    static let accessoryGrace: TimeInterval = 1

    /// What `sync` does with the policy `policy(for:)` wants: the Dock icon comes back at once, it
    /// leaves only after `accessoryGrace` with no content window back.
    enum Step: Equatable {
        case keep
        case applyNow(NSApplication.ActivationPolicy)
        case confirmAfterGrace
    }

    static func step(current: NSApplication.ActivationPolicy, wanted: NSApplication.ActivationPolicy) -> Step {
        if wanted == current { return .keep }
        return wanted == .accessory ? .confirmAfterGrace : .applyNow(wanted)
    }

    /// `.regular` while a content window is open (a minimized one sits in the Dock too); status
    /// item windows, menus and panels cannot become main and do not count. A hidden app (⌘H) keeps
    /// its Dock icon: its windows are not visible, but the Dock is where they come back from.
    static func policy(for windows: [Window], appIsHidden: Bool = false) -> NSApplication.ActivationPolicy {
        if appIsHidden { return .regular }
        let open = windows.contains { !$0.isClosing && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
        return open ? .regular : .accessory
    }
}
