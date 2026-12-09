import AppKit
import SwiftUI

/// The seam between the main window's SwiftUI `Window` scene and the AppKit side of the app (Dock
/// reopen, menu bar, links, the Window menu): it holds the scene's `openWindow` and the window's
/// `NSWindow`, both captured from inside the scene by `MainWindowHost`.
@MainActor
final class MainWindowBridge {
    static let shared = MainWindowBridge()

    private(set) weak var window: NSWindow?
    private var openWindow: (() -> Void)?
    /// The Dock rule to run once the window it asked for exists (`.regular` first, or it opens behind).
    private var pendingPresence: AppPresenceController?
    /// A capture opened from Finder came up alone: the scene's launch window is closed at once.
    private var closesOnLaunch = false
    private var placedAtLaunch = false

    /// Whether the main window is on screen (or in the Dock, minimized).
    var isShown: Bool {
        guard let window else { return false }
        return window.isVisible || window.isMiniaturized
    }

    /// The main window in front, opening it first when it is closed.
    func show(presence: AppPresenceController? = nil) {
        if let window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            if let presence {
                presence.bringForward(window)
            } else {
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        guard let openWindow else {
            DesktopLog.application.debug("Main window asked to open before its scene host is ready")
            return
        }
        // Asked for now (the onboarding's hand-off, the Dock, a link): a launch close still pending
        // (the scene never brought its launch window up) must not take this window.
        if closesOnLaunch {
            closesOnLaunch = false
            DesktopLog.application.debug("Main window opened on request: the pending launch close is dropped")
        }
        pendingPresence = presence
        openWindow()
        deliverPendingPresence(attempt: 0)
    }

    /// `attach` only runs when a window moves into a new view hierarchy; if SwiftUI brings the
    /// closed scene's window back as it was, nothing would run the Dock rule. So it is also tried
    /// once the window is visible, a few times (the scene shows it a runloop or two later), and
    /// dropped after that so a stale request never fires on a later, unrelated window.
    private func deliverPendingPresence(attempt: Int) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let presence = self.pendingPresence else { return }
                if let window = self.window, window.isVisible {
                    self.pendingPresence = nil
                    presence.bringForward(window)
                    // A scene window brought back as it was never runs `attach` again.
                    self.placeAtLaunch()
                } else if attempt < 10 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        MainActor.assumeIsolated { self?.deliverPendingPresence(attempt: attempt + 1) }
                    }
                } else {
                    self.pendingPresence = nil
                }
            }
        }
    }

    /// The scene opens its window at launch; a launch that only presents a capture closes it again
    /// (now, or as soon as it exists). `placesNextWindow`: the launch's display flags go to the next
    /// main window instead (the one the onboarding's hand-off opens).
    func keepClosedAtLaunch(placesNextWindow: Bool = false) {
        // The launch window itself is never one to place on a display.
        placedAtLaunch = !placesNextWindow
        if let window {
            window.close()
        } else {
            closesOnLaunch = true
        }
    }

    func install(openWindow: @escaping () -> Void) {
        self.openWindow = openWindow
    }

    fileprivate func attach(_ window: NSWindow) {
        self.window = window
        if closesOnLaunch {
            closesOnLaunch = false
            DispatchQueue.main.async { window.close() }
            return
        }
        if let presence = pendingPresence {
            pendingPresence = nil
            presence.bringForward(window)
        }
        placeAtLaunch()
    }

    /// `-TrailOpenOnDisplay "<name>"` / `-TrailOpenOnExternalDisplay YES`, once, for the window the
    /// launch opens. After Stage Manager has placed the window, or it would move it back.
    private func placeAtLaunch() {
        guard !placedAtLaunch else { return }
        placedAtLaunch = true
        DesktopWindowPlacement.applyLaunchFlags { [weak self] in self?.window }
    }
}

/// Lives in the main window's content: hands the bridge the scene's `openWindow` and the `NSWindow`
/// it is shown in (every time a window comes up, since a closed scene window is a new one).
struct MainWindowHost: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WindowCapture()
            .onAppear {
                MainWindowBridge.shared.install { openWindow(id: MainWindowScene.id) }
            }
    }

    private struct WindowCapture: NSViewRepresentable {
        final class CaptureView: NSView {
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window else { return }
                MainActor.assumeIsolated { MainWindowBridge.shared.attach(window) }
            }
        }

        func makeNSView(context: Context) -> CaptureView { CaptureView() }
        func updateNSView(_ nsView: CaptureView, context: Context) {}
    }
}

enum MainWindowScene {
    static let id = "main"
}
