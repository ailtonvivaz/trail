import SwiftUI
import TrailMirror

/// Space around the parts of the device canvas: above the header, beside the device and under the
/// controls, and between those rows.
public struct DeviceCanvasLayout: Equatable {
    public var spacing: CGFloat
    public var padding: EdgeInsets
    /// How a window of the device's own draws the canvas; nil in an app's main window.
    public var window: DeviceCanvasWindow?

    public init(spacing: CGFloat, padding: EdgeInsets, window: DeviceCanvasWindow? = nil) {
        self.spacing = spacing
        self.padding = padding
        self.window = window
    }

    /// Space around the header, the mirror and the device controls.
    public static var margin: CGFloat { 16 }
    /// A device in its own window (Device Hub): pills 10 pt under the shell, 12 pt above the edge.
    public static var compactControlsSpacing: CGFloat { 10 }
    public static var compactBottomMargin: CGFloat { 12 }

    /// Beside a 2D shell with hardware buttons: a button's icon (24 pt, its center 22 pt past the
    /// button) reaches about 34 pt past the shell, so the canvas keeps this much on each side or
    /// the icon is cut.
    public static var buttonIconMargin: CGFloat { 36 }

    /// In a window of the device's own: the gap between the device and a pill (the bar over it, the
    /// controls under it).
    public static var pillGap: CGFloat { 10 }
    /// The same on an edge with hardware buttons: their icons (24 pt, up to 34 pt past the body)
    /// fit between the device and the pill with room to spare.
    public static var pillGapWithButtons: CGFloat { 40 }
    /// A window's bar over the device (the Desktop's capsule): 12 pt from the window's edge, as the
    /// controls are from the bottom, and 38 pt tall, as they are.
    public static var windowBarTop: CGFloat { 12 }
    public static var windowBarHeight: CGFloat { 38 }
    /// Past the device's slot, where its button icons still take the pointer.
    public static var buttonRoom: CGFloat { HardwareButtonControlMetrics.buttonRoom }
    /// The device's order against the controls under it. In a window of its own the device is drawn
    /// above them, so its bottom buttons' icons are not cut; while something of the controls reaches
    /// over the device (an open step list, a toast) they are drawn above it, as in a main window.
    public static func shellZIndex(inWindow: Bool, controlsOverDevice: Bool) -> Double {
        inWindow && !controlsOverDevice ? 1 : 0
    }
    /// How long the controls stay above the device after the last thing over it leaves, so a list
    /// closing or a toast leaving does not drop behind the device midway.
    public static var controlsOverDeviceHold: Duration { .milliseconds(600) }
    /// A foldable's see-through window is shaped for the device open, about this wide over tall
    /// (3D body included), so it never resizes on a fold or an unfold.
    public static var foldWindowAspect: CGFloat { 1.4 }

    /// The gaps over and under the device in a window of its own: wider on an edge whose buttons
    /// stick out. A foldable's 3D model brings its buttons to the top edge in most poses and to any
    /// edge once turned, and its window never resizes on a fold: both.
    /// A 2D shell's slot already keeps `verticalButtonRoom` over and under it for those buttons, so
    /// that much of the wide gap is in the slot: the device is the same distance from the pill as a
    /// foldable's model, whose room has none.
    public static func pillGaps(shell: DeviceDrawnShell?, foldable: Bool) -> (top: CGFloat, bottom: CGFloat) {
        let top = foldable || shell?.topButtons == true
        let bottom = foldable || shell?.bottomButtons == true
        let wide = pillGapWithButtons - (foldable ? 0 : shell?.verticalButtonRoom ?? 0)
        return (top ? wide : pillGap, bottom ? wide : pillGap)
    }

    /// Held a quarter turn from how its pose stands (the tent and the laptop stand turned already),
    /// a foldable open is taller than wide: its window turns with it. Orientations are the
    /// protocol's (`landscapeLeft`…), `holding` how the device is held and `stands` its pose's own.
    public static func foldTurned(holding: String?, stands: String?) -> Bool {
        func quarter(_ orientation: String?) -> Int {
            switch orientation {
            case "landscapeLeft": 1
            case "portraitUpsideDown": 2
            case "landscapeRight": 3
            default: 0
            }
        }
        return (quarter(holding) - quarter(stands)) % 2 != 0
    }

