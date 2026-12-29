import AppKit
import SwiftUI
import TrailAppUI
import TrailMirror

/// The capsule over the device, as wide as the shell up to `maxWidth`: the device's name and system,
/// back to the main window and `⋯`. No traffic lights: closing a detached window is going back to the
/// main one (the button beside the name, or ⌘W). The name and the empty middle drag the window.
struct DetachedCapsuleBar: View {
    @Bindable var workspace: DeviceWorkspaceController
    let chrome: DetachedChromeModel
    let onReattach: () -> Void
    @State private var width: CGFloat = 0
    @Namespace private var glass
    @Environment(MirrorCanvasHover.self) private var canvasHover: MirrorCanvasHover?

    /// Narrower than this, back to the main window folds into `⋯`. The name never leaves: it only truncates.
    static let compactWidth: CGFloat = 260
    /// As wide as the shell up to this: a phone upright keeps it shell-wide, a wide device (held
    /// sideways, a tablet, a foldable open) gets it centered.
    static let maxWidth: CGFloat = 420
    /// The same margins as the controls at the bottom: 12 pt from the window's edge and its gap from
    /// the device. The title bar under it is hidden (no buttons, no title), so the capsule's buttons
    /// take the clicks there.
    static var top: CGFloat { DeviceCanvasLayout.windowBarTop }
    /// The bottom pills' height: 30 pt controls and 4 pt of glass around them.
    static var height: CGFloat { DeviceCanvasLayout.windowBarHeight }
    /// Where the device starts: under the capsule and its gap, wider when that edge has buttons.
    static func deviceTop(gap: CGFloat) -> CGFloat { top + height + gap }

    private var compact: Bool { width > 0 && width < Self.compactWidth }

    var body: some View {
        // Comes and goes as material, as the presence pill does: the glass materializes in and out.
        GlassEffectContainer(spacing: 8) {
            if chrome.shown {
                ControlPill(glass: ("detachedCapsule", glass)) {
                    // The name and the empty middle drag the window; the buttons beside them do not.
                    HStack(spacing: 0) {
                        DetachedTitle(workspace: workspace, compact: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 12)
                    // The pill's 30 pt row, so the whole height of the middle drags.
                    .frame(height: 30)
                    .contentShape(.rect)
                    // Its drag area takes the click before any view drawn over it, so it goes away
                    // while the top edge's button icons are out.
                    .modifier(CapsuleWindowDrag(enabled: canvasHover?.revealedAbove.isEmpty ?? true))
                    .layoutPriority(-1)
                    if width >= 336 { DeviceCaptureControls(workspace: workspace) }
                    if !compact {
                        Button("window.attach", symbol: "trail.attach-window", action: onReattach)
                            .labelStyle(.iconOnly)
                            .help(Text("window.attach_help"))
                    }
                    DeviceActionsMenu(
                        workspace: workspace,
                        menuCaptures: width < 336,
                        onReattach: compact ? onReattach : nil,
                        windowPreferences: chrome.preferences
                    )
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .environment(\.controlPillMaterializes, true)
        .environment(\.controlPillRegularGlass, true)
        .frame(height: Self.height)
    }
}

/// The capsule's middle drags the window, unless the top edge's button icons are out over it.
private struct CapsuleWindowDrag: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.gesture(WindowDragGesture())
        } else {
            content
        }
    }
}

/// The device's name and system. In the background style it sits at the title bar's leading edge,
/// where the traffic lights were; never hidden, only truncated. It takes no hits: a press on it drags
/// the window, as on a title.
struct DetachedTitle: View {
    let workspace: DeviceWorkspaceController
    /// The capsule's smaller type, against the title bar's.
    var compact = false

