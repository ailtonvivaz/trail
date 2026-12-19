import SwiftUI
import TrailMirror

/// Space around the parts of the device canvas: above the header, beside the device and under the
/// controls, and between those rows.
public struct DeviceCanvasLayout: Equatable {
    public var spacing: CGFloat
    public var padding: EdgeInsets
    /// A window with no title bar or background of its own around the device: the device takes
    /// the height that fits it and the controls sit right under it.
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
    /// the icon is cut (`speaker.plus` showed only its "+").
    public static var buttonIconMargin: CGFloat { 36 }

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

    public init(controlsHidden: Bool = false, regularGlass: Bool = false) {
        self.controlsHidden = controlsHidden
        self.regularGlass = regularGlass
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
    /// The screen area between the header and the controls, in canvas coordinates: the 3D mirror
    /// frames the model there while drawing over the whole canvas.
    @State private var screenArea: CGRect?
    /// The mirror is down long enough to say so: blurred, untouchable, with a notice.
    @State private var mirrorPaused = false
    @State private var controlsOverhang: CGFloat = 0

    private static var canvasSpace: String { "deviceCanvas" }

    public init(
        model: Model,
        slots: Slots,
        layout: DeviceCanvasLayout = .standard,
        showsPresencePill: Bool = true
    ) {
        self.model = model
        self.slots = slots
        self.layout = layout
        self.showsPresencePill = showsPresencePill
    }

    private var isLive: Bool { model.showsLiveScreen }
    /// A foldable's 3D model fills the canvas, so the device has no height of its own to fit.
    private var showsThreeD: Bool { model.canvasFoldDriver?.mirror.isThreeDMounted == true }

    /// The layout with room beside the shell for its buttons' icons; the 3D model (a foldable)
    /// draws none beside it.
    private var effectiveLayout: DeviceCanvasLayout {
        guard let frame = model.deviceFrame.frame, !frame.screenGeometry.isFoldable,
              !frame.hardwareButtons.isEmpty else { return layout }
        return layout.keepingSides(atLeast: DeviceCanvasLayout.buttonIconMargin)
    }

    public var body: some View {
        let layout = effectiveLayout
        let foldMirror = model.canvasFoldDriver?.mirror
        ZStack {
            // A foldable shows in 3D over the whole canvas, so a pose or a turn is never cut by
            // the screen area; the bars and notices sit over it.
            // The cached scene of this device shows before the canvas is live (another one is
            // still letting go), untouchable until it is.
            if let driver = model.canvasFoldDriver, let foldMirror,
               isLive || foldMirror.showsCachedFrame || foldMirror.restsOffline,
               foldMirror.isThreeDMounted {
                FoldMirrorCanvas(model: model, slots: slots, driver: driver, contentRect: screenArea, isLive: isLive)
                    .opacity(foldMirror.threeDOpacity)
                    // Touching a picture that is not live would act blind.
                    .allowsHitTesting(isLive && foldMirror.threeDOpacity >= 0.5 && !mirrorPaused)
                    .environment(\.mirrorTakesInput, isLive && foldMirror.threeDOpacity >= 0.5 && !mirrorPaused)
            }
            VStack(spacing: layout.spacing) {
                slots.header()

                shell
                    .frame(maxWidth: .infinity, maxHeight: layout.window == nil || showsThreeD ? .infinity : nil)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.canvasSpace))
                    } action: { frame in
                        screenArea = frame
                    }

                // Each pill gates itself on input; DeviceControls morphs into AgentControlPill in Watch mode.
                DeviceControls(
                    model: model,
                    hasCapture: slots.hasTrailingCapture,
                    isRecording: slots.isRecording,
                    hidden: layout.window?.controlsHidden ?? false
                ) { glass in
                    slots.trailingPills(glass: glass)
                }
                .onPreferenceChange(DeviceControlsOverhang.self) { controlsOverhang = $0 }
                // Follows who controls the device while the canvas is shown.
                .task(id: ObjectIdentifier(model)) { await model.presence.follow() }
                .task(id: model.canvasStream?.state.acceptsInput == true ? ObjectIdentifier(model) : nil) {
                    let device = model.canvasDevice
                    guard device.platform == .ios, !device.isPhysical,
                          let stream = model.canvasStream, stream.state.acceptsInput else { return }
                    await model.presence.followTouchRestriction(version: device.runtimeVersion, touches: stream.remoteTouches)
                }
                // Every toast, in one place: right above the controls, never over them.
                .overlay(alignment: .top) {
                    CanvasToastHost(toast: model.canvasToast, spacing: layout.spacing + controlsOverhang)
                }
            }
            .padding(layout.padding)
            // The device keeps its fitted height: what is left over goes under the controls.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: layout.window != nil && !showsThreeD ? .top : .center)
        }
        .environment(\.controlPillRegularGlass, layout.window?.regularGlass ?? false)
        .environment(\.mirrorPaused, mirrorPaused)
        .deviceSurfaceDelay(isActive: model.canvasMirrorIsDown, after: DeviceSurfaceTiming.mirrorPauseDelay, isDue: $mirrorPaused)
        .animation(.smooth(duration: 0.3), value: mirrorPaused)
        .coordinateSpace(.named(Self.canvasSpace))
        .animation(
            .easeInOut(duration: FoldMirrorController.fadeDuration),
            value: foldMirror?.threeDOpacity
        )
    }

    /// The device with what the app's own window adds around it.
    @ViewBuilder
    private var shell: some View {
        let drawn = model.drawnShell
        let fitted = layout.window != nil && !showsThreeD ? drawn : nil
        let fit: AnyLayout = fitted.map { AnyLayout(DeviceShellFit(aspect: $0.aspect, buttonRoom: $0.buttonRoom)) }
            ?? AnyLayout(ZStackLayout())
        fit {
            screen
        }
            .modifier(slots.shellDecoration(CanvasShellContext(
                aspect: drawn?.aspect,
                inset: drawn?.inset(in: screenArea?.size ?? .zero) ?? .zero
            )))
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

extension EnvironmentValues {
    /// The mirror is down (`DeviceCanvas`): the last frame blurs, in 2D and 3D.
    @Entry public var mirrorPaused = false
    /// This mirror surface is the one that takes input now. The 2D mirror stays mounted, hidden and
    /// untouchable, under a foldable's 3D one: hit testing keeps its gestures out, but a surface that
    /// listens to the window's events itself (the multi-finger layer) asks this.
    @Entry public var mirrorTakesInput = true
}
