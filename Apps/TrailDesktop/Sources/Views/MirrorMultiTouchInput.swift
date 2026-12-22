import AppKit
import SwiftUI
import TrailAppUI
import TrailMedia
import TrailGestureGeometry
import TrailMirror

// Multi-finger input on the mirror, as Xcode's Simulator does it:
//  - ⌥ shows two finger markers mirrored through the screen's center (a small crosshair marks it); dragging with
//    ⌥ held is a pinch / rotation, the cursor being finger 0;
//  - ⌥⇧ freezes the pair's current offset and moves both fingers together; releasing ⇧ with ⌥ held makes the
//    pair's midpoint the new center;
//  - ⌥ + 2…5 (the key never reaches the device) is a row of that many fingers side by side, centered on the
//    cursor (hidden): click = tap, drag = the fingers moving together;
//  - trackpad `magnify` / `rotate` over the mirror is a two-finger pinch / rotation at the cursor, with the real
//    positions of the two trackpad touches;
//  - ⌥ + mouse wheel is a pinch zoom around the cursor (ends ~250 ms after the last tick).
//  - ⌃⌥ is the screen reader's: no fingers.
// Fingers live in the device's upright normalized space (0...1), the space `ScreenPointerPump` takes; the surface's
// geometry maps them to and from view points.

/// How the multi-finger layer maps between the surface's view points and the device screen.
struct MirrorMultiTouchGeometry {
    /// The upright normalized device point under a view point, nil off the device screen.
    var devicePoint: (CGPoint) -> CGPoint?
    /// Where an upright normalized device point shows in the view, nil where it is hidden.
    var viewPoint: (CGPoint) -> CGPoint?
    /// The touch ring's shape under a view point (`MirrorTouchPointer`); nil draws a flat ring.
    var ringShape: ((CGPoint) -> CGAffineTransform?)?
    /// The device screen's own width / height, upright: the shape the ⌥ + 2…5 hand is laid out on, as the CLI/MCP
    /// `--fingers` lays it (never the projection, which a tilted or turned 3D model distorts). nil until known.
    var screenAspect: () -> Double? = { nil }
}

/// Where the multi-finger gestures go: the workspace's pointer pump, gated by the interaction policy.
struct MirrorMultiTouchSink {
    /// Whether this surface is the mirror on show that takes input; when not, the layer ignores every event
    /// (another surface's layer answers it).
    var isActive: () -> Bool = { true }
    /// Whether the mirror takes device touches now (the policy routes the pointer to the device).
    var canTouch: () -> Bool
    /// Starts a gesture with one finger per point; false when the pump took none.
    var began: ([CGPoint]) -> Bool
    var moved: ([CGPoint]) -> Void
    var ended: ([CGPoint]) -> Void
    var cancelled: () -> Void
}

/// The fingers of the gesture on the mirror: one `TouchTrail` each, plus the ⌥ markers while nothing runs.
@MainActor @Observable
final class MirrorMultiTouchFingers {
    /// Bumped on every change, so the overlay's body (and with it the canvas) redraws.
    private(set) var revision = 0

    @ObservationIgnored var geometry = MirrorMultiTouchGeometry(devicePoint: { _ in nil }, viewPoint: { _ in nil })
    @ObservationIgnored var sink = MirrorMultiTouchSink(
        canTouch: { false }, began: { _ in false }, moved: { _ in }, ended: { _ in }, cancelled: {}
    )
    @ObservationIgnored private(set) var trails: [TouchTrail] = []
    /// Whether finger 0's ring is the system pointer (the pair: the cursor is finger 0), so its trail leaves it out.
    @ObservationIgnored private var firstIsPointer = false
    @ObservationIgnored private var clearTask: Task<Void, Never>?
    @ObservationIgnored private var rowSpreadStart: TimeInterval?
    @ObservationIgnored private var rowSpreadTask: Task<Void, Never>?
    /// A trackpad/wheel pinch hides the cursor between its fingers: where it was (view points) and when, so its
    /// ring splits into the fingers there.
    @ObservationIgnored var cursorFade: (point: CGPoint, start: TimeInterval)?
    /// The last device point the cursor had over the screen, held while a drag leaves it.
    @ObservationIgnored var lastDevicePoint: CGPoint?
    @ObservationIgnored var viewSize = CGSize(width: 1, height: 1)
    /// A gesture the sink took is running (drag or pinch).
    @ObservationIgnored private(set) var isSending = false

