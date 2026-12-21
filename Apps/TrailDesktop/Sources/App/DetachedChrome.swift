import AppKit
import Observation
import SwiftUI
import TrailAppUI

/// How a device's own window dresses: its style (the window's own bar, or a glass capsule over the
/// device) times whether it hides while the pointer is away. Both are the person's choice, in the
/// window's `⋯` menu, and apply to every detached window.
enum DetachedWindowStyle: String, CaseIterable, Identifiable {
    /// The title bar with the name, the window's background and the controls under the device.
    case background
    /// A see-through window: the device with a glass capsule over it (name, back to the main
    /// window and `⋯`) and the controls under it, as the Simulator was.
    case capsule

    var id: Self { self }
}

enum DetachedWindowBehavior: String, CaseIterable, Identifiable {
    case always
    /// Only the device stays on screen while the pointer is away from the window.
    case hides

    var id: Self { self }
}

/// The choice behind every detached window, kept across launches.
@MainActor
@Observable
final class DetachedWindowPreferences {
    static let shared = DetachedWindowPreferences()

    private static let styleKey = "DetachedWindowStyle"
    private static let behaviorKey = "DetachedWindowBehavior"
    private let defaults: UserDefaults

    var style: DetachedWindowStyle {
        didSet { defaults.set(style.rawValue, forKey: Self.styleKey) }
    }

