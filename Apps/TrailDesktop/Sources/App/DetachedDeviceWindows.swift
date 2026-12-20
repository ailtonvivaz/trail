import AppKit
import Observation
import SwiftUI
import TrailAppUI

/// One window per detached device (`DesktopAppState.detachDevice`): the device's canvas without
/// the app pill, sidebar or inspector. It is dressed by the person's choice (`DetachedWindowStyle`,
/// `DetachedWindowBehavior`): the window's own bar or a glass capsule over the device, always shown
/// or only while the pointer is near. The window's own bar is a unified title bar paired with an
/// `NSTitlebarAccessoryViewController(.right)` so trailing controls fold cleanly into `⋯` without
/// AppKit's `»` overflow chevron. It opens fitted to the device's ideal shape and resizes freely
/// down to a compact minimum.
@MainActor
final class DetachedDeviceWindows: NSObject, NSWindowDelegate {
    private let state: DesktopAppState
    private let focusMainWindow: () -> Void
    private var windows: [String: NSWindow] = [:]
    private var minimums: [String: DetachedWindowMinimum] = [:]
    private var accessories: [String: DetachedTitlebarAccessory] = [:]
    private var chromes: [String: DetachedChromeModel] = [:]
    private var autoHides: [String: DetachedChromeAutoHide] = [:]
    /// The shape each window was last fitted to: an observation that fires for a write of the
    /// same value (an agent acting rewrites the workspace's state) must not undo the owner's resize.
    private var shapes: [String: WindowShape] = [:]

    /// The title bar's height over the content (`fullSizeContentView`).
    static let titlebarHeight: CGFloat = 52
    /// Minimum width for the title and trailing controls.
    private static let toolbarMinimumWidth: CGFloat = 200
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
        let chrome = DetachedChromeModel()
        chromes[deviceID] = chrome
        let focusMainWindow = focusMainWindow
        let state = state
        let host = NSHostingController(
            rootView: DetachedDeviceView(
                state: state,
                deviceID: deviceID,
                minimum: minimum,
                chrome: chrome,
                onReattach: {
                    state.attachAndSelectDevice(deviceID)
                    focusMainWindow()
                }
            )
            .environment(state.captures)
        )
        // The hosting controller owns the window's minimum: it comes from the view's min frame.
        host.sizingOptions = [.minSize]
        let window = DetachedDeviceWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        // Empty unified toolbar keeps the 52 pt title bar while trailing controls live in
        // `DetachedTitlebarAccessory` so AppKit never collapses `⋯` into `»`. The capsule style
        // drops it (`DetachedChromeAutoHide`).
        window.toolbar = NSToolbar(identifier: "DetachedDevice")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = workspace.device.name
        window.subtitle = workspace.device.runtimeDisplayName ?? ""
        window.tabbingMode = .disallowed

        let accessory = DetachedTitlebarAccessory(
            state: state,
            deviceID: deviceID,
            chrome: chrome,
            window: window,
            focusMainWindow: focusMainWindow
        )
        window.addTitlebarAccessoryViewController(accessory)
        accessories[deviceID] = accessory
        autoHides[deviceID] = DetachedChromeAutoHide(window: window, model: chrome, accessoryView: accessory.view)