    var optionHeld = false {
        didSet {
            // ⌥ down: the pair's second finger comes out of the cursor, as the row does.
            if optionHeld, !oldValue, rowCount == nil { spreadRow() }
            bump()
        }
    }
    var shiftHeld = false { didSet { bump() } }
    /// The cursor over the device screen, device-normalized; nil off it.
    var hover: CGPoint? { didSet { bump() } }
    /// The ⌥ mirror's center; the screen's center until ⌥⇧ is released with ⌥ held.
    var center = CGPoint(x: 0.5, y: 0.5) { didSet { bump() } }
    /// ⌥⇧: the second finger's offset from the first (normalized), frozen when ⇧ went down; nil is the mirror.
    var frozenOffset: CGPoint? { didSet { bump() } }
    /// A ⌥ drag is running.
    var isDragging = false
    /// ⌥ + 2…5: that many fingers in a row side by side; nil, ⌥ alone, is the Xcode pair. Cleared when ⌥ is released.
    var rowCount: Int? {
        didSet {
            guard rowCount != oldValue else { return }
            if rowCount != nil { spreadRow() }
            bump()
        }
    }

    static let rowSpreadDuration = 0.22
    /// The pinch's ring splitting into the fingers: slower than the ⌥ spread, the fingers are already moving.
    static let cursorSplitDuration = 0.35

    /// Whether these keys ask for the ⌥ fingers. With ⌃ they are a screen reader shortcut, unless a ⌥ drag
    /// already runs: that one goes on until ⌥ is released.
    nonisolated static func showsFingers(_ flags: NSEvent.ModifierFlags, isDragging: Bool) -> Bool {
        flags.contains(.option) && (isDragging || !flags.contains(.control))
    }

    /// The ⌥ markers are over the mirror (or a ⌥ drag runs).
    var claimsPointer: Bool { (optionHeld && hover != nil) || isDragging }
    var isRunning: Bool { !trails.isEmpty || rowSpreadStart != nil || cursorFade != nil }

