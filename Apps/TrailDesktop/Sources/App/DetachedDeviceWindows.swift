import AppKit
import Observation
import SwiftUI
import TrailAppUI

/// One window per detached device (`DesktopAppState.detachDevice`): the device's canvas without
/// the app pill, sidebar or inspector. Uses a native unified title bar (`window.title`,
/// `window.subtitle`, traffic lights) paired with an `NSTitlebarAccessoryViewController(.right)`
/// so trailing controls fold cleanly into `⋯` without AppKit's `»` overflow chevron, and opens
/// fitted to the device's ideal shape while allowing free resize down to a compact minimum.
@MainActor
final class DetachedDeviceWindows: NSObject, NSWindowDelegate {
    private let state: DesktopAppState
    private let focusMainWindow: () -> Void
    private var windows: [String: NSWindow] = [:]
    private var minimums: [String: DetachedWindowMinimum] = [:]
    private var accessories: [String: DetachedTitlebarAccessory] = [:]
    /// The shape each window was last fitted to: an observation that fires for a write of the
    /// same value (an agent acting rewrites the workspace's state) must not undo the owner's resize.
    private var shapes: [String: WindowShape] = [:]

    /// The title bar's height over the content (`fullSizeContentView`).
    static let titlebarHeight: CGFloat = 52
    /// Minimum width for traffic lights and trailing controls.
    private static let toolbarMinimumWidth: CGFloat = 210
    /// The controls row: pill height plus the detached spacing above and margin under it.
    private static var controlsHeight: CGFloat {
        38 + DeviceCanvasView.detachedControlsSpacing + DeviceCanvasView.detachedBottomMargin
    }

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
                minimum: minimum
            )
            .environment(state.captures)
        )
        // The hosting controller owns the window's minimum: it comes from the view's min frame.
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        // Empty unified toolbar keeps the 52 pt titlebar height and native title/subtitle while
        // trailing controls live in `DetachedTitlebarAccessory` so AppKit never collapses `⋯` into `»`.
        window.toolbar = NSToolbar(identifier: "DetachedDevice")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = workspace.device.name
        window.subtitle = workspace.device.runtimeDisplayName ?? ""
        window.tabbingMode = .disallowed

        let accessory = DetachedTitlebarAccessory(
            state: state,
            deviceID: deviceID,
            window: window,
            focusMainWindow: focusMainWindow
        )
        window.addTitlebarAccessoryViewController(accessory)
        accessories[deviceID] = accessory

        let autosave = "DetachedDevice \(deviceID)"
        fit(window, workspace: workspace, minimum: minimum, turning: false)
        window.setFrameAutosaveName(autosave)
        if !window.setFrameUsingName(autosave) {
            if let area = (NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame {
                let size = window.frame.size
                window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
            } else {
                window.center()
            }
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
        accessories[deviceID] = nil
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
        accessories[deviceID] = nil
        // Closing the window is going back: the device returns to the main window.
        state.attachDevice(deviceID)
    }

    /// Opens fitted to the device's ideal shape, then allows free resize down to the compact
    /// minimum (no `contentAspectRatio` lock, matching foldables and macOS window tiling).
    private func fit(
        _ window: NSWindow,
        workspace: DeviceWorkspaceController,
        minimum: DetachedWindowMinimum,
        turning: Bool,
        resizesWindow: Bool = true
    ) {
        let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let compactRow: CGFloat = workspace.device.platform == .android ? 200 : 170
        let minWidth = max(compactRow + DeviceCanvasView.margin * 2, Self.toolbarMinimumWidth)
        window.contentResizeIncrements = NSSize(width: 1, height: 1)

        if workspace.isFoldable {
            minimum.size = CGSize(width: max(minWidth, 260), height: 420)
            if !turning, resizesWindow {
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
            width: max(shell.width, 300) + DeviceCanvasView.margin * 2,
            height: shell.height + Self.controlsHeight + Self.titlebarHeight
        )
        let minHeight: CGFloat = workspace.screenShowsWide ? 260 : 380
        minimum.size = CGSize(width: minWidth, height: minHeight)
        guard resizesWindow else { return }

        let scale = visibleHeight * 0.8 / max(base.width, base.height)
        let size = NSSize(
            width: max(base.width * scale, minWidth),
            height: max(base.height * scale, minHeight)
        )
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

    /// The window follows the device's shape and title metadata across turns, shell resolutions,
    /// and daemon restarts.
    private func observeShape(of deviceID: String, window: NSWindow) {
        let shape = withObservationTracking {
            let workspace = state.detachedWorkspaces[deviceID]
            return WindowShape(
                wide: workspace?.screenShowsWide ?? false,
                frame: workspace?.deviceFrame.frame?.frameSize,
                foldable: workspace?.isFoldable ?? false,
                name: workspace?.device.name ?? "",
                subtitle: workspace?.device.runtimeDisplayName ?? ""
            )
        } onChange: { [weak self, weak window] in
            Task { @MainActor in
                guard let self, let window, self.windows[deviceID] === window,
                      let workspace = self.state.detachedWorkspaces[deviceID],
                      let minimum = self.minimums[deviceID]
                else { return }
                window.title = workspace.device.name
                window.subtitle = workspace.device.runtimeDisplayName ?? ""
                let previous = self.shapes[deviceID]
                self.observeShape(of: deviceID, window: window)
                guard let current = self.shapes[deviceID], current != previous else { return }
                // Only a turn or a fold changes the window's size; a new shell or a rename only
                // refreshes the minimum, so a window the owner made smaller stays as they left it.
                let reshapes = previous.map { $0.wide != current.wide || $0.foldable != current.foldable } ?? true
                self.fit(window, workspace: workspace, minimum: minimum, turning: true, resizesWindow: reshapes)
            }
        }
        shapes[deviceID] = shape
    }

    private struct WindowShape: Equatable {
        let wide: Bool
        let frame: CGSize?
        let foldable: Bool
        let name: String
        let subtitle: String
    }
}

/// Official AppKit `.right` titlebar accessory for detached device windows: keeps native
/// `window.title`, `window.subtitle`, and traffic lights while showing `[ pip.exit | ⋯ ]` when
/// wide (`>= 270 pt`), folding "Return to Main Window" into `⋯` when narrow (`245–269 pt`), and
/// hiding the truncated title (`< 245 pt`) while surfacing the device header inside `⋯`.
@MainActor
private final class DetachedTitlebarAccessory: NSTitlebarAccessoryViewController {
    @Observable
    final class Model {
        var compact = false
        var titleHidden = false
    }

    private let model = Model()
    private var resizeObserver: (any NSObjectProtocol)?

    init(
        state: DesktopAppState,
        deviceID: String,
        window: NSWindow,
        focusMainWindow: @escaping () -> Void
    ) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        let reattach: @MainActor () -> Void = {
            state.attachAndSelectDevice(deviceID)
            focusMainWindow()
        }
        let hosting = NSHostingView(
            rootView: DetachedTitlebarControls(
                state: state,
                deviceID: deviceID,
                model: model,
                onReattach: reattach
            )
        )
        view = hosting
        updateLayout(for: window, force: true)
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.updateLayout(for: window, force: false)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    isolated deinit {
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
        }
    }

    private func updateLayout(for window: NSWindow, force: Bool) {
        let width = window.frame.width
        let shouldCompact = width < 270
        let shouldHideTitle = width < 245
        if force || model.titleHidden != shouldHideTitle {
            model.titleHidden = shouldHideTitle
            window.titleVisibility = shouldHideTitle ? .hidden : .visible
        }
        guard force || model.compact != shouldCompact else { return }
        model.compact = shouldCompact
        let slotWidth: CGFloat = shouldCompact ? 54 : 92
        view.setFrameSize(NSSize(width: slotWidth, height: max(view.frame.height, DetachedDeviceWindows.titlebarHeight)))
    }
}

private struct DetachedTitlebarControls: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let model: DetachedTitlebarAccessory.Model
    let onReattach: @MainActor () -> Void
    @Namespace private var glass

    /// Return to Main Window moves into the `⋯` menu when the window is too narrow to show its button.
    private var foldedReattach: (() -> Void)? {
        guard model.compact else { return nil }
        return { onReattach() }
    }

    var body: some View {
        if let workspace = state.detachedWorkspaces[deviceID] {
            let headerTitle: String? = if model.titleHidden {
                if let runtime = workspace.device.runtimeDisplayName, !runtime.isEmpty {
                    "\(workspace.device.name) · \(runtime)"
                } else {
                    workspace.device.name
                }
            } else {
                nil
            }
            GlassEffectContainer(spacing: 8) {
                ControlPill(glass: ("detachedToolbar", glass)) {
                    if !model.compact {
                        Button("window.attach", systemImage: "pip.exit", action: onReattach)
                            .help(Text("window.attach_help"))
                    }
                    DeviceActionsMenu(
                        workspace: workspace,
                        headerTitle: headerTitle,
                        onReattach: foldedReattach
                    )
                }
            }
            .fixedSize()
            .animation(.smooth(duration: 0.2), value: model.compact)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
    }
}

/// The detached window's minimum size, set by `DetachedDeviceWindows` and applied by the view.
@MainActor
@Observable
final class DetachedWindowMinimum {
    var size: CGSize?
}

/// The detached device's canvas. Reads the workspace from the state so a new daemon boot's
/// workspace replaces the old one in place.
struct DetachedDeviceView: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let minimum: DetachedWindowMinimum

    var body: some View {
        Group {
            if let workspace = state.detachedWorkspaces[deviceID] {
                DetachedDeviceCanvas(workspace: workspace, state: state)
                    .id(ObjectIdentifier(workspace))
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
            .disabled(workspace?.acceptsInput != true || workspace?.presence.isControlledByAgent == true)
        }
    }
}

/// The device menu (⋯): shake, buttons, restart, shut down, in the main window's toolbar
/// (`DeviceDetailToolbar`) and in a detached window's. Only the main window's offers Stop Using.
struct DeviceActionsMenu: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// Shown at the top of the menu when a mini detached window hides its title bar label.
    var headerTitle: String? = nil
    /// Provided when a narrow detached window folds Return to Main Window into this menu.
    var onReattach: (() -> Void)? = nil
    /// Stop Using a physical device (it is used, not powered by Trail); nil leaves the item out.
    var onStopUsing: (() -> Void)? = nil

    var body: some View {
        Menu("input.more", systemImage: "ellipsis") {
            if let headerTitle {
                Section(headerTitle) {
                    if let onReattach {
                        Button("window.attach", systemImage: "pip.exit", action: onReattach)
                    }
                }
            } else if let onReattach {
                Button("window.attach", systemImage: "pip.exit", action: onReattach)
                Divider()
            }
            Button("input.shake", systemImage: "iphone.radiowaves.left.and.right", action: workspace.shake)
                .disabled(!workspace.acceptsInput || workspace.presence.isControlledByAgent)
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
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .help(Text("input.more_help"))
    }
}
