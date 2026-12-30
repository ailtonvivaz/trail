import AppKit
import Observation
import SwiftUI
import TrailAppUI
import TrailMirror

/// One window per detached device (`DesktopAppState.detachDevice`): the device's canvas without
/// the app pill, sidebar or inspector. It is dressed by the person's choice (`DetachedWindowStyle`,
/// `DetachedWindowBehavior`): the window's own bar or a glass capsule over the device, always shown
/// or only while the pointer is near. The window's own bar is a unified title bar paired with an
/// `NSTitlebarAccessoryViewController(.right)` so trailing controls fold cleanly into `⋯` without
/// AppKit's `»` overflow chevron. It opens fitted to the device's shape, with fixed margins around
/// it (`DetachedDeviceWindow.fixedMargins`): with a background that always shows it resizes freely
/// by its edge; one that turns see-through (the capsule, or a style that hides) resizes only by the
/// device's corners and ⌘+/⌘−, which scale the device alone.
/// A turn keeps the device's size and reshapes the window around it.
@MainActor
final class DetachedDeviceWindows: NSObject, NSWindowDelegate {
    private let state: DesktopAppState
    private let focusMainWindow: () -> Void
    private var windows: [String: NSWindow] = [:]
    private var minimums: [String: DetachedWindowMinimum] = [:]
    private var accessories: [String: DetachedTitlebarAccessory] = [:]
    private var chromes: [String: DetachedChromeModel] = [:]
    private var autoHides: [String: DetachedChromeAutoHide] = [:]
    private var turnEnds: [String: TurnEnd] = [:]
    /// The shape each window was last fitted to: an observation that fires for a write of the
    /// same value (an agent acting rewrites the workspace's state) must not undo the owner's resize.
    private var shapes: [String: WindowShape] = [:]