    private func spreadRow() {
        rowSpreadStart = MirrorTouchClock.now
        rowSpreadTask?.cancel()
        rowSpreadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(Self.rowSpreadDuration + 0.05))
            } catch is CancellationError {
                return
            } catch {
                DesktopLog.runtime.debug("Multi-touch spread wait failed error=\(error: error)")
                return
            }
            guard let self else { return }
            rowSpreadStart = nil
            bump()
        }
    }

    /// How far the row has come out of the cursor, 0...1, eased out.
    private func rowSpread(at time: TimeInterval) -> Double {
        guard let start = rowSpreadStart else { return 1 }
        return Self.eased((time - start) / Self.rowSpreadDuration)
    }

    /// 0...1 eased out (cubic): fast out of the cursor, settling without overshoot.
    static func eased(_ t: Double) -> Double {
        let t = min(1, max(0, t))
        return 1 - pow(1 - t, 3)
    }

    /// The fingers for the cursor at `point` (device-normalized). The pair: the cursor's own finger first. The row:
    /// centered on the cursor, which is hidden.
    func touchPoints(at point: CGPoint) -> [CGPoint] {
        guard let count = rowCount else { return [point, partner(of: point)] }
        // As a hand puts them down, the same layout as the CLI/MCP `--fingers` (core), on the screen's own shape.
        let aspect = geometry.screenAspect().flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? {
            let size = screenViewSize
            return size.height > 0 ? size.width / size.height : 1
        }()
        return FingertipLayout.points(fingers: count, aroundX: point.x, y: point.y, aspect: aspect).map {
            CGPoint(x: $0.x, y: $0.y)
        }
    }

    /// Where the second finger is for the first at `point`: reflected through the center (⌥), or at the frozen
    /// offset (⌥⇧).
    func partner(of point: CGPoint) -> CGPoint {
        if let d = frozenOffset { return CGPoint(x: point.x + d.x, y: point.y + d.y) }
        return mirror(of: point)
    }

    func mirror(of point: CGPoint) -> CGPoint {
        CGPoint(x: 2 * center.x - point.x, y: 2 * center.y - point.y)
    }

    private static func describe(_ points: [CGPoint]) -> String {
        points.map { String(format: "(%.3f,%.3f)", $0.x, $0.y) }.joined(separator: " ")
    }

    private static func clamped(_ points: [CGPoint]) -> [CGPoint] {
        points.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
    }

    // MARK: Gesture

    /// Starts a gesture on the device and draws it; false when the pump took none (nothing is drawn).
    @discardableResult
    func began(_ points: [CGPoint], firstIsPointer: Bool = false) -> Bool {
        let points = Self.clamped(points)
        let taken = sink.began(points)
        DesktopLog.runtime.debug(
            "Multi-touch began taken=\(taken, privacy: .public) points=\(Self.describe(points), privacy: .private)"
        )
        guard taken else { return false }
        isSending = true
        clearTask?.cancel()
        self.firstIsPointer = firstIsPointer
        let time = MirrorTouchClock.now
        trails = points.map { point in
            var trail = TouchTrail()
            trail.began(at: point, time: time)
            return trail
        }
        bump()
        return true
    }

    func moved(_ points: [CGPoint]) {
        guard isSending else { return }
        let points = Self.clamped(points)
        sink.moved(points)
        let time = MirrorTouchClock.now
        for index in trails.indices where index < points.count {
            trails[index].moved(to: points[index], time: time)
        }
        bump()
    }

    func ended(_ points: [CGPoint]) {
        guard isSending else { return }
        isSending = false
        let points = Self.clamped(points)
        DesktopLog.runtime.debug("Multi-touch ended points=\(Self.describe(points), privacy: .private)")
        sink.ended(points)
        let time = MirrorTouchClock.now
        for index in trails.indices where index < points.count {
            trails[index].ended(at: points[index], time: time)
        }
        bump()
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(TouchTrail.tailSeconds + 0.1))
            } catch is CancellationError {
                return
            } catch {
                DesktopLog.runtime.debug("Multi-touch clear wait failed error=\(error: error)")
                return
            }
            self?.clear()
        }
    }

    /// Drops a running gesture without lifting the fingers where they are (the surface went away).
    func cancel() {
        if isSending {
            isSending = false
            sink.cancelled()
        }
        isDragging = false
        clear()
    }

    func clear() {
        trails = []
        bump()
    }

    private func bump() { revision &+= 1 }

    // MARK: Drawing

    /// Points per screen unit of the device screen as it shows in the view.
    var screenUnit: Double {
        let size = screenViewSize
        return TouchTrail.unit(width: size.width, height: size.height)
    }

    /// The device screen's width and height as it shows in the view (the view's own size where unknown). Measured
    /// across the middle half of each axis, doubled: the 3D mirror hides the very corners and edges (rounded,
    /// grazing rays), and measuring there fell back to the whole view's size.
    var screenViewSize: CGSize {
        let g = geometry
        if let left = g.viewPoint(CGPoint(x: 0.25, y: 0.5)), let right = g.viewPoint(CGPoint(x: 0.75, y: 0.5)),
           let top = g.viewPoint(CGPoint(x: 0.5, y: 0.25)), let bottom = g.viewPoint(CGPoint(x: 0.5, y: 0.75))
        {
            let width = 2 * hypot(right.x - left.x, right.y - left.y)
            let height = 2 * hypot(bottom.x - top.x, bottom.y - top.y)
            if width > 0, height > 0 { return CGSize(width: width, height: height) }
        }
        return viewSize
    }

    func draw(in cg: CGContext, at time: TimeInterval) {
        let unit = screenUnit
        let accent = NSColor.controlAccentColor.cgColor
        let geometry = geometry
        // A pinch hid the cursor: a ring takes its place and splits into the fingers (their rings come out of it).
        let split = cursorFade.map { Self.eased((time - $0.start) / Self.cursorSplitDuration) } ?? 1
        // While the rings travel, the trails fade in behind them, so a ring never flies away from its own trail.
        cg.saveGState()
        if split < 1 { cg.setAlpha(split * split) }
        for (index, trail) in trails.enumerated() {
            trail.draw(
                in: cg,
                at: time,
                color: accent,
                drawsRing: split >= 1 && !(firstIsPointer && index == 0)
            ) { geometry.viewPoint($0) ?? .zero }
        }
        cg.restoreGState()
        if let fade = cursorFade, split < 1 {
            let anchor = fade.point
            for trail in trails {
                guard let head = trail.samples.last?.point, let target = geometry.viewPoint(head) else { continue }
                let p = CGPoint(x: anchor.x + (target.x - anchor.x) * split, y: anchor.y + (target.y - anchor.y) * split)
                drawRing(in: cg, at: p, unit: unit, color: accent)
            }
        }
        // The ⌥ markers and the center, only while no finger runs and the cursor is over the mirror.
        guard optionHeld, trails.isEmpty, let hover, let hoverView = geometry.viewPoint(hover) else { return }
        let spread = rowSpread(at: time)
        if frozenOffset == nil, rowCount == nil, let centerView = geometry.viewPoint(center) {
            cg.saveGState()
            cg.setAlpha(spread)
            Self.drawCrosshair(in: cg, at: centerView, unit: unit)
            cg.restoreGState()
        }
        let points = touchPoints(at: hover).compactMap { geometry.viewPoint($0) }
        // The pair's finger 0 is the cursor, already the touch ring; the row hides the cursor and draws all.
        for (index, point) in points.enumerated() where rowCount != nil || index > 0 {
            let p = spread < 1
                ? CGPoint(x: hoverView.x + (point.x - hoverView.x) * spread, y: hoverView.y + (point.y - hoverView.y) * spread)
                : point
            drawRing(in: cg, at: p, unit: unit, color: accent)
        }
    }

    /// The hover ring, as the touch pointer draws it (not pressed), centered at a view point.
    private func drawRing(in cg: CGContext, at point: CGPoint, unit: Double, color: CGColor) {
        let diameter = TouchTrail.ringDiameter * unit
        let shape = geometry.ringShape?(point) ?? CGAffineTransform(scaleX: diameter, y: diameter)
        let size = TouchPointerPicture.size(shape: shape)
        TouchPointerPicture.draw(
            in: cg,
            rect: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            shape: shape,
            pressed: false,
            color: color
        )
    }

    /// A small plus in a white hairline over a soft shadow, so it reads on any screen.
    private static func drawCrosshair(in cg: CGContext, at point: CGPoint, unit: Double) {
        let arm = 8 * unit
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 2.5 * unit, color: CGColor(gray: 0, alpha: 0.6))
        cg.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        cg.setLineWidth(1.5 * unit)
        cg.setLineCap(.round)
        cg.move(to: CGPoint(x: point.x - arm, y: point.y))
        cg.addLine(to: CGPoint(x: point.x + arm, y: point.y))
        cg.move(to: CGPoint(x: point.x, y: point.y - arm))
        cg.addLine(to: CGPoint(x: point.x, y: point.y + arm))
        cg.strokePath()
        cg.restoreGState()
    }
}

