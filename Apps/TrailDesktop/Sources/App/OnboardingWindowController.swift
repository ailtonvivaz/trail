import AppKit
import SwiftUI

/// The first-launch window: 720x600, titled and closable, a transparent title bar over the content
/// (a welcome window), no toolbar. An AppKit `NSWindow` as Settings is (`canBecomeMain`), so
/// `AppPresenceController` keeps the Dock icon while it is open.
/// The last page's button closing it is the hand-off (`onFinish`); the red button before that ends Trail
/// (`onQuit`, `OnboardingController.closeEndsApp`).
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let size = NSSize(width: 720, height: 600)

    private let controller: OnboardingController
    private let state: DesktopAppState

    init(controller: OnboardingController, state: DesktopAppState) {
        self.controller = controller
        self.state = state
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.title = String(localized: "onboarding.window_title")
        window.contentView = Self.host(controller: controller, state: state)
        // AppKit makes a titled window's frame the content plus the title bar, `.fullSizeContentView`
        // or not, and the views then run under the bar: asking for 600 gave a 632 pt window with an
        // empty band under the footer. Ask for the 600 pt window less the bar it measured.
        let bar = window.frame.height - Self.size.height
        let content = NSSize(width: Self.size.width, height: Self.size.height - bar)
        window.setContentSize(content)
        window.contentMinSize = content
        window.contentMaxSize = content
        super.init(window: window)
        window.delegate = self
        controller.close = { [weak window] in window?.close() }
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// A hosting view that never sizes the window: a hosting controller added the title bar's
    /// safe area to the 600 pt content (a 632 pt window with an empty band under the footer).
    private static func host(controller: OnboardingController, state: DesktopAppState) -> NSView {
        let host = NSHostingView(rootView: OnboardingRootView(controller: controller, state: state))
        host.sizingOptions = []
        return host
    }

    /// In front through the Dock rule, on the main window's display (or the one the launch flags name).
    func show(presence: AppPresenceController) {
        guard let window else { return }
        let wasVisible = window.isVisible
        controller.windowIsOpen = true
        // The Agents page reads the settings controller, which follows the agents' files and the
        // command link while someone owns it (the Settings window may be closed).
        state.settings.activate(owner: .onboarding)
        if !(window.contentView is NSHostingView<OnboardingRootView>) {
            window.contentView = Self.host(controller: controller, state: state)
        }
        if !wasVisible, !window.isMiniaturized { DesktopWindowPlacement.placeSecondary(window) }
        presence.bringForward(window)
    }

    func windowWillClose(_ notification: Notification) {
        state.settings.deactivate(owner: .onboarding)
        controller.windowWillClose()
        // The closed window is kept, its views are not: the intro's marquee would go on drawing (and
        // spending the main thread) behind a window nobody sees. `show` builds them again.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let window = self?.window, !window.isVisible else { return }
                window.contentView = NSView()
            }
        }
    }
}
