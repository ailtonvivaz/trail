import AppKit
import SwiftUI
import TrailAppUI

/// The capsule over the device, as wide as the shell: the device's name and system, back to the main
/// window and `⋯`. No traffic lights: closing a detached window is going back to the main one (the
/// button beside the name, or ⌘W). The name and the empty middle drag the window.
struct DetachedCapsuleBar: View {
    @Bindable var workspace: DeviceWorkspaceController
    let chrome: DetachedChromeModel
    let onReattach: () -> Void
    @State private var width: CGFloat = 0
    @Namespace private var glass

    /// Narrower than this, back to the main window folds into `⋯`. The name never leaves: it only truncates.
    static let compactWidth: CGFloat = 100
    /// Below the native title bar's 28 pt, which would take the clicks.
    static let top: CGFloat = 30
    /// The bottom pills' height: 30 pt controls and 4 pt of glass around them.
    static let height: CGFloat = 38
    /// Where the device starts: under the capsule and a 6 pt gap.
    static let deviceTop: CGFloat = top + height + 6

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
                    .gesture(WindowDragGesture())
                    .layoutPriority(-1)
                    if !compact {
                        Button("window.attach", systemImage: "pip.exit", action: onReattach)
                            .labelStyle(.iconOnly)
                            .help(Text("window.attach_help"))
                    }
                    DeviceActionsMenu(
                        workspace: workspace,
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
            if let runtime = workspace.device.runtimeDisplayName, !runtime.isEmpty {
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

/// What a device's own window adds around its 2D device (`DeviceCanvasSlots.shellDecoration`): the
/// shell moves the window; in a see-through window, the strips beside it keep the pointer and its
/// corners resize the window.
struct DetachedShellDecoration: ViewModifier {
    let chrome: DetachedChromeModel?
    let shell: CanvasShellContext

    func body(content: Content) -> some View {
        if let chrome {
            content
                // Behind the device, never around it: a window drag on a parent takes the clicks of
                // everything inside (side buttons, screen). The shell's artwork takes no hits, so a
                // press on the bezel falls through to this layer and moves the window.
                .background {
                    Color.clear.contentShape(.rect).gesture(WindowDragGesture())
                }
                // A see-through window lets the pointer through wherever nothing draws: the strips
                // beside the shell (side buttons' hover and their icons) get a 2% fill, so they keep it.
                .background {
                    if chrome.transparent {
                        Color.black.opacity(0.02)
                            .padding(.horizontal, -DeviceCanvasLayout.buttonIconMargin)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if chrome.transparent {
                        DetachedResizeCorners(inset: shell.inset)
                    }
                }
                // The width past the buttons' room: measured with it, so a change of the room alone
                // (it resolves after the first layout) moves the capsule too.
                .onGeometryChange(for: CGFloat.self) { [inset = shell.inset.width] in
                    max(0, $0.size.width - inset * 2)
                } action: { width in
                    chrome.shellWidth = width
                }
        } else {
            content
        }
    }
}

/// A see-through detached window has no edge to grab: its frame lies in the transparent margin,
/// where the pointer goes to the window behind. The device's corners resize it instead, keeping its
/// shape, with the opposite corner held still (as dragging a window's corner does).
private struct DetachedResizeCorners: View {
    /// Where the shell's edge is inside the view.
    let inset: CGSize

    var body: some View {
        ZStack {
            ForEach(Corner.allCases, id: \.self) { corner in
                ResizeCorner(corner: corner)
                    .padding(.horizontal, inset.width)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
            }
        }
    }

    enum Corner: CaseIterable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing

        var alignment: Alignment {
            switch self {
            case .topLeading: .topLeading
            case .topTrailing: .topTrailing
            case .bottomLeading: .bottomLeading
            case .bottomTrailing: .bottomTrailing
            }
        }

        var pointer: FrameResizePosition {
            switch self {
            case .topLeading: .topLeading
            case .topTrailing: .topTrailing
            case .bottomLeading: .bottomLeading
            case .bottomTrailing: .bottomTrailing
            }
        }

        var leading: Bool { self == .topLeading || self == .bottomLeading }
        var top: Bool { self == .topLeading || self == .topTrailing }
    }

    private struct ResizeCorner: View {
        let corner: Corner
        @State private var window: NSWindow?
        @State private var start: (frame: NSRect, mouse: NSPoint)?

        /// Square over the corner, half on the bezel and half past it.
        private static let side: CGFloat = 28

        var body: some View {
            // 2%: a fully clear pixel would let the pointer through to the window behind.
            Color.black.opacity(0.02)
                .frame(width: Self.side, height: Self.side)
                .offset(x: corner.leading ? -Self.side / 2 : Self.side / 2,
                        y: corner.top ? -Self.side / 2 : Self.side / 2)
                .contentShape(.rect)
                .pointerStyle(.frameResize(position: corner.pointer))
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
            // Growth along each axis, outward from the corner (screen y grows upward).
            let widthRatio = (frame.width + (corner.leading ? -dx : dx)) / frame.width
            let heightRatio = (frame.height + (corner.top ? dy : -dy)) / frame.height
            var ratio = abs(widthRatio - 1) > abs(heightRatio - 1) ? widthRatio : heightRatio
            let minimum = window.minSize
            ratio = max(ratio, minimum.width / frame.width, minimum.height / frame.height)
            if let area = window.screen?.visibleFrame {
                ratio = min(ratio, area.width / frame.width, area.height / frame.height)
            }
            let size = NSSize(width: (frame.width * ratio).rounded(), height: (frame.height * ratio).rounded())
            let origin = NSPoint(x: corner.leading ? frame.maxX - size.width : frame.minX,
                                 y: corner.top ? frame.minY : frame.maxY - size.height)
            window.setFrame(NSRect(origin: origin, size: size), display: true)
        }
    }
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