/// Draws the fingers over the mirror and takes the modifier, mouse and trackpad events that make them. It never
/// takes a hit: the surface's own drag keeps the single finger, and steps aside while ⌥ is held.
struct MirrorMultiTouchModifier: ViewModifier {
    let fingers: MirrorMultiTouchFingers
    let geometry: MirrorMultiTouchGeometry
    let sink: MirrorMultiTouchSink

    func body(content: Content) -> some View {
        content
            .overlay { MirrorMultiTouchOverlay(fingers: fingers) }
            .background { MirrorMultiTouchEventView(fingers: fingers, geometry: geometry, sink: sink) }
    }
}

private struct MirrorMultiTouchOverlay: View {
    let fingers: MirrorMultiTouchFingers

    var body: some View {
        let _ = fingers.revision
        TimelineView(.animation(paused: !fingers.isRunning)) { timeline in
            Canvas { context, _ in
                context.withCGContext { cg in
                    fingers.draw(in: cg, at: timeline.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onGeometryChange(for: CGSize.self, of: \.size) { fingers.viewSize = $0 }
    }
}

/// An empty view that never takes a hit and listens (local monitor; events pass through, except ⌥ + 2…5) to
/// ⌥/⇧, the mouse and the trackpad's pinch and rotation, for the fingers of its overlay.
private struct MirrorMultiTouchEventView: NSViewRepresentable {
    let fingers: MirrorMultiTouchFingers
    let geometry: MirrorMultiTouchGeometry
    let sink: MirrorMultiTouchSink

    func makeCoordinator() -> Coordinator { Coordinator(fingers: fingers) }

    func makeNSView(context: Context) -> NSView {
        fingers.geometry = geometry
        fingers.sink = sink
        let view = PassiveView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        fingers.geometry = geometry
        fingers.sink = sink
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.detach() }

    final class PassiveView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Flag changes and mouse moves reach the monitor only when the window asks for them.
            window?.acceptsMouseMovedEvents = true
        }
    }

    @MainActor
    final class Coordinator {
        /// A trackpad pinch/rotation or a wheel zoom in progress: anchored at the cursor (view points).
        struct Pinch {
            var anchor: CGPoint
            var scale = 1.0
            var angle = 0.0
            /// The two trackpad touches' offsets from the anchor (view points); nil falls back to 40 pt apart.
            var offsets: [CGPoint]?
            var wheel = false
            /// ⌥ + 2…5 held when it began: the trackpad / wheel pinches and turns that many fingers, the hand
            /// (`FingertipLayout.hand`) the row shows, instead of the two real trackpad touches.
            var handFingers: Int?
        }

        private let fingers: MirrorMultiTouchFingers
        private weak var view: NSView?
        private var monitor: Any?
        private var pinch: Pinch?
        /// The pump took no pinch: ignore the rest of this trackpad gesture instead of asking at every event.
        private var pinchRejected = false
        /// The trackpad touches of the running gesture, in finger order.
        private var touchIDs: [any NSObjectProtocol] = []
        /// The trackpad touches from the last raw `.gesture` event: `magnify`/`rotate` arrive without them.
        private var liveTouches: Set<NSTouch> = []
        private var wheelTask: Task<Void, Never>?
        private var cursorHidden = false
        /// The digit key of a ⌥ + 2…5 this layer took, until it goes up: its repeats (with ⌥ released too) are
        /// this layer's, never typing on the device.
        private var heldDigitKeyCode: UInt16?

        init(fingers: MirrorMultiTouchFingers) { self.fingers = fingers }

        func attach(to view: NSView) {
            self.view = view
            view.allowedTouchTypes = [.indirect]
            view.wantsRestingTouches = false
            let mask: NSEvent.EventTypeMask = [
                .keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                .magnify, .rotate, .scrollWheel, .gesture,
            ]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
                if consumed { return nil }
                MainActor.assumeIsolated { self?.handle(event) }
                return event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            wheelTask?.cancel()
            pinch = nil
            fingers.cancel()
            showCursor()
        }

        // MARK: Cursor

        /// The pinch's fingers take the cursor's place: hide it (its ring splits in the overlay), back at the end.
        private func hideCursor(at anchor: CGPoint) {
            fingers.cursorFade = (anchor, MirrorTouchClock.now)
            if cursorHidden {
                // ⌥ + 2…5 hid the cursor before the trackpad gesture, and the system shows it again once the
                // gesture starts (the ring stayed through a 3+ finger pinch while the layer
                // counted it hidden; the two-finger pinch, hidden at its start, never did). Hide it again at
                // the start, the count balanced.
                DesktopLog.runtime.debug("Multi-touch cursor hidden again at the pinch's start")
                NSCursor.unhide()
                NSCursor.hide()
            }
            syncCursor()
        }

        private func showCursor() {
            fingers.cursorFade = nil
            syncCursor()
        }

        /// Hidden while a pinch runs or the ⌥ row is over the mirror; `hide`/`unhide` are counted, so only on change.
        private func syncCursor() {
            let hide = pinch != nil || (fingers.rowCount != nil && fingers.hover != nil)
            DesktopLog.runtime.debug(
                "Multi-touch cursor sync hide=\(hide, privacy: .public) wasHidden=\(self.cursorHidden, privacy: .public) pinch=\(self.pinch != nil, privacy: .public) row=\(self.fingers.rowCount ?? 0, privacy: .public) hover=\(self.fingers.hover != nil, privacy: .public)"
            )
            guard hide != cursorHidden else { return }
            if hide { NSCursor.hide() } else { NSCursor.unhide() }
            cursorHidden = hide
        }

        // MARK: Events

        /// The cursor in the view's points (y down), from the screen position so a modifier change has one too.
        private func cursor(in view: NSView, of window: NSWindow) -> CGPoint {
            let inWindow = window.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            return view.convert(inWindow, from: nil)
        }

        /// ⌥ + 2…5 over the mirror picks how many fingers; the key never reaches the device.
        /// While a multi-finger gesture runs (or the trackpad pinches) the key is swallowed: the hand does not change
        /// mid-gesture, and the digit never reaches the device as typing.
        private func handleKey(_ event: NSEvent) -> Bool {
            // `keyCode` raises (an Objective-C exception) on any event but a key's: the monitor also sees the mouse.
            guard event.type == .keyDown || event.type == .keyUp, fingers.sink.isActive() else { return false }
            if let held = heldDigitKeyCode, event.keyCode == held {
                if event.type == .keyUp {
                    heldDigitKeyCode = nil
                    return true
                }
                // A repeat is the held key's; a fresh press (its key-up went to another window) is judged anew.
                if event.type == .keyDown, event.isARepeat { return true }
                heldDigitKeyCode = nil
            }
            guard event.type == .keyDown, let view, event.window === view.window,
                  event.modifierFlags.intersection([.command, .control, .option]) == .option,
                  let key = event.charactersIgnoringModifiers, let count = Int(key), (2 ... 5).contains(count)
            else { return false }
            if fingers.isDragging || pinch != nil {
                DesktopLog.runtime.debug(
                    "Multi-touch key swallowed mid-gesture fingers=\(count, privacy: .public) dragging=\(fingers.isDragging, privacy: .public) pinch=\(pinch != nil, privacy: .public) wheel=\(pinch?.wheel == true, privacy: .public)"
                )
                heldDigitKeyCode = event.keyCode
                return true
            }
            guard fingers.hover != nil, fingers.sink.canTouch() else {
                // Over the mirror (its frame, the background, a screen not taking touches) the shortcut is
                // ignored, never typed on the device; elsewhere in the window it is a key.
                let overMirror = view.window.map { view.bounds.contains(cursor(in: view, of: $0)) } ?? false
                DesktopLog.runtime.debug(
                    "Multi-touch key not a row fingers=\(count, privacy: .public) hover=\(fingers.hover != nil, privacy: .public) canTouch=\(fingers.sink.canTouch(), privacy: .public) overMirror=\(overMirror, privacy: .public)"
                )
                if overMirror { heldDigitKeyCode = event.keyCode }
                return overMirror
            }
            DesktopLog.runtime.debug("Multi-touch row fingers=\(count, privacy: .public)")
            heldDigitKeyCode = event.keyCode
            fingers.rowCount = count
            fingers.frozenOffset = nil
            syncCursor()
            return true
        }

        private func handle(_ event: NSEvent) {
            guard let view, let window = view.window, event.window === window else { return }
            guard fingers.sink.isActive() else {
                // Hidden under the other mirror: drop anything left (it was shown when it began).
                if fingers.isSending || fingers.optionHeld || fingers.hover != nil {
                    fingers.cancel()
                    fingers.optionHeld = false
                    fingers.hover = nil
                    fingers.rowCount = nil
                    syncCursor()
                }
                return
            }
            defer { syncCursor() }
            // Gesture events carry their `NSTouch`es only when a view under the cursor accepts indirect touches;
            // this view never takes a hit, so the window's content view (an ancestor of the mirror) does.
            if let content = window.contentView, !content.allowedTouchTypes.contains(.indirect) {
                content.allowedTouchTypes.insert(.indirect)
                content.wantsRestingTouches = false
            }
            let enabled = fingers.sink.canTouch()
            let flags = event.modifierFlags
            fingers.optionHeld = enabled && MirrorMultiTouchFingers.showsFingers(flags, isDragging: fingers.isDragging)
            fingers.shiftHeld = flags.contains(.shift)

            let point = cursor(in: view, of: window)
            let onScreen = view.bounds.contains(point) ? fingers.geometry.devicePoint(point) : nil
            if let onScreen { fingers.lastDevicePoint = onScreen }
            fingers.hover = onScreen
            // A drag that leaves the screen keeps its last point on it.
            let n = onScreen ?? (fingers.isDragging ? fingers.lastDevicePoint : nil)

            if !fingers.optionHeld {
                fingers.center = CGPoint(x: 0.5, y: 0.5)
                fingers.frozenOffset = nil
                if !fingers.isDragging { fingers.rowCount = nil }
            } else if fingers.rowCount != nil {
                // The row has no mirror: ⇧ changes nothing.
            } else if let n {
                if fingers.shiftHeld {
                    // ⇧ down: keep the pair as it is now and move it as one.
                    if fingers.frozenOffset == nil {
                        let m = fingers.mirror(of: n)
                        fingers.frozenOffset = CGPoint(x: m.x - n.x, y: m.y - n.y)
                    }
                } else if let d = fingers.frozenOffset {
                    // ⇧ up with ⌥ held: the pair's midpoint is the new center.
                    fingers.center = CGPoint(x: n.x + d.x / 2, y: n.y + d.y / 2)
                    fingers.frozenOffset = nil
                }
            }

            switch event.type {
            case .gesture:
                liveTouches = event.touches(matching: .touching, in: nil)
            case .leftMouseDown:
                guard let onScreen, fingers.optionHeld, pinch == nil else {
                    if flags.contains(.option) || fingers.rowCount != nil {
                        DesktopLog.runtime.debug(
                            "Multi-touch click not taken onScreen=\(onScreen != nil, privacy: .public) option=\(flags.contains(.option), privacy: .public) enabled=\(enabled, privacy: .public) pinch=\(pinch != nil, privacy: .public) row=\(fingers.rowCount ?? 0, privacy: .public)"
                        )
                    }
                    return
                }
                // The surface's own drag steps aside while `isDragging`/⌥ claim the pointer.
                fingers.isDragging = fingers.began(
                    fingers.touchPoints(at: onScreen),
                    firstIsPointer: fingers.rowCount == nil
                )
                DesktopLog.runtime.debug(
                    "Multi-touch drag began taken=\(fingers.isDragging, privacy: .public) row=\(fingers.rowCount ?? 0, privacy: .public)"
                )
            case .leftMouseDragged:
                guard fingers.isDragging, let n else { return }
                guard fingers.optionHeld else { finishDrag(at: n); return }
                fingers.moved(fingers.touchPoints(at: n))
            case .leftMouseUp:
                guard fingers.isDragging else { return }
                guard let n else { fingers.cancel(); return }
                finishDrag(at: n)
            case .flagsChanged where fingers.isDragging:
                guard let n else { return }
                guard fingers.optionHeld else { finishDrag(at: n); return }
                fingers.moved(fingers.touchPoints(at: n))
            case .magnify, .rotate:
                handlePinch(event, at: point, inside: onScreen != nil, in: view)
            case .scrollWheel:
                handleWheel(event, at: point, inside: onScreen != nil, in: view)
            default:
                break
            }
        }

        private func finishDrag(at n: CGPoint) {
            DesktopLog.runtime.debug("Multi-touch drag ended")
            fingers.isDragging = false
            fingers.ended(fingers.touchPoints(at: n))
        }

        // MARK: Trackpad

        private func touches(of event: NSEvent) -> Set<NSTouch> {
            let own = event.touches(matching: .touching, in: nil)
            return own.isEmpty ? liveTouches : own
        }

        /// The two touches' offsets from their midpoint, in view points: the trackpad's width spans the mirror
        /// screen's width, the same factor on both axes so the angle and the spacing stay true. y flipped to screen.
        private func trackpadOffsets(_ set: Set<NSTouch>) -> [CGPoint]? {
            guard set.count >= 2 else { return nil }
            if touchIDs.count != 2 {
                touchIDs = set.sorted { $0.normalizedPosition.x < $1.normalizedPosition.x }.prefix(2).map { $0.identity }
            }
            let ordered = touchIDs.compactMap { id in set.first { $0.identity.isEqual(id) } }
            guard ordered.count == 2 else { return nil }
            let device = ordered[0].deviceSize
            guard device.width > 0, device.height > 0 else { return nil }
            let k = fingers.screenViewSize.width / device.width
            let a = ordered[0].normalizedPosition, b = ordered[1].normalizedPosition
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            func offset(_ p: CGPoint) -> CGPoint {
                CGPoint(x: (p.x - mid.x) * device.width * k, y: -(p.y - mid.y) * device.height * k)
            }
            return [offset(a), offset(b)]
        }

        private func handlePinch(_ event: NSEvent, at point: CGPoint, inside: Bool, in view: NSView) {
            if pinch?.wheel == true { return }
            let phase = event.phase
            if phase.contains(.ended) || phase.contains(.cancelled) {
                if let pinch, let points = pinchPoints(pinch) {
                    // The fingers fade out where they are; the real cursor is back at once (a drawn fade-in
                    // blinked against it).
                    fingers.ended(points)
                } else if pinch != nil {
                    fingers.cancel()
                }
                if pinch != nil {
                    DesktopLog.runtime.debug("Multi-touch trackpad pinch ended")
                    pinch = nil
                    showCursor()
                }
                pinchRejected = false
                touchIDs = []
                return
            }
            guard !pinchRejected else { return }
            let set = touches(of: event)
            if pinch == nil {
                guard inside, !fingers.isDragging, fingers.sink.canTouch() else { return }
                touchIDs = []
                var start = Pinch(anchor: point)
                start.handFingers = fingers.rowCount
                start.offsets = trackpadOffsets(set)
                guard let points = pinchPoints(start), fingers.began(points) else {
                    pinchRejected = true
                    return
                }
                pinch = start
                DesktopLog.runtime.debug(
                    "Multi-touch trackpad pinch began type=\(event.type.rawValue, privacy: .public) phase=\(event.phase.rawValue, privacy: .public)"
                )
                hideCursor(at: point)
            }
            guard var current = pinch else { return }
            if event.type == .magnify {
                current.scale = min(8, max(0.2, current.scale * (1 + Double(event.magnification))))
            } else {
                // AppKit's rotation is counterclockwise in degrees; the view is y down.
                current.angle -= Double(event.rotation) * .pi / 180
            }
            if let offsets = trackpadOffsets(set) { current.offsets = offsets }
            pinch = current
            if let points = pinchPoints(current) { fingers.moved(points) }
        }

        // MARK: Wheel

        /// ⌥ + mouse wheel: two fingers apart horizontally around the cursor, the spacing following the wheel.
        private func handleWheel(_ event: NSEvent, at point: CGPoint, inside: Bool, in view: NSView) {
            guard fingers.optionHeld, inside, !fingers.isDragging else { return }
            guard pinch == nil || pinch?.wheel == true else { return }
            guard !event.hasPreciseScrollingDeltas || touches(of: event).isEmpty else { return }
            let delta = Double(event.scrollingDeltaY)
            guard delta != 0 else { return }
            var current = pinch ?? Pinch(anchor: point, wheel: true, handFingers: fingers.rowCount)
            if pinch == nil {
                guard let points = pinchPoints(current), fingers.began(points) else { return }
                pinch = current
                hideCursor(at: point)
            }
            current.scale = min(8, max(0.2, current.scale * exp(max(-10, min(10, delta)) * 0.03)))
            pinch = current
            if let points = pinchPoints(current) { fingers.moved(points) }
            wheelTask?.cancel()
            wheelTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch is CancellationError {
                    return
                } catch {
                    DesktopLog.runtime.debug("Multi-touch wheel wait failed error=\(error: error)")
                    return
                }
                self?.endWheel()
            }
        }

        private func endWheel() {
            guard let current = pinch, current.wheel else { return }
            if let points = pinchPoints(current) { fingers.ended(points) } else { fingers.cancel() }
            pinch = nil
            showCursor()
        }

        /// Two fingers around the anchor, device-normalized: the trackpad touches' offsets, or 40 screen points
        /// from it at scale 1, along the angle. nil when the anchor is no longer on the screen.
        private func pinchPoints(_ pinch: Pinch) -> [CGPoint]? {
            let offsets: [CGPoint]
            if let count = pinch.handFingers {
                // The row's hand, spread by the scale and turned by the angle around the cursor; screen widths
                // to view points on both axes, so the hand keeps its shape.
                let width = fingers.screenViewSize.width
                let rest = FingertipLayout.offsets(fingers: count)
                let radius = rest.map { hypot($0.dx, $0.dy) }.reduce(0, +) / Double(rest.count)
                offsets = FingertipLayout.hand(fingers: count, radius: radius * pinch.scale, turn: pinch.angle).map {
                    CGPoint(x: $0.dx * width, y: $0.dy * width)
                }
            } else if let touchOffsets = pinch.offsets, !pinch.wheel {
                offsets = touchOffsets
            } else {
                let r = 40 * fingers.screenUnit * pinch.scale
                let d = CGPoint(x: cos(pinch.angle) * r, y: sin(pinch.angle) * r)
                offsets = [d, CGPoint(x: -d.x, y: -d.y)]
            }
            let points = offsets.compactMap {
                devicePoint(CGPoint(x: pinch.anchor.x + $0.x, y: pinch.anchor.y + $0.y), from: pinch.anchor)
            }
            return points.count == offsets.count ? points : nil
        }

        /// The device point under a view point; off the screen, the last on-screen point toward it from `anchor`.
        private func devicePoint(_ target: CGPoint, from anchor: CGPoint) -> CGPoint? {
            let geometry = fingers.geometry
            if let direct = geometry.devicePoint(target) { return direct }
            guard var on = geometry.devicePoint(anchor) != nil ? anchor : nil else { return nil }
            var off = target
            for _ in 0 ..< 14 {
                let middle = CGPoint(x: (on.x + off.x) / 2, y: (on.y + off.y) / 2)
                if geometry.devicePoint(middle) != nil { on = middle } else { off = middle }
            }
            return geometry.devicePoint(on)
        }
    }
}