    var behavior: DetachedWindowBehavior {
        didSet { defaults.set(behavior.rawValue, forKey: Self.behaviorKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        style = defaults.string(forKey: Self.styleKey).flatMap(DetachedWindowStyle.init) ?? .background
        behavior = defaults.string(forKey: Self.behaviorKey).flatMap(DetachedWindowBehavior.init) ?? .always
    }
}

/// What one detached window is dressed as now, and what its chrome shows now.
@MainActor
@Observable
final class DetachedChromeModel {
    let preferences: DetachedWindowPreferences
    /// The chrome (title bar, capsule, controls) shows now: always, or the pointer is near.
    var shown = true
    /// Width left for the title between the window's edge and its controls.
    var titleRoom: CGFloat = 0
    /// The device's width on screen: the capsule is as wide, up to its own maximum.
    var shellWidth: CGFloat = 0
    /// The window turning with its device: the canvas laid out at `size`, centered in the window and
    /// moved by `offset` (in the capsule style the window is as large as before and after together,
    /// so nothing clips while the device turns), and the device's slot held at its size after the
    /// turn, so it never shrinks on the way.
    var turnLayout: TurnLayout?
    /// A foldable's window is turned: its room for the device open is taller than wide. The window
    /// sets it when it turns, so the room and the window change together.
    var foldWindowTurned = false
    /// Back to the main window (the capsule's button and its `⋯`).
    @ObservationIgnored var onReattach: () -> Void = {}

    /// The device's slot as laid out now (`DetachedShellDecoration`): a turn holds it.
    @ObservationIgnored var slotSize: CGSize = .zero

    struct TurnLayout: Equatable {
        var size: CGSize?
        var offset: CGSize = .zero
        var slot: CGSize
        /// The device's own upright size, kept through the turn: it only turns.
        var upright: CGSize?
    }

    init(preferences: DetachedWindowPreferences = .shared) {
        self.preferences = preferences
    }

    /// The shape of the room a see-through window keeps for a foldable open, width over height.
    var foldReservedAspect: CGFloat {
        foldWindowTurned ? 1 / DeviceCanvasLayout.foldWindowAspect : DeviceCanvasLayout.foldWindowAspect
    }

    var usesCapsule: Bool { preferences.style == .capsule }
    var hides: Bool { preferences.behavior == .hides }
    /// The window is see-through: only the device (and the chrome while it shows) draws. Everything
    /// but the background style that always shows.
    var transparent: Bool { usesCapsule || hides }
    /// The window's background comes back with the chrome.
    var restoresBackground: Bool { !usesCapsule && hides }
    var showsTitlebar: Bool { !usesCapsule }
    var titleVisible: Bool { showsTitlebar && shown }

    /// How close the pointer must come back (pt from the window's frame) to bring the chrome back.
    static let nearDistance: CGFloat = 32
    /// The chrome leaves as soon as the pointer is away; it comes in 0.5 s and goes in 1 s.
    static let hideDelay: Duration = .zero
    static let showDuration: Double = 0.5
    static let hideDuration: Double = 1

    /// The device's height clear of the title bar (background style) or the capsule over it and its
    /// gap (`topGap`, wider when the device's top edge has buttons).
    func topChrome(gap: CGFloat) -> CGFloat {
        usesCapsule ? DetachedCapsuleBar.deviceTop(gap: gap) : DetachedDeviceWindows.titlebarHeight
    }
}

extension EnvironmentValues {
    /// Set in a detached window; nil in the main one.
    @Entry var detachedChrome: DetachedChromeModel?
}

/// Follows the pointer for one detached window and shows or hides its chrome. Polls the pointer
/// position (10 Hz) instead of tracking areas: a see-through window lets the pointer pass through
/// its empty parts, so it never sees the pointer between the device and its controls.
@MainActor
final class DetachedChromeAutoHide {
    private weak var window: NSWindow?
    private let model: DetachedChromeModel
    private let accessoryView: NSView
    /// The title bar's `⋯` (background style). Out of the window while the bar is not shown: hidden,
    /// its container still takes the pointer in the title bar, over the capsule's buttons.
    private let accessory: NSTitlebarAccessoryViewController?
    private var timer: Timer?
    private var awaySince: ContinuousClock.Instant?
    private var applied: DetachedChromeStyleKey?
    private var backgroundFade: Task<Void, Never>?
    /// The window background's current opacity (see-through windows fade it with the chrome).
    private var backgroundAlpha: CGFloat = 1

    private struct DetachedChromeStyleKey: Equatable {
        let style: DetachedWindowStyle
        let behavior: DetachedWindowBehavior
    }

    init(window: NSWindow, model: DetachedChromeModel, accessoryView: NSView) {
        self.window = window
        self.model = model
        self.accessoryView = accessoryView
        accessory = window.titlebarAccessoryViewControllers.first { $0.view === accessoryView }
        tick()
        // Common modes: the poll keeps running while a menu is tracked or the window is resized.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// A new style applied at once (safe area, title bar, background), before the window refits
    /// around it, instead of on the next tick.
    func applyStyleNow() {
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        backgroundFade?.cancel()
    }

    private func tick() {
        guard let window else { stop(); return }
        let key = DetachedChromeStyleKey(style: model.preferences.style, behavior: model.preferences.behavior)
        if applied != key { apply(key, to: window) }
        // AppKit shows them again after some title bar relayouts (full screen, a toolbar swap).
        hideTrafficLights(of: window)
        hideNativeTitle(of: window)
        guard model.hides else { return }

        let near = window.frame.insetBy(dx: -DetachedChromeModel.nearDistance, dy: -DetachedChromeModel.nearDistance)
            .contains(NSEvent.mouseLocation)
        // A menu or sheet of this window open, or VoiceOver on: the chrome stays.
        // Full Keyboard Access reaches the controls by Tab, which a hidden chrome would remove.
        let pinned = window.attachedSheet != nil || NSWorkspace.shared.isVoiceOverEnabled
            || NSApp.isFullKeyboardAccessEnabled
            || NSApp.windows.contains { $0.isVisible && $0.level == .popUpMenu }
        if near || pinned {
            awaySince = nil
            setShown(true, window: window)
        } else if let since = awaySince {
            if ContinuousClock.now - since >= DetachedChromeModel.hideDelay { setShown(false, window: window) }
        } else {
            awaySince = .now
        }
    }

    private func apply(_ key: DetachedChromeStyleKey, to window: NSWindow) {
        applied = key
        awaySince = nil
        // A style that always shows has nothing hidden; the others start from the pointer's place.
        if !model.hides { model.shown = true }
        // The capsule draws from the window's top: no title bar inset at all, so the canvas stands
        // in the same place whether it fills the window or is laid out at a size inside it (a turn).
        (window.contentViewController as? DetachedContentController)?.host.safeAreaRegions = model.usesCapsule ? [] : .all
        window.isOpaque = !model.transparent
        // A see-through window has no edge to grab (its frame lies in the margin): only the device's
        // corners and ⌘+/⌘− resize it, keeping its shape. A window with a background resizes by its edge.
        if model.transparent { window.styleMask.remove(.resizable) } else { window.styleMask.insert(.resizable) }
        backgroundFade?.cancel()
        backgroundAlpha = !model.transparent || (model.restoresBackground && model.shown) ? 1 : 0
        window.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(backgroundAlpha)
        // A see-through window's shadow is traced from what it draws and only recomputed on
        // `invalidateShadow`: while the pills materialize out it lingers as a dark ring where they
        // were, then drops at once. The device needs no window shadow, so the capsule has none; the
        // background style that hides has it only while its background shows.
        window.hasShadow = !model.transparent || (model.restoresBackground && model.shown)
        // The capsule draws its own bar: no toolbar, so the content under the title bar takes clicks.
        if model.showsTitlebar {
            if window.toolbar == nil { window.toolbar = NSToolbar(identifier: "DetachedDevice") }
        } else {
            window.toolbar = nil
        }
        window.titleVisibility = .hidden
        setTitlebar(alpha: model.showsTitlebar && model.shown ? 1 : 0, window: window, duration: 0)
        window.invalidateShadow()
    }

    private func setShown(_ shown: Bool, window: NSWindow) {
        guard model.shown != shown else { return }
        let duration = shown ? DetachedChromeModel.showDuration : DetachedChromeModel.hideDuration
        withAnimation(.smooth(duration: duration)) { model.shown = shown }
        setTitlebar(alpha: shown && model.showsTitlebar ? 1 : 0, window: window, duration: duration)
        guard model.restoresBackground else { return }
        fadeBackground(to: shown ? 1 : 0, window: window, duration: duration)
        // The window's shadow comes with its background and leaves before it fades.
        window.hasShadow = shown
        if shown {
            Task { @MainActor [weak window] in
                do {
                    try await Task.sleep(for: .milliseconds(300))
                } catch {
                    DesktopLog.window.debug("Shadow refresh cancelled")
                    return
                }
                window?.invalidateShadow()
            }
        }
    }

    /// The window's own background (rounded corners and all) fades in steps: `backgroundColor`
    /// does not animate.
    private func fadeBackground(to target: CGFloat, window: NSWindow, duration: Double) {
        backgroundFade?.cancel()
        let start = backgroundAlpha
        backgroundFade = Task { @MainActor [weak self, weak window] in
            let steps = max(1, Int(duration / 0.02))
            for step in 1...steps {
                do {
                    try await Task.sleep(for: .milliseconds(20))
                } catch {
                    DesktopLog.window.debug("Background fade cancelled")
                    return
                }
                guard let self, let window else { return }
                let t = CGFloat(step) / CGFloat(steps)
                let eased = t * t * (3 - 2 * t)
                self.backgroundAlpha = start + (target - start) * eased
                window.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(self.backgroundAlpha)
            }
            window?.invalidateShadow()
        }
    }

    /// `titleVisibility = .hidden` leaves the native title drawn in a see-through window; the title
    /// bar's own text fields are hidden by hand (`window.title` stays set for Mission Control and
    /// the Window menu). `DetachedTitle` draws the title.
    private func hideNativeTitle(of window: NSWindow) {
        window.titleVisibility = .hidden
        guard let content = window.contentView, let frameView = content.superview else { return }
        // Only the title bar's own fields: the window's content (the canvas, an app's text field
        // with the same text, or empty like an absent subtitle) is never walked.
        let texts = [window.title, window.subtitle].filter { !$0.isEmpty }
        guard !texts.isEmpty else { return }
        func hide(in view: NSView) {
            for subview in view.subviews where subview !== content {
                if let field = subview as? NSTextField, !field.isHidden, texts.contains(field.stringValue) {
                    field.isHidden = true
                }
                hide(in: subview)
            }
        }
        hide(in: frameView)
    }

    private func hideTrafficLights(of window: NSWindow) {
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = true
        }
    }

    private func setTitlebar(alpha: CGFloat, window: NSWindow, duration: Double) {
        // No traffic lights in any style: closing a detached window is going back to the main one
        // (the button beside the title, or ⌘W). The title bar keeps only the title and `⋯`.
        hideTrafficLights(of: window)
        // Hidden once faded out: an invisible button must not take a click. The accessory leaves
        // the window too: its container stays in the title bar and takes the pointer there (the
        // capsule's buttons sit under it).
        if alpha > 0 {
            accessoryView.isHidden = false
            attachAccessory(true, to: window)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            (duration > 0 ? accessoryView.animator() : accessoryView).alphaValue = alpha
        } completionHandler: { [weak self, model, accessoryView, weak window] in
            MainActor.assumeIsolated {
                let shown = model.shown && model.showsTitlebar
                accessoryView.isHidden = !shown
                if let window { self?.attachAccessory(shown, to: window) }
            }
        }
    }

    private func attachAccessory(_ attached: Bool, to window: NSWindow) {
        guard let accessory else { return }
        let index = window.titlebarAccessoryViewControllers.firstIndex { $0 === accessory }
        if attached, index == nil {
            window.addTitlebarAccessoryViewController(accessory)
        } else if !attached, let index {
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }
}

/// A device's window takes the first click: a side button or the screen pressed while another window
/// is in front acts at once, as the Simulator's does, instead of only bringing the window forward.
final class DetachedDeviceWindow: NSWindow {
    /// What stays the same size around the device when the window is scaled (its corners, ⌘+/⌘−):
    /// the gaps beside it (width) and the room above and below it (height). Only the device's room
    /// scales.
    var fixedMargins: CGSize = .zero
    /// The smallest the window may get from its corners and ⌘−. Kept here: AppKit drops a
    /// foldable's `contentMinSize` at its first layout, and a corner drag still needs a floor.
    var minimumSize: CGSize = .zero

    /// The floor for a scale: the window's own minimum or `minimumSize`, whichever is larger.
    var scaleFloor: CGSize {
        CGSize(width: max(minSize.width, minimumSize.width), height: max(minSize.height, minimumSize.height))
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isKeyWindow { makeKey() }
        super.sendEvent(event)
    }

    /// File › Close Window and the Window menu's Close: as ⌘W. With its title bar buttons hidden,
    /// AppKit treats the window as having no close button and only beeps on `performClose`.
    override func performClose(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘W closes it, which takes the device back to the main window. `close()`, not
        // `performClose`: with its title bar buttons hidden, AppKit treats the window as having
        // no close button and only beeps.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, flags == .command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return DetachedWindowZoom.handle(event, in: self) || super.performKeyEquivalent(with: event)
    }
}

/// ⌘+ and ⌘− in a detached window: the device a step bigger or smaller, keeping its shape, its top
/// edge and its center (as the Simulator's sizes do); the margins around it stay.
@MainActor
enum DetachedWindowZoom {
    static let step: CGFloat = 1.15

    /// Whether the key event was ⌘+ (⌘= too, the same key unshifted) or ⌘−, after acting on it.
    static func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.shift, .numericPad, .function])
        guard event.type == .keyDown, flags == .command, let key = event.charactersIgnoringModifiers else { return false }
        switch key {
        case "+", "=": scale(window, by: step)
        case "-", "\u{2212}": scale(window, by: 1 / step)
        default: return false
        }
        return true
    }