    /// The room kept for a foldable open in a see-through window: its shape (`aspect`, width over
    /// height) fitted and centered in `area`, at least `horizontalInset` in from `bounds`' sides.
    public static func foldReservedRect(in area: CGRect, bounds: CGRect, horizontalInset: CGFloat, aspect: CGFloat) -> CGRect {
        let minX = max(area.minX, bounds.minX + horizontalInset)
        let maxX = min(area.maxX, bounds.maxX - horizontalInset)
        let room = CGSize(width: max(0, maxX - minX), height: max(0, area.height))
        let width = min(room.width, room.height * aspect)
        let height = width / max(aspect, 0.01)
        return CGRect(x: (minX + maxX - width) / 2, y: area.midY - height / 2, width: width, height: height)
    }

    /// This layout with at least `margin` on each side.
    public func keepingSides(atLeast margin: CGFloat) -> DeviceCanvasLayout {
        var layout = self
        layout.padding.leading = max(padding.leading, margin)
        layout.padding.trailing = max(padding.trailing, margin)
        return layout
    }

    /// The canvas in an app's main window.
    public static var standard: DeviceCanvasLayout {
        DeviceCanvasLayout(
            spacing: 16,
            padding: EdgeInsets(top: margin, leading: margin, bottom: margin, trailing: margin)
        )
    }

    /// The canvas filling a window of its own, whose title bar already separates it from the top.
    public static var compact: DeviceCanvasLayout {
        DeviceCanvasLayout(
            spacing: compactControlsSpacing,
            padding: EdgeInsets(top: 0, leading: margin, bottom: compactBottomMargin, trailing: margin)
        )
    }
}

/// How a device's own window draws the canvas.
public struct DeviceCanvasWindow: Equatable {
    /// The pointer is away: the controls leave (they materialize out).
    public var controlsHidden: Bool
    /// The window is see-through: the pills use regular glass, readable on any desktop.
    public var regularGlass: Bool
    /// The window draws its bar over the device inside the canvas (`DeviceCanvasSlots.windowBar`).
    public var hasBar: Bool
    /// A see-through window: a foldable open fills the room kept for it at this shape (width over
    /// height), so the window never resizes on a fold. Nil: the 3D model fits the canvas.
    public var foldReservedAspect: CGFloat?
    /// The window is turning with its device: the device's slot is held at this size after the
    /// turn while the window changes around it.
    public var turnSlot: CGSize?
    /// The device's own upright size held through the turn (`HeldDeviceView`): it only turns. Nil
    /// while turning: the slot's, upright.
    public var turnUpright: CGSize?

    public init(
        controlsHidden: Bool = false,
        regularGlass: Bool = false,
        hasBar: Bool = false,
        foldReservedAspect: CGFloat? = nil,
        turnSlot: CGSize? = nil,
        turnUpright: CGSize? = nil
    ) {
        self.controlsHidden = controlsHidden
        self.regularGlass = regularGlass
        self.hasBar = hasBar
        self.foldReservedAspect = foldReservedAspect
        self.turnSlot = turnSlot
        self.turnUpright = turnUpright
    }

    /// The room over the device: the bar and its gap; nothing without a bar (a title bar separates).
    public func topInset(gap: CGFloat) -> CGFloat {
        hasBar ? DeviceCanvasLayout.windowBarTop + DeviceCanvasLayout.windowBarHeight + gap : 0
    }
}

