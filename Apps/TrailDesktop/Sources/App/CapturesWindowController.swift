import AppKit
import SwiftUI

/// Window › Captures: one shared AppKit window for every device's screenshots (the main window's
/// Gallery item opens it too, as "Open in New Window").
@MainActor
final class CapturesWindowController {
    private let state: DesktopAppState
    private var window: NSWindow?

    init(state: DesktopAppState) {
        self.state = state
        state.captures.presentWindow = { [weak self] in self?.show() }
    }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: CapturesView(state: state))
            host.sceneBridgingOptions = [.toolbars, .title]
            let window = NSWindow(contentViewController: host)
            // The title bridge only updates the title after the first change; set it so the window never opens untitled.
            window.title = String(localized: "captures.title")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.setContentSize(NSSize(width: 1_100, height: 720))
            // Grid (820, its toolbar fits even with long filter names) + detail column (280).
            window.contentMinSize = NSSize(width: 1_100, height: 440)
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("CapturesWindow")
            if !window.setFrameUsingName("CapturesWindow") { window.center() }
            self.window = window
            // Closed, the window goes with its views: reopened, its view state (the frame
            // choice) starts fresh. Its place on screen is kept by the autosave name.
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.window = nil }
            }
        }
        window?.makeKeyAndOrderFront(nil)
    }
}
