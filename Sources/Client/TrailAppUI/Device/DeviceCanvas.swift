import SwiftUI
import TrailMirror

/// Space around the parts of the device canvas: above the header, beside the device and under the
/// controls, and between those rows.
public struct DeviceCanvasLayout: Equatable {
    public var spacing: CGFloat
    public var padding: EdgeInsets

    public init(spacing: CGFloat, padding: EdgeInsets) {
        self.spacing = spacing
        self.padding = padding
    }

    /// Space around the header, the mirror and the device controls.
    public static var margin: CGFloat { 16 }
    /// A device in its own window (Device Hub): pills 10 pt under the shell, 12 pt above the edge.
    public static var compactControlsSpacing: CGFloat { 10 }
    public static var compactBottomMargin: CGFloat { 12 }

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

    public var body: some View {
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

                screen
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(Self.canvasSpace))
                    } action: { frame in
                        screenArea = frame
                    }

                // Each pill gates itself on input.
                DeviceControls(model: model) { glass in
                    trailingPills(glass: glass)
                }
                // Every toast, in one place: right above the controls, never over them.
                .overlay(alignment: .top) {
                    CanvasToastHost(toast: model.canvasToast, spacing: layout.spacing)
                }
            }
            .padding(layout.padding)
        }
        .environment(\.mirrorPaused, mirrorPaused)
        .deviceSurfaceDelay(isActive: model.canvasMirrorIsDown, after: DeviceSurfaceTiming.mirrorPauseDelay, isDue: $mirrorPaused)
        .animation(.smooth(duration: 0.3), value: mirrorPaused)
        .coordinateSpace(.named(Self.canvasSpace))
        .animation(
            .easeInOut(duration: FoldMirrorController.fadeDuration),
            value: foldMirror?.threeDOpacity
        )
    }

    /// The app's own pills, then who else uses the device.
    private func trailingPills(glass: Namespace.ID) -> some View {
        HStack(spacing: 8) {
            slots.trailingPills(glass: glass)
            if showsPresencePill, !model.presence.drivers.isEmpty {
                ControlPill(glass: ("presence", glass)) {
                    DevicePresenceButton(presence: model.presence, touches: model.canvasStream?.remoteTouches)
                }
            }
        }
        .animation(.smooth, value: model.presence.drivers.isEmpty)
        // Follows who uses the device while its controls show; nobody once they go.
        .task(id: ObjectIdentifier(model)) { await model.presence.follow() }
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