/// One layout for every device state, so the shell never moves or resizes between off,
/// booting and live: the app's header, the device (2D, or 3D over the whole canvas for a
/// foldable) with the ladder's notices, the status pill and the cable notice over it, and the
/// device controls under it. Non-live states put their content on the shell's screen and disable
/// the controls. Both apps draw the device through it; what only one of them has comes in
/// `slots`.
public struct DeviceCanvas<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots
    let layout: DeviceCanvasLayout
    /// Whether who else uses the device shows as its own pill after the controls. Off where the
    /// app shows it elsewhere (the Desktop's app pill in the header).
    let showsPresencePill: Bool
    /// The header and the controls are away: they leave at once and come back late, keeping their room.
    let hidesPills: Bool
    /// The screen area between the header and the controls, in canvas coordinates: the 3D mirror
    /// frames the model there while drawing over the whole canvas.
    @State private var screenArea: CGRect?
    /// The mirror is down long enough to say so: blurred, untouchable, with a notice.
    @State private var mirrorPaused = false
    @State private var controlsOverhang: CGFloat = 0
    /// The controls are drawn above the device: something of theirs is over it, or just was.
    @State private var controlsRaised = false
    /// The pointer over the canvas and what lies under it, in a window of the device's own.
    @State private var hover = MirrorCanvasHover()

    public init(
        model: Model,
        slots: Slots,
        layout: DeviceCanvasLayout = .standard,
        showsPresencePill: Bool = true,
        hidesPills: Bool = false
    ) {
        self.model = model
        self.slots = slots
        self.layout = layout
        self.showsPresencePill = showsPresencePill
        self.hidesPills = hidesPills
    }

    /// The same screen, touches and presence ring without device chrome. A grid owns the
    /// surrounding controls and follows presence for the lifetime of each workspace.
    public var screenOnly: some View {
        BareScreen(model: model, slots: slots)
    }

    private var isLive: Bool { model.showsLiveScreen }

    /// The layout with room beside the shell for its buttons' icons; the 3D model (a foldable)
    /// draws none beside it. A window of the device's own keeps that room beside any device, so
    /// its gaps stay the same whatever is in it.
    private var effectiveLayout: DeviceCanvasLayout {
        if layout.window != nil { return layout.keepingSides(atLeast: DeviceCanvasLayout.buttonIconMargin) }
        guard let frame = model.deviceFrame.frame, !frame.screenGeometry.isFoldable,
              !frame.hardwareButtons.isEmpty else { return layout }
        return layout.keepingSides(atLeast: DeviceCanvasLayout.buttonIconMargin)
    }

    /// The device folds: its 3D model stands in for the 2D shell.
    private var isFoldable: Bool {
        model.canvasFoldDriver != nil
            && (model.screenGeometry?.isFoldable ?? model.deviceFrame.frame?.screenGeometry.isFoldable ?? false)
    }

    public var body: some View {
        let layout = effectiveLayout
        let window = layout.window
        let foldMirror = model.canvasFoldDriver?.mirror
        let gaps = DeviceCanvasLayout.pillGaps(shell: model.drawnShell, foldable: isFoldable)
        let topInset = window?.topInset(gap: gaps.top) ?? 0
        ZStack {
            // A foldable shows in 3D over the whole canvas, so a pose or a turn is never cut by
            // the screen area; the bars and notices sit over it.
            // The cached scene of this device shows before the canvas is live (another one is
            // still letting go), untouchable until it is.
            if let driver = model.canvasFoldDriver, let foldMirror,
               isLive || foldMirror.showsCachedFrame || foldMirror.restsOffline,
               foldMirror.isThreeDMounted {
                foldCanvas(driver: driver, window: window)
                    .opacity(foldMirror.threeDOpacity)
                    // Touching a picture that is not live would act blind.
                    .allowsHitTesting(isLive && foldMirror.threeDOpacity >= 0.5 && !mirrorPaused)
                    .environment(\.mirrorTakesInput, isLive && foldMirror.threeDOpacity >= 0.5 && !mirrorPaused)
            }
            VStack(spacing: layout.spacing) {
                // A window's bar over the device: its room, inside the canvas, so the device's
                // frame reaches over it and the top edge's button icons fit in the gap under it.
                if topInset > 0 {
                    Color.clear.frame(height: max(0, topInset - layout.spacing))
                }
                slots.header()
                    .modifier(PillsAway(away: hidesPills))

                shell(window: window, bottomGap: gaps.bottom)
                    // The bottom edge's button icons draw over the controls under the device, until
                    // the step list or a toast reaches over the device.
                    .zIndex(DeviceCanvasLayout.shellZIndex(inWindow: window != nil, controlsOverDevice: controlsRaised))

                // Each pill gates itself on input; DeviceControls morphs into AgentControlPill in Watch mode.
                DeviceControls(
                    model: model,
                    hasCapture: slots.hasTrailingCapture,
                    isRecording: slots.isRecording,
                    hidden: layout.window?.controlsHidden ?? false
                ) { glass in
                    slots.trailingPills(glass: glass)
                }
                .modifier(PillsAway(away: hidesPills))
                .onPreferenceChange(DeviceControlsOverhang.self) { controlsOverhang = $0 }
                .task(id: controlsOverhang > 0 || model.canvasToast != nil) {
                    if controlsOverhang > 0 || model.canvasToast != nil {
                        controlsRaised = true
                    } else {
                        // Cancelled by the next change: the controls stay raised.
                        guard (try? await Task.sleep(for: DeviceCanvasLayout.controlsOverDeviceHold)) != nil else { return }
                        controlsRaised = false
                    }
                }
                // Follows who controls the device while the canvas is shown, unless the model does.
                .task(id: ObjectIdentifier(model)) {
                    guard !model.followsPresenceItself else { return }
                    await model.presence.follow()
                }
                .task(id: model.canvasStream?.state.acceptsInput == true ? ObjectIdentifier(model) : nil) {
                    guard !model.followsPresenceItself, let touches = model.readerRestrictedTouches else { return }
                    await model.presence.followTouchRestriction(version: model.canvasDevice.runtimeVersion, touches: touches)
                }
                // Every toast, in one place: right above the controls, never over them.
                .overlay(alignment: .top) {
                    CanvasToastHost(toast: model.canvasToast, spacing: layout.spacing + controlsOverhang)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MirrorCanvasHover.space)) } action: { rect in
                    if window != nil { hover.chromeRects["bottom"] = rect }
                }
            }
            .padding(layout.padding)
        }
        // A window of the device's own: the canvas takes the whole window, its content centered, so
        // the bar stays at the window's top while a turn holds the device's slot at its size after.
        .frame(maxWidth: window == nil ? nil : .infinity, maxHeight: window == nil ? nil : .infinity)
        // The window's bar, over the canvas: the top edge's button icons fit in the gap under it,
        // and while they are out it lets them take the pointer.
        .overlay(alignment: .top) {
            if window?.hasBar == true {
                slots.windowBar()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MirrorCanvasHover.space)) } action: {
                        hover.chromeRects["top"] = $0
                    }
                    .onDisappear { hover.chromeRects["top"] = nil }
                    .allowsHitTesting(hover.revealedAbove.isEmpty)
                    .padding(.top, DeviceCanvasLayout.windowBarTop)
            }
        }
        // In a window of the device's own the buttons read the pointer over the whole canvas.
        .onContinuousHover(coordinateSpace: .named(MirrorCanvasHover.space)) { phase in
            guard window != nil else { return }
            switch phase {
            case let .active(location): hover.location = location
            case .ended: hover.location = nil
            }
        }
        .environment(window == nil ? nil : hover)
        .environment(\.heldDeviceUpright, window?.turnUpright ?? window?.turnSlot.map {
            CGSize(width: min($0.width, $0.height), height: max($0.width, $0.height))
        })
        .environment(\.controlPillRegularGlass, layout.window?.regularGlass ?? false)
        .environment(\.mirrorPaused, mirrorPaused)
        .deviceSurfaceDelay(isActive: model.canvasMirrorIsDown, after: DeviceSurfaceTiming.mirrorPauseDelay, isDue: $mirrorPaused)
        .animation(.smooth(duration: 0.3), value: mirrorPaused)
        .coordinateSpace(.named(MirrorCanvasHover.space))
        .animation(
            .easeInOut(duration: FoldMirrorController.fadeDuration),
            value: foldMirror?.threeDOpacity
        )
    }

    /// The device with what the app's own window adds around it. In a window of its own the device
    /// keeps the gap over its controls, and its frame reaches `buttonRoom` past its slot (without
    /// moving it), so its button icons there take the pointer: a view takes it only inside its
    /// ancestors' frames.
    private func shell(window: DeviceCanvasWindow?, bottomGap: CGFloat) -> some View {
        let turnSlot = window?.turnSlot
        let room = window == nil ? 0 : DeviceCanvasLayout.buttonRoom
        let extra = window == nil ? 0 : max(0, bottomGap - layout.spacing)
        let insets = EdgeInsets(top: room, leading: room, bottom: room + extra, trailing: room)
        return screen
            // Turning in its own window: held at its size after the turn while the window changes,
            // laid out at most at that size and less when the canvas is smaller (it spills over), so
            // the pills move with the canvas, not with the turned device.
            .frame(width: turnSlot?.width, height: turnSlot?.height)
            .frame(minWidth: turnSlot == nil ? nil : 0, maxWidth: turnSlot?.width ?? .infinity,
                   minHeight: turnSlot == nil ? nil : 0, maxHeight: turnSlot?.height ?? .infinity)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(MirrorCanvasHover.space))
            } action: { frame in
                screenArea = frame
            }
            .padding(insets)
            .modifier(slots.shellDecoration(CanvasShellContext(shell: model.drawnShell, slotInsets: insets)))
            .padding(-room)
    }

    /// The 3D mirror over the canvas. Turning in a window of its own, it holds one size, a square
    /// the device fits in at any angle centered on the device's slot, so its picture never
    /// stretches while the window changes around it.
    @ViewBuilder
    private func foldCanvas(driver: FoldDeviceDriver, window: DeviceCanvasWindow?) -> some View {
        if let pin = window?.turnSlot, let area = screenArea {
            let side = hypot(pin.width, pin.height)
            FoldMirrorCanvas(
                model: model, slots: slots, driver: driver,
                contentRect: area.offsetBy(dx: side / 2 - area.midX, dy: side / 2 - area.midY),
                isLive: isLive, reservedAspect: window?.foldReservedAspect, reservedPin: pin
            )
            .frame(width: side, height: side)
            .position(x: area.midX, y: area.midY)
        } else {
            FoldMirrorCanvas(
                model: model, slots: slots, driver: driver, contentRect: screenArea, isLive: isLive,
                reservedAspect: window?.foldReservedAspect, reservedPin: nil
            )
        }
    }

    private var screen: some View {
        DeviceMirrorFrame(model: model, slots: slots, isLive: isLive)
            .modifier(ShakeEffect(trigger: model.shakeCount))
            .overlay {
                // Over the device area, 2D or 3D alike, never inside the screen.
                DeviceSurfaceOverlay(model: model, slots: slots, mirrorPaused: mirrorPaused)
            }
            .deviceCanvasStatus(model: model, slots: slots)
    }
}

/// Fades the pills on their own clock, whatever moves the canvas around them.
private struct PillsAway: ViewModifier {
    let away: Bool

    func body(content: Content) -> some View {
        content.animation(away ? .easeOut(duration: 0.1) : .easeOut(duration: 0.2).delay(0.18)) {
            $0.opacity(away ? 0 : 1)
        }
    }
}

extension EnvironmentValues {
    /// The mirror is down (`DeviceCanvas`): the last frame blurs, in 2D and 3D.
    @Entry public var mirrorPaused = false
    /// A window of the device's own turning with it: the device's upright size, held so it keeps
    /// its size and only turns (`HeldDeviceView`).
    @Entry public var heldDeviceUpright: CGSize?
    /// This mirror surface is the one that takes input now. The 2D mirror stays mounted, hidden and
    /// untouchable, under a foldable's 3D one: hit testing keeps its gestures out, but a surface that
    /// listens to the window's events itself (the multi-finger layer) asks this.
    @Entry public var mirrorTakesInput = true
}
