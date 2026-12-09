import AppKit
import Observation
import SwiftUI

/// One window per detached device (`DesktopAppState.detachDevice`): the device's canvas as the main
/// window shows it, without the app pill, the sidebar or the inspector, which stays in the main
/// window and follows the selected device. Title and system in the title bar, one toolbar capsule
/// (back to the main window, the device menu), as Device Hub. A phone's window keeps the device's
/// shape; a foldable changes shape with every pose, so its window opens about square.
@MainActor
final class DetachedDeviceWindows: NSObject, NSWindowDelegate {
    private let state: DesktopAppState
    private let focusMainWindow: () -> Void
    private var windows: [String: NSWindow] = [:]
    private var minimums: [String: DetachedWindowMinimum] = [:]

    /// The title bar's height over the content (`fullSizeContentView`).
    static let titlebarHeight: CGFloat = 52
    /// Traffic lights, the title and subtitle, the toolbar capsule.
    private static let toolbarMinimumWidth: CGFloat = 300
    /// The controls row: pill height plus the detached spacing above and margin under it.
    private static var controlsHeight: CGFloat {
        38 + DeviceCanvasView.detachedControlsSpacing + DeviceCanvasView.detachedBottomMargin
    }
    /// A foldable's window, never smaller: the poses row and the 3D model fit.
    private static let foldableMinimum = NSSize(width: 480, height: 640)

    init(state: DesktopAppState, focusMainWindow: @escaping () -> Void) {
        self.state = state
        self.focusMainWindow = focusMainWindow
        super.init()
        state.showDetachedWindow = { [weak self] in self?.show($0) }
        state.closeDetachedWindow = { [weak self] in self?.close($0) }
    }

    func show(_ deviceID: String) {
        if let window = windows[deviceID] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let workspace = state.detachedWorkspaces[deviceID] else { return }
        let minimum = DetachedWindowMinimum()
        minimums[deviceID] = minimum
        let host = NSHostingController(
            rootView: DetachedDeviceView(
                state: state,
                deviceID: deviceID,
                minimum: minimum,
                focusMainWindow: focusMainWindow
            )
            .environment(state.captures)
        )
        // The hosting controller owns the window's minimum: it comes from the view's min frame.
        host.sizingOptions = [.minSize]
        host.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = workspace.device.name
        window.tabbingMode = .disallowed
        let autosave = "DetachedDevice \(deviceID)"
        fit(window, workspace: workspace, minimum: minimum, turning: false)
        window.setFrameAutosaveName(autosave)
        if !window.setFrameUsingName(autosave) {
            window.center()
        }
        windows[deviceID] = window
        observeShape(of: deviceID, window: window)
        window.makeKeyAndOrderFront(nil)
    }

    /// The device's own window, when it has one.
    func window(for deviceID: String) -> NSWindow? {
        windows[deviceID]
    }

    func close(_ deviceID: String) {
        guard let window = windows.removeValue(forKey: deviceID) else { return }
        minimums[deviceID] = nil
        window.close()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let deviceID = windows.first(where: { $0.value === window })?.key else { return }
        state.focusedDetachedDeviceID = deviceID
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let deviceID = windows.first(where: { $0.value === window })?.key,
              state.focusedDetachedDeviceID == deviceID else { return }
        state.focusedDetachedDeviceID = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let deviceID = windows.first(where: { $0.value === window })?.key
        else { return }
        windows[deviceID] = nil
        minimums[deviceID] = nil
        // Closing the window is going back: the device returns to the main window.
        state.attachDevice(deviceID)
    }

    /// A phone locks resize to its canvas' shape (shell plus controls row and title bar) and
    /// swaps it, keeping its scale, on a turn. The shell is the device's own when known.
    private func fit(
        _ window: NSWindow,
        workspace: DeviceWorkspaceController,
        minimum: DetachedWindowMinimum,
        turning: Bool
    ) {
        let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        if workspace.isFoldable {
            window.resizeIncrements = NSSize(width: 1, height: 1)
            minimum.size = Self.foldableMinimum
            if !turning {
                // The box every pose fits in, so a pose never resizes the window.
                let side = visibleHeight * 0.72
                window.setContentSize(NSSize(width: side, height: side))
            }
            return
        }
        let frameSize = workspace.deviceFrame.frame?.frameSize ?? CGSize(width: 300, height: 640)
        let upright = frameSize.width / max(frameSize.height, 1)
        let long: CGFloat = 640
        let shell = workspace.screenShowsWide
            ? NSSize(width: long, height: long * upright)
            : NSSize(width: long * upright, height: long)
        let base = NSSize(
            width: shell.width + DeviceCanvasView.margin * 2,
            height: shell.height + Self.controlsHeight + Self.titlebarHeight
        )
        let previous = window.contentAspectRatio
        let current = window.contentRect(forFrameRect: window.frame).size
        let scale = turning && previous.height > 0
            ? max(current.width, current.height) / max(previous.width, previous.height)
            : visibleHeight * 0.8 / max(base.width, base.height)
        window.contentAspectRatio = base
        let minimumScale = max(Self.minimumRowWidth(workspace) / base.width, 0.45)
        minimum.size = CGSize(width: base.width * minimumScale, height: base.height * minimumScale)
        let size = NSSize(width: base.width * scale, height: base.height * scale)
        guard turning else {
            window.setContentSize(size)
            return
        }
        let old = window.frame
        let content = NSRect(
            x: old.midX - size.width / 2,
            y: old.maxY - size.height,
            width: size.width,
            height: size.height
        )
        window.setFrame(window.frameRect(forContentRect: content), display: true, animate: true)
    }