    static let leading: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(workspace.device.name)
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
            if let start = workspace.captureLibrary?.recordingStartedAt(deviceID: workspace.device.id) {
                HStack(spacing: 4) {
                    Image(symbol: "trail.record")
                    Text(timerInterval: start ... .distantFuture, countsDown: false)
                        .monospacedDigit().fixedSize()
                }
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .foregroundStyle(.red)
                .accessibilityLabel(Text("captures.recording"))
            } else if let runtime = workspace.device.runtimeDisplayName, !runtime.isEmpty {
                Text(runtime)
                    .font(.system(size: compact ? 10 : 11))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// What a device's own window adds around its device (`DeviceCanvasSlots.shellDecoration`): the 2D
/// shell moves the window; in a see-through window, the strips beside it keep the pointer and its
/// corners resize the window. The decorated view is the device's slot padded past it
/// (`CanvasShellContext.slotInsets`), so the corners hanging past the device take the pointer.
struct DetachedShellDecoration: ViewModifier {
    let chrome: DetachedChromeModel?
    let shell: CanvasShellContext
    @Environment(MirrorCanvasHover.self) private var canvasHover: MirrorCanvasHover?
    /// This view's frame in the canvas, to bring what the canvas publishes into it.
    @State private var canvasFrame: CGRect = .zero

    func body(content: Content) -> some View {
        if let chrome {
            content
                // Behind the device, never around it: a window drag on a parent takes the clicks of
                // everything inside (side buttons, screen). The shell's artwork takes no hits, so a
                // press on the bezel falls through to this layer and moves the window.
                // A foldable has no drawn shell: its 3D scene lies under this view and takes the touches
                // and the hinge drags, so a layer here would swallow them.
                .background {
                    if shell.shell != nil {
                        Color.clear.contentShape(.rect).gesture(WindowDragGesture())
                            .padding(shell.slotInsets)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if chrome.transparent {
                        GeometryReader { proxy in
                            let slot = shell.slot(in: proxy.size)
                            if let drawn = shell.shell {
                                let rect = drawn.shellRect(in: slot.size).offsetBy(dx: slot.minX, dy: slot.minY)
                                // A see-through window lets the pointer through wherever nothing draws:
                                // the strips beside the shell (side buttons' hover and their icons, the
                                // gaps over and under it) get an all-but-clear fill, so they keep it.
                                Color.pointerCatcher
                                    .frame(width: rect.width + DeviceCanvasLayout.buttonIconMargin * 2,
                                           height: rect.height + gapRoom(drawn))
                                    .position(x: rect.midX, y: rect.midY)
                                    .allowsHitTesting(false)
                            }
                            DetachedResizeCorners(points: cornerPoints(slot: slot, size: proxy.size),
                                                  screen: screenCutout, outward: shell.shell == nil)
                        }
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MirrorCanvasHover.space)) } action: {
                    canvasFrame = $0
                }
                // The capsule is as wide as the device.
                .onGeometryChange(for: CGFloat.self) { [drawn = shell.shell, shell] in
                    drawn?.shellRect(in: shell.slot(in: $0.size).size).width ?? 0
                } action: { width in
                    chrome.shellWidth = width
                }
                // A turn holds the slot as laid out.
                .onGeometryChange(for: CGSize.self) { [shell] in shell.slot(in: $0.size).size } action: { size in
                    chrome.slotSize = size
                }
        } else {
            content
        }
    }

    /// The gaps over and under the shell on an edge with buttons, where their icons stand.
    private func gapRoom(_ drawn: DeviceDrawnShell) -> CGFloat {
        (drawn.topButtons ? DeviceCanvasLayout.pillGapWithButtons : 0)
            + (drawn.bottomButtons ? DeviceCanvasLayout.pillGapWithButtons : 0)
    }

    /// The device's corners in this view: the 2D body as drawn (the frame keeps room past it for the
    /// caps), else the 3D model's farthest points, which follow its pose.
    private func cornerPoints(slot: CGRect, size: CGSize) -> [MirrorCanvasCorner: CGPoint] {
        if shell.shell == nil {
            return canvasHover?.foldDeviceCorners?.mapValues {
                CGPoint(x: $0.x - canvasFrame.minX, y: $0.y - canvasFrame.minY)
            } ?? [:]
        }
        let body: CGRect
        if let area = canvasHover?.bodyArea {
            body = area.offsetBy(dx: -canvasFrame.minX, dy: -canvasFrame.minY)
        } else if let drawn = shell.shell {
            body = drawn.shellRect(in: slot.size).offsetBy(dx: slot.minX, dy: slot.minY)
        } else {
            return [:]
        }
        return [
            .topLeading: CGPoint(x: body.minX, y: body.minY), .topTrailing: CGPoint(x: body.maxX, y: body.minY),
            .bottomLeading: CGPoint(x: body.minX, y: body.maxY), .bottomTrailing: CGPoint(x: body.maxX, y: body.maxY),
        ]
    }

    /// The 2D screen in this view, cut out of the corners.
    private var screenCutout: MirrorCanvasHover.ScreenArea? {
        guard shell.shell != nil, let area = canvasHover?.screenArea else { return nil }
        return MirrorCanvasHover.ScreenArea(rect: area.rect.offsetBy(dx: -canvasFrame.minX, dy: -canvasFrame.minY),
                                            radius: area.radius)
    }
}

/// A see-through detached window has no edge to grab: its frame lies in the transparent margin,
/// where the pointer goes to the window behind. The device's corners resize it instead, keeping its
/// shape, with the opposite corner held still (as dragging a window's corner does). Only the device's
/// room scales; the margins around it stay (`DetachedDeviceWindow.fixedMargins`).
private struct DetachedResizeCorners: View {
    /// The device's corners in this view.
    let points: [MirrorCanvasCorner: CGPoint]
    /// The device's screen in this view: a corner is centered on the device's corner and cut around
    /// it, so it takes the bezel and the outside but never a gesture on the screen.
    let screen: MirrorCanvasHover.ScreenArea?
    /// No screen to cut out (a 3D model): the corner stands wholly outside the device's corner.
    let outward: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(MirrorCanvasCorner.allCases, id: \.self) { corner in
                if let point = points[corner] {
                    let shift = outward ? ResizeCorner.side / 2 : 0
                    let center = CGPoint(x: point.x + (corner.leading ? -1 : 1) * shift,
                                         y: point.y + (corner.top ? -1 : 1) * shift)
                    ResizeCorner(corner: corner, cutout: screen.map { area in
                        MirrorCanvasHover.ScreenArea(
                            rect: area.rect.offsetBy(dx: ResizeCorner.side / 2 - center.x,
                                                     dy: ResizeCorner.side / 2 - center.y),
                            radius: area.radius
                        )
                    })
                    .position(center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// A resize corner's square less the device's screen.
    private struct CornerSquare: Shape {
        let cutout: MirrorCanvasHover.ScreenArea?

        func path(in rect: CGRect) -> Path {
            let square = Path(rect)
            guard let cutout else { return square }
            return square.subtracting(Path(roundedRect: cutout.rect, cornerRadius: cutout.radius, style: .continuous))
        }
    }

    private struct ResizeCorner: View {
        let corner: MirrorCanvasCorner
        /// The screen in this square's own space, cut out of it.
        let cutout: MirrorCanvasHover.ScreenArea?
        @State private var window: NSWindow?
        @State private var start: (frame: NSRect, mouse: NSPoint)?

        /// Centered on the device's corner.
        static let side: CGFloat = 44

        private var pointer: FrameResizePosition {
            switch corner {
            case .topLeading: .topLeading
            case .topTrailing: .topTrailing
            case .bottomLeading: .bottomLeading
            case .bottomTrailing: .bottomTrailing
            }
        }

        var body: some View {
            let shape = CornerSquare(cutout: cutout)
            // The shape before any offset: the pointer is taken where the square is drawn.
            shape
                .fill(Color.pointerCatcher)
                .frame(width: Self.side, height: Self.side)
                .contentShape(shape)
                .pointerStyle(.frameResize(position: pointer))
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { _ in resize() }
                        .onEnded { _ in start = nil }
                )
                .background(DetachedWindowReader(window: $window))
                .accessibilityHidden(true)
        }

        /// From the screen's own pointer: the window moves under the gesture while it resizes.
        private func resize() {
            guard let window else { return }
            let mouse = NSEvent.mouseLocation
            if start == nil { start = (window.frame, mouse) }
            guard let start else { return }
            let dx = mouse.x - start.mouse.x, dy = mouse.y - start.mouse.y
            let frame = start.frame
            let margins = (window as? DetachedDeviceWindow)?.fixedMargins ?? .zero
            let inner = CGSize(width: max(1, frame.width - margins.width), height: max(1, frame.height - margins.height))
            // Growth along each axis, outward from the corner (screen y grows upward).
            let widthRatio = (inner.width + (corner.leading ? -dx : dx)) / inner.width
            let heightRatio = (inner.height + (corner.top ? dy : -dy)) / inner.height
            let ratio = abs(widthRatio - 1) > abs(heightRatio - 1) ? widthRatio : heightRatio
            let size = DetachedWindowZoom.scaledSize(
                frame.size, by: ratio, margins: margins,
                floor: (window as? DetachedDeviceWindow)?.scaleFloor ?? window.minSize,
                ceiling: window.screen?.visibleFrame.size
            )
            let origin = NSPoint(x: corner.leading ? frame.maxX - size.width : frame.minX,
                                 y: corner.top ? frame.minY : frame.maxY - size.height)
            window.setFrame(NSRect(origin: origin, size: size), display: true)
        }
    }
}

extension Color {
    /// The least a see-through window can draw and still keep the pointer: the window server lets it
    /// through a fully clear pixel. 1.5 of 255, too faint to see over any wallpaper.
    static let pointerCatcher = Color.black.opacity(1.5 / 255)
}

/// The window the view is in, once it has one.
private struct DetachedWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> NSView { ReaderView(window: $window) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class ReaderView: NSView {
        let binding: Binding<NSWindow?>
        init(window: Binding<NSWindow?>) {
            binding = window
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [binding] in binding.wrappedValue = window }
        }
    }
}