    static func scale(_ window: NSWindow, by factor: CGFloat) {
        let frame = window.frame
        // Only the device's room scales; the gaps around it stay (`fixedMargins`).
        let margins = (window as? DetachedDeviceWindow)?.fixedMargins ?? .zero
        let size = scaledSize(frame.size, by: factor, margins: margins,
                              floor: (window as? DetachedDeviceWindow)?.scaleFloor ?? window.minSize,
                              ceiling: window.screen?.visibleFrame.size)
        var origin = NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height)
        if let area = window.screen?.visibleFrame {
            origin.x = min(max(origin.x, area.minX), area.maxX - size.width)
            origin.y = min(max(origin.y, area.minY), area.maxY - size.height)
        }
        window.setFrame(NSRect(origin: origin, size: size), display: true, animate: true)
    }

    /// `size` with the room inside `margins` scaled by `factor`, never under `floor` nor over
    /// `ceiling` (the device keeps its shape either way).
    nonisolated static func scaledSize(_ size: CGSize, by factor: CGFloat, margins: CGSize, floor: CGSize, ceiling: CGSize?) -> CGSize {
        let inner = CGSize(width: max(1, size.width - margins.width), height: max(1, size.height - margins.height))
        var ratio = max(factor, (floor.width - margins.width) / inner.width, (floor.height - margins.height) / inner.height)
        if let ceiling {
            ratio = min(ratio, (ceiling.width - margins.width) / inner.width, (ceiling.height - margins.height) / inner.height)
        }
        return CGSize(width: (inner.width * ratio + margins.width).rounded(),
                      height: (inner.height * ratio + margins.height).rounded())
    }
}