    /// Never narrower than the controls row (the pills never clip) nor the title bar's items.
    private static func minimumRowWidth(_ workspace: DeviceWorkspaceController) -> CGFloat {
        let pills: CGFloat = workspace.device.platform == .android ? 260 : 230
        return max(pills + DeviceCanvasView.margin * 2, toolbarMinimumWidth)
    }

    /// The window follows the device's shape: a turn, its shell resolving, the workspace replaced
    /// by a new daemon boot.
    private func observeShape(of deviceID: String, window: NSWindow) {
        let shape = withObservationTracking {
            let workspace = state.detachedWorkspaces[deviceID]
            return WindowShape(
                wide: workspace?.screenShowsWide ?? false,
                frame: workspace?.deviceFrame.frame?.frameSize,
                foldable: workspace?.isFoldable ?? false
            )
        } onChange: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window, self.windows[deviceID] === window,
                      let workspace = self.state.detachedWorkspaces[deviceID],
                      let minimum = self.minimums[deviceID]
                else { return }
                self.fit(window, workspace: workspace, minimum: minimum, turning: true)
                self.observeShape(of: deviceID, window: window)
            }
        }
        _ = shape
    }

    private struct WindowShape: Equatable {
        let wide: Bool
        let frame: CGSize?
        let foldable: Bool
    }
}

/// The detached window's minimum size, set by `DetachedDeviceWindows` and applied by the view.
@MainActor
@Observable
final class DetachedWindowMinimum {
    var size: CGSize?
}

/// The detached device's canvas and its toolbar. Reads the workspace from the state, so a new
/// daemon boot's workspace replaces the old one in place.
struct DetachedDeviceView: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let minimum: DetachedWindowMinimum
    let focusMainWindow: () -> Void

    var body: some View {
        Group {
            if let workspace = state.detachedWorkspaces[deviceID] {
                DetachedDeviceCanvas(workspace: workspace, state: state)
                    .id(ObjectIdentifier(workspace))
                    .navigationSubtitle(workspace.device.runtimeDisplayName ?? "")
                    .toolbar {
                        ToolbarSpacer(.flexible)
                        ToolbarItemGroup(placement: .primaryAction) {
                            Button("window.attach", systemImage: "pip.exit") {
                                state.attachAndSelectDevice(deviceID)
                                focusMainWindow()
                            }
                            .help(Text("window.attach_help"))
                            DeviceActionsMenu(workspace: workspace)
                        }
                    }
            } else {
                Color(nsColor: .underPageBackgroundColor)
            }
        }
        // The window adds the title bar's inset on top of the view's minimum.
        .frame(
            minWidth: minimum.size?.width,
            minHeight: minimum.size.map { $0.height - DetachedDeviceWindows.titlebarHeight }
        )
    }
}

/// The canvas plus the dialogs and alerts the main window's detail carries for its device.
private struct DetachedDeviceCanvas: View {
    @Bindable var workspace: DeviceWorkspaceController
    let state: DesktopAppState

    var body: some View {
        WorkspaceDetailView(workspace: workspace, state: state, detached: true)
    }
}

/// The device's hardware buttons, one press each, as Device Hub's Device › Sound. The same in
/// the ⋯ menus and in the menu bar's Device menu.
struct DeviceButtonsMenu: View {
    let workspace: DeviceWorkspaceController?

    var body: some View {
        let buttons = workspace?.hardwareButtons ?? []
        if !buttons.isEmpty {
            Menu("device.buttons", systemImage: "button.horizontal.top.press") {
                ForEach(buttons, id: \.self) { button in
                    Button(button.localizedTitle, systemImage: button.systemImage) {
                        workspace?.pressHardwareButton(button)
                    }
                }
            }
            .disabled(workspace?.acceptsInput != true)
        }
    }
}

/// The device menu (⋯): shake, buttons, restart, shut down, in the main window's toolbar
/// (`DeviceDetailToolbar`) and in a detached window's. Only the main window's offers Stop Using.
struct DeviceActionsMenu: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// Stop Using a physical device (it is used, not powered by Trail); nil leaves the item out.
    var onStopUsing: (() -> Void)?

    var body: some View {
        Menu("input.more", systemImage: "ellipsis") {
            Button("input.shake", systemImage: "iphone.radiowaves.left.and.right", action: workspace.shake)
                .disabled(!workspace.acceptsInput)
            DeviceButtonsMenu(workspace: workspace)
            Divider()
            Button("workspace.show_device", systemImage: "arrow.up.forward.app",
                   action: workspace.showDevice)
                .disabled(!workspace.canShowDevice)
            Button("command.restart_device", systemImage: "arrow.clockwise",
                   action: workspace.requestDeviceRestartConfirmation)
                .disabled(!workspace.canRestartDevice)
            Button("command.shutdown_device", systemImage: "power",
                   action: workspace.requestDeviceStopConfirmation)
                .disabled(!workspace.canStopDevice)
            // A physical device is not powered by Trail: it is used, and Stop Using closes it.
            if let onStopUsing, workspace.device.isPhysical {
                Button("command.stop_using", systemImage: "stop.fill", action: onStopUsing)
                    .disabled(!workspace.device.canStopUsing)
            }
        }
        .menuIndicator(.hidden)
        .help(Text("input.more_help"))
    }
}