    /// The title bar's height over the content (`fullSizeContentView`).
    static let titlebarHeight: CGFloat = 52
    /// Minimum width for the title and trailing controls.
    private static let toolbarMinimumWidth: CGFloat = 200
    /// The controls' pill and their margin under it.
    private static let controlsRow: CGFloat = 38 + DeviceCanvasView.detachedBottomMargin
    /// Beside the device, on each side (`DeviceCanvasLayout.buttonIconMargin`).
    private static var side: CGFloat { DeviceCanvasLayout.buttonIconMargin }
    /// The device's own turn (`HeldDeviceView`) takes this long; its window moves with it.
    private static let turnDuration = 0.45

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
        chrome.onReattach = {
            state.attachAndSelectDevice(deviceID)
            focusMainWindow()
        }
        chrome.foldWindowTurned = Self.foldTurned(workspace)
        let host = NSHostingController(
            rootView: DetachedDeviceView(
                state: state,
                deviceID: deviceID,
                minimum: minimum,
                chrome: chrome,
                captures: state.captures
            )
        )
        // The window's size and minimum are this class's alone (`fit`, `turn`, `applyMinimum`). A
        // hosting view that is the window's content view animates the window to the view's ideal
        // size whenever the view changes inside an animation (a turn), whatever its sizing options:
        // down to a sliver. Inside a plain container it only fills the window.
        host.sizingOptions = []
        let container = DetachedContentController(host: host)
        let window = DetachedDeviceWindow(contentViewController: container)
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
        // It opens on the main window's screen (not the key screen: the app may be in the background),
        // and is fitted to that screen.
        let screen = Self.mainScreen()
        if let area = screen?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        fit(window, workspace: workspace, minimum: minimum, chrome: chrome, resizesWindow: true)
        let fitted = window.frame.size
        window.setFrameAutosaveName(autosave)
        // A foldable's window always opens shaped for the device open, centered. A saved frame
        // smaller than the window's minimum is not restored: the window opens fitted.
        let floor = window.minSize
        let restored = !workspace.isFoldable && window.setFrameUsingName(autosave)
        if restored, window.frame.width < floor.width || window.frame.height < floor.height {
            let saved = window.frame
            window.setFrame(NSRect(x: saved.midX - fitted.width / 2, y: saved.maxY - fitted.height,
                                   width: fitted.width, height: fitted.height), display: false)
        }
        if !restored {
            if let area = screen?.visibleFrame {
                let size = window.frame.size
                window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
            } else {
                window.center()
            }
        }
        windows[deviceID] = window
        observeShape(of: deviceID, window: window)
        observeHold(of: deviceID, window: window)
        observeStyle(of: deviceID, window: window, chrome: chrome)
        window.makeKeyAndOrderFront(nil)
    }

    /// The screen of the app's main window: the main window when it is key, else the first visible
    /// window that is not a device's own; the key screen only when there is none.
    private static func mainScreen() -> NSScreen? {
        let main = NSApp.mainWindow.flatMap { $0 is DetachedDeviceWindow ? nil : $0 }
            ?? NSApp.windows.first { $0.isVisible && !($0 is DetachedDeviceWindow) && $0.styleMask.contains(.titled) }
        return main?.screen ?? NSScreen.main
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

    func windowDidResize(_ notification: Notification) {
        // A foldable's window takes its minimum directly; AppKit drops it at the first layout.
        guard let window = notification.object as? NSWindow,
              let deviceID = windows.first(where: { $0.value === window })?.key,
              state.detachedWorkspaces[deviceID]?.isFoldable == true,
              window.contentMinSize == .zero, let minimum = minimums[deviceID]?.size else { return }
        window.contentMinSize = minimum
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

    private func release(_ deviceID: String) {
        minimums[deviceID] = nil
        accessories[deviceID] = nil
        chromes[deviceID] = nil
        shapes[deviceID] = nil
        heldShells[deviceID] = nil
        turnEnds.removeValue(forKey: deviceID)?.task.cancel()
        autoHides.removeValue(forKey: deviceID)?.stop()
    }

    // MARK: Margins and minimums

    /// Over and under the device: the title bar (background style) or the capsule and its gap, and
    /// the controls with theirs.
    private static func verticalMargin(_ workspace: DeviceWorkspaceController, chrome: DetachedChromeModel) -> CGFloat {
        let gaps = DeviceCanvasLayout.pillGaps(shell: workspace.drawnShell, foldable: workspace.isFoldable)
        return chrome.topChrome(gap: gaps.top) + gaps.bottom + controlsRow
    }

    /// What stays the same size around the device when the window is scaled.
    private static func margins(_ workspace: DeviceWorkspaceController, chrome: DetachedChromeModel) -> CGSize {
        CGSize(width: side * 2, height: verticalMargin(workspace, chrome: chrome))
    }

    private func updateMargins(_ window: NSWindow, workspace: DeviceWorkspaceController, chrome: DetachedChromeModel) {
        (window as? DetachedDeviceWindow)?.fixedMargins = Self.margins(workspace, chrome: chrome)
    }

    /// A device's window at its smallest (not a foldable's): the compact controls' row wide, never
    /// growing for a long agent name or optional pills.
    private static func minimum(_ workspace: DeviceWorkspaceController, wide: Bool) -> CGSize {
        let compactRow: CGFloat = workspace.device.platform == .android ? 200 : 170
        return CGSize(width: max(compactRow + side * 2, toolbarMinimumWidth), height: wide ? 260 : 380)
    }

    /// A foldable's window at its smallest: 300 pt wide, and as tall as the device open is there (with
    /// the room over and under it), so it keeps the open device's shape. Turned, as narrow as the
    /// open device is at that height.
    private static func foldMinimum(_ workspace: DeviceWorkspaceController, chrome: DetachedChromeModel, aspect: CGFloat) -> CGSize {
        let margin = verticalMargin(workspace, chrome: chrome)
        return aspect >= 1
            ? CGSize(width: 300, height: (300 - side * 2) / aspect + margin)
            : CGSize(width: (300 - margin) * aspect + side * 2, height: 300)
    }

    /// Sets the window's minimum everywhere it is read: the view's min frame, the corners' and
    /// ⌘−'s floor, and the window itself (a foldable's as its content size).
    private func applyMinimum(_ size: CGSize, to window: NSWindow, deviceID: String, foldable: Bool) {
        minimums[deviceID]?.size = size
        (window as? DetachedDeviceWindow)?.minimumSize = size
        if foldable { window.contentMinSize = size } else { window.minSize = size }
    }

    private static func foldTurned(_ workspace: DeviceWorkspaceController) -> Bool {
        DeviceCanvasLayout.foldTurned(
            holding: workspace.fold?.physicalOrientation,
            stands: workspace.foldMirror.placementPose?.presetOrientation
        )
    }

    /// The shell as held, or a placeholder of the device's shape until it resolves.
    private static func drawnShell(_ workspace: DeviceWorkspaceController) -> DeviceDrawnShell {
        if let shell = workspace.drawnShell { return shell }
        let upright = workspace.deviceFrame.frame.map { $0.frameSize.width / max($0.frameSize.height, 1) } ?? 300.0 / 640
        return DeviceDrawnShell(aspect: workspace.screenShowsWide ? 1 / upright : upright, buttonRoom: 0)
    }

    // MARK: Fit

    /// Fits the window to the device's shape with the margins around it: only the device scales
    /// (to fit 80% of the screen's height), the margins stay. A foldable's window is shaped for the
    /// device open, so a fold never resizes it.
    private func fit(
        _ window: NSWindow,
        workspace: DeviceWorkspaceController,
        minimum: DetachedWindowMinimum,
        chrome: DetachedChromeModel,
        resizesWindow: Bool
    ) {
        let deviceID = workspace.device.id
        window.contentResizeIncrements = NSSize(width: 1, height: 1)
        updateMargins(window, workspace: workspace, chrome: chrome)
        let margins = Self.margins(workspace, chrome: chrome)
        let room = ((window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900) * 0.8
        let available = CGSize(width: max(0, room - margins.width), height: max(0, room - margins.height))

        if workspace.isFoldable {
            let aspect = chrome.foldReservedAspect
            let floor = Self.foldMinimum(workspace, chrome: chrome, aspect: aspect)
            applyMinimum(floor, to: window, deviceID: deviceID, foldable: true)
            guard resizesWindow else { return }
            let width = min(available.width, available.height * aspect)
            window.setContentSize(NSSize(width: max(width + margins.width, floor.width),
                                         height: max(width / aspect + margins.height, floor.height)))
            return
        }

        let shell = Self.drawnShell(workspace)
        let floor = Self.minimum(workspace, wide: shell.aspect > 1)
        applyMinimum(floor, to: window, deviceID: deviceID, foldable: false)
        guard resizesWindow else { return }
        // The device takes the height its width gives it (`DeviceShellFit`): the window is as tall as
        // that and the margins, and no taller.
        let width = min(available.width, shell.fittedWidth(forHeight: available.height))
        window.setContentSize(NSSize(width: max(width + margins.width, floor.width),
                                     height: max(shell.fittedHeight(forWidth: width) + margins.height, floor.height)))
    }

    // MARK: Style

    /// Another style changes what is around the device (the title bar, or the capsule over it): the device
    /// keeps its size and its place, and the window grows or shrinks around it, animated.
    private func observeStyle(of deviceID: String, window: NSWindow, chrome: DetachedChromeModel) {
        let capsuleBefore = chrome.usesCapsule
        let transparentBefore = chrome.transparent
        withObservationTracking {
            _ = chrome.preferences.style
            _ = chrome.preferences.behavior
        } onChange: { [weak self, weak window, weak chrome] in
            Task { @MainActor in
                guard let self, let window, let chrome, self.windows[deviceID] === window,
                      let workspace = self.state.detachedWorkspaces[deviceID] else { return }
                self.observeStyle(of: deviceID, window: window, chrome: chrome)
                self.autoHides[deviceID]?.applyStyleNow()
                // A foldable's room keeps the open device's shape only in a see-through window.
                if chrome.transparent != transparentBefore, let minimum = self.minimums[deviceID] {
                    self.fit(window, workspace: workspace, minimum: minimum, chrome: chrome, resizesWindow: false)
                }
                self.refit(window, workspace: workspace, chrome: chrome, capsuleBefore: capsuleBefore)
            }
        }
    }

    private func refit(_ window: NSWindow, workspace: DeviceWorkspaceController, chrome: DetachedChromeModel, capsuleBefore: Bool) {
        updateMargins(window, workspace: workspace, chrome: chrome)
        guard chrome.usesCapsule != capsuleBefore else { return }
        let gaps = DeviceCanvasLayout.pillGaps(shell: workspace.drawnShell, foldable: workspace.isFoldable)
        let top = chrome.topChrome(gap: gaps.top)
        let oldTop = capsuleBefore ? DetachedCapsuleBar.deviceTop(gap: gaps.top) : Self.titlebarHeight
        let bottom = gaps.bottom + Self.controlsRow
        let old = window.frame
        let content = window.contentRect(forFrameRect: old)
        let availableWidth = max(0, content.width - Self.side * 2)
        let availableHeight = max(0, content.height - bottom - oldTop)
        let minimum = minimums[workspace.device.id]?.size ?? .zero
        var size: NSSize
        if workspace.isFoldable {
            // The room for the device open keeps its size, never so small the window breaks its minimum.
            let aspect = chrome.foldReservedAspect
            let width = max(min(availableWidth, availableHeight * aspect),
                            minimum.width - Self.side * 2, (minimum.height - bottom - top) * aspect)
            size = NSSize(width: width + Self.side * 2, height: width / aspect + bottom + top)
        } else {
            let shell = Self.drawnShell(workspace)
            // The device's width in the window now: the width left, or what the height left allows;
            // never so small the window would break its minimum (then it grows both ways at once,
            // keeping its shape).
            let width = max(min(availableWidth, shell.fittedWidth(forHeight: availableHeight)),
                            minimum.width - Self.side * 2,
                            shell.fittedWidth(forHeight: minimum.height - bottom - top))
            size = NSSize(width: width + Self.side * 2, height: shell.fittedHeight(forWidth: width) + bottom + top)
        }
        if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
            size.width = min(size.width, area.width)
            size.height = min(size.height, area.height)
        }
        // The device stays where it is: the window's top moves by what the top chrome changed.
        let target = NSRect(x: content.midX - size.width / 2, y: old.maxY + top - oldTop - size.height,
                            width: size.width, height: size.height)
        window.setFrame(window.frameRect(forContentRect: target), display: true, animate: true)
    }

    // MARK: Shape and turns

    /// The window follows the device's title metadata, its shell resolving and its fold across
    /// shell resolutions and daemon restarts. A turn is `observeHold`'s.
    private func observeShape(of deviceID: String, window: NSWindow) {
        let shape = withObservationTracking {
            let workspace = state.detachedWorkspaces[deviceID]
            return WindowShape(
                frame: workspace?.deviceFrame.frame?.frameSize,
                foldable: workspace?.isFoldable ?? false,
                foldTurned: workspace.map(Self.foldTurned) ?? false,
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
                // A foldable's window turns once its hold, against its pose's, has settled: the pose
                // and the hold land a few frames apart (the tent and the laptop stand turned).
                if current.foldable, previous?.foldable == true, current.foldTurned != previous?.foldTurned {
                    do {
                        try await Task.sleep(for: .milliseconds(80))
                    } catch {
                        DesktopLog.window.debug("Fold window turn superseded")
                        return
                    }
                    let turned = Self.foldTurned(workspace)
                    if turned != chrome.foldWindowTurned {
                        self.turn(window, workspace: workspace, chrome: chrome, foldTurned: turned)
                    }
                    return
                }
                // A new shell or a rename only refreshes the minimum, so a window the owner made
                // smaller stays as they left it. The window is sized from the shell, so it also fits
                // once the first shell resolves, or the device turns out to fold.
                let reshapes = previous.map {
                    $0.foldable != current.foldable || ($0.frame == nil && current.frame != nil)
                } ?? true
                self.fit(window, workspace: workspace, minimum: minimum, chrome: chrome, resizesWindow: reshapes)
            }
        }
        shapes[deviceID] = shape
    }

    private struct WindowShape: Equatable {
        let frame: CGSize?
        let foldable: Bool
        let foldTurned: Bool
        let name: String
        let subtitle: String
    }

    /// A phone's or tablet's turn: right before it lands (the observation fires as the hold is
    /// written) the device's slot is held where it is, so no frame lays the turned device out in the
    /// window as it was; right after, the window turns around it.
    private func observeHold(of deviceID: String, window: NSWindow) {
        let shell = withObservationTracking {
            state.detachedWorkspaces[deviceID].flatMap { $0.isFoldable ? nil : $0.drawnShell }
        } onChange: { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, self.windows[deviceID] === window,
                      let chrome = self.chromes[deviceID] else { return }
                self.holdSlot(deviceID, window: window, chrome: chrome)
            }
            Task { @MainActor in
                guard let self, let window, self.windows[deviceID] === window else { return }
                let before = self.heldShells[deviceID] ?? nil
                self.observeHold(of: deviceID, window: window)
                guard let workspace = self.state.detachedWorkspaces[deviceID],
                      let chrome = self.chromes[deviceID] else { return }
                // A turn changes the shell as held (its shape, or the edges its buttons face).
                guard let before, let now = self.heldShells[deviceID] ?? nil, now != before else {
                    // Not a turn (the same shape rewritten, a shell resolving): let the slot go.
                    self.releaseHeldSlot(deviceID, chrome: chrome)
                    return
                }
                self.turn(window, workspace: workspace, chrome: chrome, shellBefore: before)
            }
        }
        heldShells[deviceID] = shell
    }

    /// The shell as held each window last saw, before a turn.
    private var heldShells: [String: DeviceDrawnShell?] = [:]

    /// The device's slot held at its size as laid out now, in the window as it is, and the device at
    /// its own size. A turn running already holds it where it lands (`turn` goes on from there).
    private func holdSlot(_ deviceID: String, window: NSWindow, chrome: DetachedChromeModel) {
        // A foldable turns its room for the device open instead (`observeShape`).
        guard turnEnds[deviceID] == nil, let workspace = state.detachedWorkspaces[deviceID], !workspace.isFoldable,
              chrome.slotSize.width > 0, chrome.slotSize.height > 0 else { return }
        let slot = chrome.slotSize
        // The hold before the turn lands: the device's own upright frame in that slot.
        let upright = (workspace.heldQuarterTurns ?? 0).isMultiple(of: 2) ? slot : CGSize(width: slot.height, height: slot.width)
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            chrome.turnLayout = DetachedChromeModel.TurnLayout(
                size: chrome.usesCapsule ? window.frame.size : nil,
                slot: slot,
                upright: upright
            )
        }
    }

    private func releaseHeldSlot(_ deviceID: String, chrome: DetachedChromeModel) {
        guard turnEnds[deviceID] == nil, chrome.turnLayout != nil else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { chrome.turnLayout = nil }
    }

    /// A turned device keeps its size: its width becomes its height, and the window takes that shape
    /// around it (with the gaps of the edges its buttons now face), keeping its center. A foldable's
    /// room for it open turns the same way (`foldTurned`: its window after the turn).
    private func turn(
        _ window: NSWindow,
        workspace: DeviceWorkspaceController,
        chrome: DetachedChromeModel,
        shellBefore: DeviceDrawnShell? = nil,
        foldTurned: Bool? = nil
    ) {
        let deviceID = workspace.device.id
        let folds = foldTurned != nil
        // A turn on top of one still running starts from where that one lands (its slot stays held).
        endTurn(deviceID, window: window, chrome: chrome)
        let marginsBefore = (window as? DetachedDeviceWindow)?.fixedMargins ?? .zero
        updateMargins(window, workspace: workspace, chrome: chrome)
        let marginsAfter = (window as? DetachedDeviceWindow)?.fixedMargins ?? .zero
        let content = window.contentRect(forFrameRect: window.frame)
        // The device's slot as laid out before the turn: what is around it is what the canvas really
        // takes, and the margins change by what its buttons' edges change.
        let slotBefore: CGSize
        if folds, let box = workspace.foldMirror.reservedBox {
            slotBefore = box.size
        } else if let held = chrome.turnLayout?.slot {
            slotBefore = held
        } else {
            slotBefore = CGSize(width: max(0, content.width - marginsBefore.width), height: max(0, content.height - marginsBefore.height))
        }
        let real = CGSize(width: content.width - slotBefore.width, height: content.height - slotBefore.height)
        let margins = CGSize(width: real.width + marginsAfter.width - marginsBefore.width,
                             height: real.height + marginsAfter.height - marginsBefore.height)
        let area = (window.screen ?? NSScreen.main)?.visibleFrame
        let titlebar = window.frame.height - content.height
        let slot: CGSize
        let minimum: CGSize
        if let foldTurned {
            // The room for the device open, turned: its width becomes its height.
            let aspect = foldTurned ? 1 / DeviceCanvasLayout.foldWindowAspect : DeviceCanvasLayout.foldWindowAspect
            minimum = Self.foldMinimum(workspace, chrome: chrome, aspect: aspect)
            let wideBefore = slotBefore.width >= slotBefore.height
            var width = (aspect >= 1) == wideBefore ? slotBefore.width : slotBefore.height
            // Never so small the window breaks its minimum, nor larger than the screen.
            width = max(width, minimum.width - margins.width, (minimum.height - margins.height) * aspect)
            if let area {
                width = min(width, area.width - margins.width, (area.height - titlebar - margins.height) * aspect)
            }
            slot = CGSize(width: width, height: width / aspect)
        } else {
            let before = shellBefore ?? Self.drawnShell(workspace)
            let shell = Self.drawnShell(workspace)
            minimum = Self.minimum(workspace, wide: shell.aspect > 1)
            // The shell as drawn before the turn; turned a quarter, its height is its width before.
            let drawn = before.shellRect(in: slotBefore).size
            var height = (shell.aspect > 1) != (before.aspect > 1) ? drawn.width : drawn.height
            // Never so small the window breaks its minimum: then the device grows, keeping its shape.
            height = max(height, shell.shellHeight(forSlot: CGSize(width: minimum.width - margins.width,
                                                                   height: minimum.height - margins.height), covering: true))
            if let area {
                // Larger than the screen: the device shrinks, keeping its shape.
                height = min(height, shell.shellHeight(forSlot: CGSize(width: area.width - margins.width,
                                                                       height: area.height - titlebar - margins.height), covering: false))
            }
            slot = shell.slot(forShellHeight: height)
        }
        let size = NSSize(width: slot.width + margins.width, height: slot.height + margins.height)
        var frame = window.frameRect(forContentRect: NSRect(x: content.midX - size.width / 2, y: content.midY - size.height / 2,
                                                            width: size.width, height: size.height))
        // Kept whole on its screen: a turn never spills it onto another one.
        if let area {
            frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        }
        let old = window.frame
        let capsule = chrome.usesCapsule
        // First the device's slot holds its size after the turn, in the window as it is; the window
        // changes once that is drawn.
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            chrome.turnLayout = DetachedChromeModel.TurnLayout(
                size: capsule ? old.size : nil, slot: slot, upright: folds ? nil : chrome.turnLayout?.upright
            )
            if let foldTurned { chrome.foldWindowTurned = foldTurned }
        }
        // After the slot is held: a new minimum lays the window's view out at once (its hosting
        // controller reads it), which would draw the turned device in the slot as it was.
        applyMinimum(minimum, to: window, deviceID: deviceID, foldable: folds)
        DispatchQueue.main.async { [weak window, weak chrome] in
            guard let window, let chrome, chrome.turnLayout != nil else { return }
            guard capsule else {
                // With a background the window itself changes, along with the device's turn.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.turnDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    window.animator().setFrame(frame, display: true)
                }
                return
            }
            Self.moveThroughUnion(window, chrome: chrome, from: old, to: frame, slot: slot, margins: margins)
        }
        turnEnds[deviceID] = TurnEnd(frame: frame, task: Task { @MainActor [weak self, weak window, weak chrome] in
            do {
                try await Task.sleep(for: .seconds(Self.turnDuration + 0.05))
            } catch {
                DesktopLog.window.debug("Detached window turn ended early")
                return
            }
            self?.endTurn(deviceID, window: window, chrome: chrome)
        })
    }

    /// See-through: the window takes before and after together at once around the same center
    /// (nothing shows it, and the centered canvas stays put), then the canvas goes to where the
    /// window lands while the device turns.
    private static func moveThroughUnion(
        _ window: NSWindow,
        chrome: DetachedChromeModel,
        from old: NSRect,
        to frame: NSRect,
        slot: CGSize,
        margins: CGSize
    ) {
        let shift = CGSize(width: frame.midX - old.midX, height: old.midY - frame.midY)
        // Room for the device at any angle on the way too (its diagonal), as a foldable's 3D view
        // holds a square that size.
        let diagonal = hypot(slot.width, slot.height)
        let width = max(old.width, frame.width + abs(shift.width) * 2, diagonal + margins.width)
        let height = max(old.height, frame.height + abs(shift.height) * 2, diagonal + margins.height)
        // Kept on its screen where it fits. AppKit still moves a window taller than the screen, so
        // the canvas is placed by where the window really is: it stays put.
        var union = NSRect(x: old.midX - width / 2, y: old.midY - height / 2, width: width, height: height)
        if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
            union.origin.x = min(max(union.minX, area.minX), max(area.minX, area.maxX - union.width))
            union.origin.y = min(max(union.minY, area.minY), max(area.minY, area.maxY - union.height))
        }
        window.setFrame(union, display: false, animate: false)
        let placed = window.frame
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            chrome.turnLayout?.offset = CGSize(width: old.midX - placed.midX, height: placed.midY - old.midY)
        }
        withAnimation(.smooth(duration: turnDuration)) {
            chrome.turnLayout?.size = frame.size
            chrome.turnLayout?.offset = CGSize(width: frame.midX - placed.midX, height: placed.midY - frame.midY)
        }
    }

    private struct TurnEnd {
        let frame: NSRect
        let task: Task<Void, Never>
    }

    /// The window at its frame after the turn, the canvas back to filling it.
    private func endTurn(_ deviceID: String, window: NSWindow?, chrome: DetachedChromeModel?) {
        guard let end = turnEnds.removeValue(forKey: deviceID) else { return }
        end.task.cancel()
        // The window first, with the canvas still laid out at its size after the turn (centered, no
        // offset: that moved it inside the larger window only), so the frame shown at the new size
        // is already right; the canvas goes back to filling it once that is drawn.
        if let chrome, chrome.turnLayout?.offset != .zero {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { chrome.turnLayout?.offset = .zero }
        }
        window?.setFrame(end.frame, display: true, animate: false)
        guard let chrome, let layout = chrome.turnLayout else { return }
        DispatchQueue.main.async { [weak chrome] in
            guard let chrome, chrome.turnLayout == layout else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { chrome.turnLayout = nil }
        }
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
        var menuCaptures = false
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
        // Sized by hand (`updateLayout`). With SwiftUI's default options its own height becomes the
        // window's minimum, under the one `DetachedDeviceWindows` sets.
        hosting.sizingOptions = []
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
        let shouldCompact = width < 260
        let menuCaptures = width < 336
        // The title takes what the controls leave (16 pt in, 8 pt before them) and truncates.
        let slotWidth: CGFloat = shouldCompact ? 54 : (menuCaptures ? 92 : 212)
        let room = width - slotWidth - DetachedTitle.leading - 8
        if chrome.titleRoom != room { chrome.titleRoom = room }
        window.titleVisibility = .hidden
        guard force || model.compact != shouldCompact || model.menuCaptures != menuCaptures else { return }
        model.menuCaptures = menuCaptures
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
                HStack(spacing: 8) {
                    if !model.menuCaptures {
                        ControlPill(glass: ("capture", glass)) {
                            DeviceCaptureControls(workspace: workspace)
                        }
                    }
                    ControlPill(glass: ("detachedToolbar", glass)) {
                        if !model.compact {
                            Button("window.attach", symbol: "trail.attach-window", action: onReattach)
                                .help(Text("window.attach_help"))
                        }
                        DeviceActionsMenu(
                            workspace: workspace,
                            menuCaptures: model.menuCaptures,
                            onReattach: foldedReattach,
                            windowPreferences: preferences
                        )
                    }
                }
            }
            .fixedSize()
            .animation(.smooth(duration: 0.2), value: model.compact)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
    }
}