        let autosave = "DetachedDevice \(deviceID)"
        fit(window, workspace: workspace, minimum: minimum, chrome: chrome, turning: false)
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
        observeStyle(of: deviceID, window: window, chrome: chrome)
        window.makeKeyAndOrderFront(nil)
    }

    /// The device's own window, when it has one.
    func window(for deviceID: String) -> NSWindow? {
        windows[deviceID]
    }

    func close(_ deviceID: String) {
        guard let window = windows.removeValue(forKey: deviceID) else { return }
        release(deviceID)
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
        release(deviceID)
        // Closing the window is going back: the device returns to the main window.
        state.attachDevice(deviceID)
    }

    /// The shape of the foldable's screen in its current pose (width over height): what the mirror
    /// last reported, or the pose's usual shape before it has.
    private static func foldAspect(of workspace: DeviceWorkspaceController) -> CGFloat {
        if let geometry = workspace.geometry, geometry.pixelWidth > 0, geometry.pixelHeight > 0 {
            return CGFloat(geometry.pixelWidth) / CGFloat(geometry.pixelHeight)
        }
        return workspace.screenShowsWide ? 1.4 : 0.7
    }

    /// The canvas keeps room for the buttons' icons only beside a 2D shell that has buttons.
    private static func sideMargin(for workspace: DeviceWorkspaceController) -> CGFloat {
        !workspace.isFoldable && workspace.drawnShape.map { $0.buttonRoom > 0 } == true
            ? DeviceCanvasLayout.buttonIconMargin : DeviceCanvasView.margin
    }

    /// Another style changes what is around the device (the title bar, or the capsule over it), so the
    /// window refits the device, keeping its top and left.
    private func observeStyle(of deviceID: String, window: NSWindow, chrome: DetachedChromeModel) {
        withObservationTracking {
            _ = chrome.preferences.style
        } onChange: { [weak self, weak window, weak chrome] in
            Task { @MainActor in
                guard let self, let window, let chrome, self.windows[deviceID] === window else { return }
                self.observeStyle(of: deviceID, window: window, chrome: chrome)
                self.refitHeight(window, deviceID: deviceID, chrome: chrome)
            }
        }
    }

    private func refitHeight(_ window: NSWindow, deviceID: String, chrome: DetachedChromeModel) {
        guard let workspace = state.detachedWorkspaces[deviceID], !workspace.isFoldable,
              let drawn = workspace.drawnShape else { return }
        let shell = DeviceDrawnShell(aspect: drawn.aspect, buttonRoom: drawn.buttonRoom)
        let old = window.frame
        let content = window.contentRect(forFrameRect: old)
        let side = Self.sideMargin(for: workspace)
        let chromeHeight = Self.controlsHeight + chrome.topChrome
        let minimum = minimums[deviceID]?.size ?? .zero
        var size = content.size
        if chrome.usesCapsule {
            // The capsule has no window around the device: the window follows the device's ratio, so it
            // keeps its height and takes the width the device has in it.
            size.width = max(shell.fittedWidth(forHeight: content.height - chromeHeight) + side * 2, minimum.width)
        }
        size.height = max(chromeHeight + shell.fittedHeight(forWidth: size.width - side * 2), minimum.height)
        if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
            size.width = min(size.width, area.width)
            size.height = min(size.height, area.height)
        }
        let target = NSRect(x: content.minX, y: old.maxY - size.height, width: size.width, height: size.height)
        window.setFrame(window.frameRect(forContentRect: target), display: true, animate: true)
    }

    private func release(_ deviceID: String) {
        minimums[deviceID] = nil
        accessories[deviceID] = nil
        chromes[deviceID] = nil
        autoHides.removeValue(forKey: deviceID)?.stop()
    }

    /// Opens fitted to the device's ideal shape, then allows free resize down to the compact
    /// minimum (no `contentAspectRatio` lock, matching foldables and macOS window tiling).
    private func fit(
        _ window: NSWindow,
        workspace: DeviceWorkspaceController,
        minimum: DetachedWindowMinimum,
        chrome: DetachedChromeModel,
        turning: Bool,
        resizesWindow: Bool = true
    ) {
        let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let compactRow: CGFloat = workspace.device.platform == .android ? 200 : 170
        let sideMargin = Self.sideMargin(for: workspace)
        let minWidth = max(compactRow + sideMargin * 2, Self.toolbarMinimumWidth)
        window.contentResizeIncrements = NSSize(width: 1, height: 1)

        if workspace.isFoldable {
            let floor = CGSize(width: max(minWidth, 260), height: 420)
            minimum.size = floor
            guard resizesWindow else { return }
            // Each pose has its own shape (the cover tall, the inner panel wide): the window takes the
            // pose's shape inside the box that is `side` on its long edge, so a fold or an unfold
            // refits it.
            let side = visibleHeight * 0.72
            let chromeHeight = Self.controlsHeight + chrome.topChrome
            let aspect = Self.foldAspect(of: workspace)
            let pad = Self.sideMargin(for: workspace) * 2
            var size = aspect >= 1
                ? NSSize(width: side + pad, height: chromeHeight + side / aspect)
                : NSSize(width: (side - chromeHeight) * aspect + pad, height: side)
            size.width = max(size.width, floor.width)
            size.height = max(size.height, floor.height)
            guard turning else {
                window.setContentSize(size)
                return
            }
            let old = window.frame
            let content = NSRect(x: old.midX - size.width / 2, y: old.maxY - size.height, width: size.width, height: size.height)
            window.setFrame(window.frameRect(forContentRect: content), display: true, animate: true)
            return
        }

        // The device takes the height its width gives it (`DeviceShellFit`) and the controls sit under
        // it: the window is as tall as that and no taller, so no room is left over.
        let upright = workspace.deviceFrame.frame.map { $0.frameSize.width / max($0.frameSize.height, 1) } ?? 300.0 / 640
        let held = workspace.drawnShape ?? DrawnDeviceShape(
            deviceID: workspace.device.id,
            aspect: workspace.screenShowsWide ? 1 / upright : upright,
            buttonRoom: 0
        )
        let shell = DeviceDrawnShell(aspect: held.aspect, buttonRoom: held.buttonRoom)
        let chromeHeight = Self.controlsHeight + chrome.topChrome
        let minHeight: CGFloat = workspace.screenShowsWide ? 260 : 380
        minimum.size = CGSize(width: minWidth, height: minHeight)
        guard resizesWindow else { return }

        let targetHeight = visibleHeight * 0.8
        let width = max(shell.fittedWidth(forHeight: targetHeight - chromeHeight) + sideMargin * 2, minWidth)
        let size = NSSize(
            width: width,
            height: max(chromeHeight + shell.fittedHeight(forWidth: width - sideMargin * 2), minHeight)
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
                      let minimum = self.minimums[deviceID],
                      let chrome = self.chromes[deviceID]
                else { return }
                window.title = workspace.device.name
                window.subtitle = workspace.device.runtimeDisplayName ?? ""
                let previous = self.shapes[deviceID]
                self.observeShape(of: deviceID, window: window)
                guard let current = self.shapes[deviceID], current != previous else { return }
                // Only a turn or a fold changes the window's size; a new shell or a rename only
                // refreshes the minimum, so a window the owner made smaller stays as they left it.
                // The window is sized from the shell, so it also fits once the first shell resolves.
                let reshapes = previous.map {
                    $0.wide != current.wide || $0.foldable != current.foldable || ($0.frame == nil && current.frame != nil)
                } ?? true
                self.fit(window, workspace: workspace, minimum: minimum, chrome: chrome, turning: true, resizesWindow: reshapes)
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

/// Official AppKit `.right` titlebar accessory for detached device windows: `[ pip.exit | ⋯ ]`, folding
/// "Return to Main Window" into `⋯` when narrow, so AppKit never collapses `⋯` into its `»` chevron. The
/// native title is hidden (AppKit leaves it where the traffic lights ended): the title is drawn by
/// `DetachedDeviceView`, which truncates it and never drops it.
@MainActor
final class DetachedTitlebarAccessory: NSTitlebarAccessoryViewController {
    @Observable
    final class Model {
        var compact = false
    }

    private let model = Model()
    private let chrome: DetachedChromeModel
    private var resizeObserver: (any NSObjectProtocol)?

    init(
        state: DesktopAppState,
        deviceID: String,
        chrome: DetachedChromeModel,
        window: NSWindow,
        focusMainWindow: @escaping () -> Void
    ) {
        self.chrome = chrome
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
                preferences: chrome.preferences,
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
        // The traffic lights are gone: the controls fold into `⋯` only below 200 pt.
        let shouldCompact = width < 200
        // The title takes what the controls leave (16 pt in, 8 pt before them) and truncates.
        let slotWidth: CGFloat = shouldCompact ? 54 : 92
        let room = width - slotWidth - DetachedTitle.leading - 8
        if chrome.titleRoom != room { chrome.titleRoom = room }
        window.titleVisibility = .hidden
        guard force || model.compact != shouldCompact else { return }
        model.compact = shouldCompact
        // AppKit sizes `.right` accessories from `view.frame.width`: keep it exact so the glass
        // never clips on the right edge when toggling between one and two buttons.
        view.setFrameSize(NSSize(width: slotWidth, height: max(view.frame.height, DetachedDeviceWindows.titlebarHeight)))
    }
}

private struct DetachedTitlebarControls: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let model: DetachedTitlebarAccessory.Model
    let preferences: DetachedWindowPreferences
    let onReattach: @MainActor () -> Void
    @Namespace private var glass

    /// Return to Main Window moves into the `⋯` menu when the window is too narrow to show its button.
    private var foldedReattach: (() -> Void)? {
        guard model.compact else { return nil }
        return { onReattach() }
    }

    var body: some View {
        if let workspace = state.detachedWorkspaces[deviceID] {
            GlassEffectContainer(spacing: 8) {
                ControlPill(glass: ("detachedToolbar", glass)) {
                    if !model.compact {
                        Button("window.attach", systemImage: "pip.exit", action: onReattach)
                            .help(Text("window.attach_help"))
                    }
                    DeviceActionsMenu(
                        workspace: workspace,
                        onReattach: foldedReattach,
                        windowPreferences: preferences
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
/// workspace replaces the old one in place. In the capsule style the device starts under the
/// capsule; in the background style the title sits in the title bar.
struct DetachedDeviceView: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let minimum: DetachedWindowMinimum
    let chrome: DetachedChromeModel
    let onReattach: () -> Void

    var body: some View {
        let capsule = chrome.usesCapsule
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
            minHeight: minimum.size.map { $0.height - chrome.topChrome }
        )
        // The capsule has no title bar: the device starts under it.
        .padding(.top, capsule ? DetachedCapsuleBar.deviceTop : 0)
        .overlay(alignment: .top) {
            if capsule, let workspace = state.detachedWorkspaces[deviceID] {
                DetachedCapsuleBar(workspace: workspace, chrome: chrome, onReattach: onReattach)
                    .frame(width: chrome.shellWidth > 0 ? chrome.shellWidth : nil)
                    .padding(.top, DetachedCapsuleBar.top)
            }
        }
        // The background style: the title at the window's leading edge, in the title bar.
        .overlay(alignment: .topLeading) {
            if !capsule, let workspace = state.detachedWorkspaces[deviceID] {
                DetachedTitle(workspace: workspace)
                    .frame(maxWidth: max(0, chrome.titleRoom), alignment: .leading)
                    .frame(height: DetachedDeviceWindows.titlebarHeight)
                    .padding(.leading, DetachedTitle.leading)
                    .opacity(chrome.titleVisible ? 1 : 0)
                    // Up into the title bar's strip, above the canvas's safe area.
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
        .ignoresSafeArea(.container, edges: capsule ? .top : [])
        .environment(\.detachedChrome, chrome)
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
            .disabled(workspace?.acceptsInput != true || workspace?.presence.isLocked == true)
        }
    }
}

/// The device menu (⋯): shake, buttons, restart, shut down, in the main window's toolbar
/// (`DeviceDetailToolbar`) and in a detached window's. Only the main window's offers Stop Using.
struct DeviceActionsMenu: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// Provided when a narrow detached window folds Return to Main Window into this menu.
    var onReattach: (() -> Void)? = nil
    /// Stop Using a physical device (it is used, not powered by Trail); nil leaves the item out.
    var onStopUsing: (() -> Void)? = nil
    /// A detached window's style and behavior, which its menu changes; nil in the main window.
    var windowPreferences: DetachedWindowPreferences? = nil

    var body: some View {
        Menu("input.more", systemImage: "ellipsis") {
            if let onReattach {
                Button("window.attach", systemImage: "pip.exit", action: onReattach)
                Divider()
            }
            Button("input.shake", systemImage: "iphone.radiowaves.left.and.right", action: workspace.shake)
                .disabled(!workspace.acceptsInput || workspace.presence.isLocked)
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
            if let windowPreferences {
                Divider()
                DetachedWindowPreferenceMenus(preferences: windowPreferences)
            }
        }
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .help(Text("input.more_help"))
    }
}

/// The detached window's two choices, as submenus of its `⋯`: the style of its bar and whether the
/// bar hides while the pointer is away.
private struct DetachedWindowPreferenceMenus: View {
    @Bindable var preferences: DetachedWindowPreferences

    var body: some View {
        Picker("window.style", systemImage: "macwindow", selection: $preferences.style) {
            Text("window.style.background").tag(DetachedWindowStyle.background)
            Text("window.style.capsule").tag(DetachedWindowStyle.capsule)
        }
        .pickerStyle(.menu)
        Picker("window.behavior", systemImage: "eye", selection: $preferences.behavior) {
            Text("window.behavior.always").tag(DetachedWindowBehavior.always)
            Text("window.behavior.hides").tag(DetachedWindowBehavior.hides)
        }
        .pickerStyle(.menu)
    }
}
