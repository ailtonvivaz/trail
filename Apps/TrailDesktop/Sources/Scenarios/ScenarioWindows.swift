import AppKit
import SwiftUI
import TrailClient

/// A window per Scenario: a `.trail` file opened from Finder, the Open panel or a drop on a device, or
/// the Run another client started, opened from the device that runs it. Running one hides its window for
/// the device's, where the pill follows it; the pill and the closing notice bring it back as it was.
@MainActor
final class ScenarioWindows {
    private struct Entry {
        let window: NSWindow
        let controller: ScenarioController
    }

    private let state: DesktopAppState
    private let deviceWindows: DetachedDeviceWindows
    private var entries: [ObjectIdentifier: Entry] = [:]

    init(state: DesktopAppState, deviceWindows: DetachedDeviceWindows) {
        self.state = state
        self.deviceWindows = deviceWindows
    }

    static func isScenario(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "trail"
    }

    /// Brings the file's window forward, opening it once. It never runs by itself. `deviceID`: the
    /// device it was dropped on.
    func open(_ url: URL, deviceID: String? = nil) {
        let url = url.standardizedFileURL
        if let entry = entries.values.first(where: { $0.controller.url == url }) {
            if let deviceID { entry.controller.choose(deviceID) }
            entry.window.makeKeyAndOrderFront(nil)
            return
        }
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
        present(ScenarioController(url: url, state: state, deviceID: deviceID))
    }

    /// The window of a Run: its file's when that is open, else one with only the Run.
    func open(_ run: TrailScenarioRun) {
        if let entry = entries.values.first(where: { $0.controller.shows(run) }) {
            entry.controller.adopt(run)
            entry.window.makeKeyAndOrderFront(nil)
            return
        }
        present(ScenarioController(run: run, state: state))
    }

    /// Brings the window with this device's screen forward. False with none open: the Scenario's window
    /// is then the only place to follow the Run.
    private func showDevice(_ deviceID: String) -> Bool {
        if let window = deviceWindows.window(for: deviceID), window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return true
        }
        guard MainWindowBridge.shared.isShown else { return false }
        if state.selectedDeviceID != deviceID { state.selectDevice(deviceID) }
        MainWindowBridge.shared.show()
        return true
    }

    private func present(_ controller: ScenarioController) {
        let window = NSWindow()
        let host = NSHostingController(rootView: ScenarioView(controller: controller) { [weak window] title in
            window?.title = title
        })
        // No toolbar: an empty one makes the title bar taller.
        host.sceneBridgingOptions = []
        // The window keeps the size it opens at; the view only sets how small it may get. Without
        // `.minSize` a drag of the edge ignores `contentMinSize` (it only holds for code and AX).
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.contentMinSize = NSSize(width: 420, height: 440)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 520, height: 700))
        let key = ObjectIdentifier(window)
        entries[key] = Entry(window: window, controller: controller)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.entries.removeValue(forKey: key)?.controller.close()
            }
        }
        controller.started = { [weak self, weak window] deviceID in
            guard let self, let window, showDevice(deviceID) else { return }
            window.orderOut(nil)
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
    }
}