/// A device window's content: a plain view the device's hosting view fills, so the window's size
/// stays `DetachedDeviceWindows`'s (see where it is made).
final class DetachedContentController: NSViewController {
    let host: NSHostingController<DetachedDeviceView>

    init(host: NSHostingController<DetachedDeviceView>) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func loadView() {
        let container = NSView()
        addChild(host)
        host.view.frame = container.bounds
        host.view.autoresizingMask = [.width, .height]
        container.addSubview(host.view)
        view = container
    }
}

/// The detached window's minimum size, set by `DetachedDeviceWindows` and applied by the view.
@MainActor
@Observable
final class DetachedWindowMinimum {
    var size: CGSize?
}

/// The detached device's canvas. Reads the workspace from the state so a new daemon boot's
/// workspace replaces the old one in place. In the capsule style the canvas draws the capsule over
/// the device (`DesktopCanvasSlots.windowBar`); in the background style the title sits in the title bar.
struct DetachedDeviceView: View {
    @Bindable var state: DesktopAppState
    let deviceID: String
    let minimum: DetachedWindowMinimum
    let chrome: DetachedChromeModel
    let captures: CaptureLibrary

    var body: some View {
        let capsule = chrome.usesCapsule
        let turn = chrome.turnLayout
        Group {
            if let workspace = state.detachedWorkspaces[deviceID] {
                DetachedDeviceCanvas(workspace: workspace, state: state)
                    .id(ObjectIdentifier(workspace))
            } else {
                Color(nsColor: .underPageBackgroundColor)
            }
        }
        // The window adds the title bar's inset on top of the view's minimum; the capsule's room is
        // inside the canvas.
        .frame(
            minWidth: minimum.size?.width,
            minHeight: minimum.size.map { $0.height - (capsule ? 0 : DetachedDeviceWindows.titlebarHeight) }
        )
        // Turning, the canvas sits inside a larger window, away from its top: reaching up into the
        // title bar's safe area then would stretch it to the window's top (the pills and the device
        // would move with that and jump back once the window is the canvas's size).
        .ignoresSafeArea(.container, edges: capsule && turn == nil ? .top : [])
        // Turning: laid out where the window was or will be, inside the window as large as both.
        .frame(width: turn?.size?.width, height: turn?.size?.height)
        .offset(turn?.offset ?? .zero)
        // Turning, the window's minimum stays out of it: its hosting controller takes the view's
        // minimum as a constraint, and the canvas's size would hold the window's view larger than
        // the window once it shrinks.
        .frame(minWidth: turn == nil ? nil : 0, maxWidth: .infinity,
               minHeight: turn == nil ? nil : 0, maxHeight: .infinity)
        // The background style: the title at the window's leading edge, in the title bar. Over the
        // window, not the canvas: a turn lays the canvas out at a size of its own, and the title
        // would move with it.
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
        .environment(captures)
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
            Menu("device.buttons", symbol: "trail.hardware-buttons") {
                ForEach(buttons, id: \.self) { button in
                    Button(button.localizedTitle, symbol: button.systemImage) {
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
    var menuCaptures = false
    /// Provided when a narrow detached window folds Return to Main Window into this menu.
    var onReattach: (() -> Void)? = nil
    /// Stop Using a physical device (it is used, not powered by Trail); nil leaves the item out.
    var onStopUsing: (() -> Void)? = nil
    /// A detached window's style and behavior, which its menu changes; nil in the main window.
    var windowPreferences: DetachedWindowPreferences? = nil

    var body: some View {
        Menu("input.more", systemImage: "ellipsis") {
            if menuCaptures {
                DeviceCaptureControls(workspace: workspace, menu: true)
                Divider()
            }
            if let onReattach {
                Button("window.attach", symbol: "trail.attach-window", action: onReattach)
                Divider()
            }
            if !workspace.device.isInstance {
                Button("input.shake", symbol: "trail.shake", action: workspace.shake)
                    .disabled(!workspace.acceptsInput || workspace.presence.isLocked)
                DeviceButtonsMenu(workspace: workspace)
                SoundMuteMenuItem(sound: workspace.soundOutput)
                Divider()
                Button("workspace.show_device", symbol: "trail.open",
                       action: workspace.showDevice)
                    .disabled(!workspace.canShowDevice)
                Button("command.restart_device", symbol: "trail.restart",
                       action: workspace.requestDeviceRestartConfirmation)
                    .disabled(!workspace.canRestartDevice)
                Button("command.shutdown_device", symbol: "trail.power",
                       action: workspace.requestDeviceStopConfirmation)
                    .disabled(!workspace.canStopDevice)
                // A physical device is not powered by Trail: it is used, and Stop Using closes it.
                if let onStopUsing, workspace.device.isPhysical {
                    Button("command.stop_using", symbol: "trail.stop", action: onStopUsing)
                        .disabled(!workspace.device.canStopUsing)
                }
            }
            if let windowPreferences {
                if !workspace.device.isInstance { Divider() }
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
        Picker("window.style", symbol: "trail.window", selection: $preferences.style) {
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
