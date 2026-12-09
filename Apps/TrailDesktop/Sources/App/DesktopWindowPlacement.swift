import AppKit

/// Where a window opens when the launch asks for a display: `-TrailOpenOnDisplay "<name>"` or
/// `-TrailOpenOnExternalDisplay YES` (passed by script/build_and_run.sh), and where a secondary window
/// opens (on the main window's display). One rule for the main window, Settings and the onboarding.
@MainActor
enum DesktopWindowPlacement {
    /// Once the window is on screen (Stage Manager places it first, or it would move it back).
    /// `window` is read when the delay ends, so a window that is gone by then is left alone.
    static func applyLaunchFlags(window: @escaping @MainActor () -> NSWindow?) {
        let defaults = UserDefaults.standard
        if let name = defaults.string(forKey: "TrailOpenOnDisplay"), !name.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated { window().map { moveToDisplay(named: name, window: $0) } }
            }
        } else if defaults.bool(forKey: "TrailOpenOnExternalDisplay") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated { window().map { moveToExternalDisplay(window: $0) } }
            }
        }
    }

    /// A secondary window (Settings, the onboarding) that is not on screen yet opens on the main
    /// window's display; with no main window on screen, on the display the launch flags name. Called
    /// right before the window is shown: it is centered there first (no jump), and moved again once
    /// Stage Manager has placed it, in case it put it elsewhere.
    static func placeSecondary(_ window: NSWindow) {
        guard let main = MainWindowBridge.shared.window, main.isVisible, !main.isMiniaturized,
              let screen = main.screen
        else {
            applyLaunchFlags { [weak window] in window }
            return
        }
        // Already there (where the person left it last time): stays where it is.
        guard !screen.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)) else { return }
        window.setFrame(centered(window.frame.size, on: screen), display: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak window] in
            MainActor.assumeIsolated {
                // Closed, or the person moved on to another window: left as it is.
                guard let window, window.isVisible, window.isKeyWindow else { return }
                move(window, to: screen)
            }
        }
    }

    /// Moves the window onto the largest external display, keeping its size, when one is connected.
    /// Virtual displays made for agents are left out: they are not the screen the person
    /// looks at.
    static func moveToExternalDisplay(window: NSWindow) {
        let external = NSScreen.screens.filter { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) == 0 && !screen.localizedName.hasPrefix("Ghostpane")
        }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        if let external { move(window, to: external) }
    }

    /// Moves the window onto the display with this name (`-TrailOpenOnDisplay "Ghostpane 1"`: an
    /// agent testing the app on its own virtual display).
    static func moveToDisplay(named name: String, window: NSWindow) {
        guard let screen = NSScreen.screens.first(where: { $0.localizedName == name }) else {
            DesktopLog.application.info("Display to open on is absent name=\(name, privacy: .private)")
            return
        }
        move(window, to: screen)
    }

    private static func move(_ window: NSWindow, to screen: NSScreen) {
        guard window.screen != screen else { return }
        window.setFrame(centered(window.frame.size, on: screen), display: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// A frame of this size (at most the screen's visible area) centered on the screen.
    private static func centered(_ size: NSSize, on screen: NSScreen) -> NSRect {
        let area = screen.visibleFrame
        let fitted = NSSize(width: min(size.width, area.width), height: min(size.height, area.height))
        return NSRect(
            origin: NSPoint(x: area.midX - fitted.width / 2, y: area.midY - fitted.height / 2),
            size: fitted
        )
    }
}
