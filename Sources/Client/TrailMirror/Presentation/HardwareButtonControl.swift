import SwiftUI
import TrailClient

/// Where the pointer is over a mirror, in its local space. Only the views that read it update
/// when it moves: a pointer move never re-renders the shell or the live screen.
@MainActor
@Observable
public final class MirrorPointer {
    public var location: CGPoint?

    public init() {}
}

/// The pointer over a whole device canvas in a window of the device's own, in the canvas's named
/// space (`space`), with what lies there: the window's pills, the buttons out over them, and where
/// the device's screen and corners are drawn. The hardware buttons read the pointer here, so their
/// icons keep it past the device's own view (in the gap between the device and a pill), and a pill
/// under the pointer wins over the buttons. Nil in an app's main window.
@MainActor
@Observable
public final class MirrorCanvasHover {
    public nonisolated static let space = "deviceCanvas"

    public var location: CGPoint?
    /// Buttons out on the device's bottom and top edges as seen on screen (by raw value): the pill
    /// over the device lets their icons take the pointer.
    public var revealedBelow: Set<String> = []
    public var revealedAbove: Set<String> = []
    /// The window's pills (its bar over the device, the controls under it), by area: a pill under
    /// the pointer takes it, whatever is drawn over it.
    public var chromeRects: [String: CGRect] = [:]
    /// Where each button's icon sits in its control's space, and the way it faces.
    public var iconSpots: [String: IconSpot] = [:]
    /// The 2D device's screen as drawn now: a resize corner never takes it.
    public var screenArea: ScreenArea?
    /// The 2D device's body as drawn now (its frame less the room the caps slide out into).
    public var bodyArea: CGRect?
    /// A 3D model's corners as drawn now (the outline's farthest point toward each corner).
    public var foldDeviceCorners: [MirrorCanvasCorner: CGPoint]?

    public init() {}

    /// The pointer is on one of the window's pills.
    public var overChrome: Bool {
        guard let location else { return false }
        return chromeRects.values.contains { $0.contains(location) }
    }

    public struct ScreenArea: Equatable, Sendable {
        public var rect: CGRect
        public var radius: CGFloat

        public init(rect: CGRect, radius: CGFloat) {
            self.rect = rect
            self.radius = radius
        }
    }

    public struct IconSpot: Equatable, Sendable {
        public var rect: CGRect
        public var outward: CGVector
    }
}

/// A corner of the device as drawn on a canvas.
public enum MirrorCanvasCorner: CaseIterable, Hashable, Sendable {
    case topLeading, topTrailing, bottomLeading, bottomTrailing

    public var leading: Bool { self == .topLeading || self == .bottomLeading }
    public var top: Bool { self == .topLeading || self == .topTrailing }

    /// The corner of `points` farthest toward this corner.
    public func farthest(of points: [CGPoint]) -> CGPoint? {
        let sx: CGFloat = leading ? -1 : 1, sy: CGFloat = top ? -1 : 1
        return points.max { sx * $0.x + sy * $0.y < sx * $1.x + sy * $1.y }
    }
}

/// What a hardware button on a mirror is doing, for whoever draws its cap.
public enum HardwareButtonControlState: Equatable, Sendable {
    case rest
    /// The pointer is near: the cap slides out of the body.
    case revealed
    /// Held down.
    case pressed
}

/// The strip outside one device edge where the pointer brings that edge's buttons out: along the
/// whole edge, from `edge` outward.
public struct HardwareButtonHoverBand: Equatable, Sendable {
    /// Away from the device, one point long.
    public let normal: CGVector
    public let tangent: CGVector
    /// Where the strip starts along `normal`.
    public let edge: CGFloat
    /// The edge's extent along `tangent`.
    public let low: CGFloat
    public let high: CGFloat

    public init(normal: CGVector, edge: CGFloat, low: CGFloat, high: CGFloat) {
        self.normal = normal
        self.tangent = CGVector(dx: -normal.dy, dy: normal.dx)
        self.edge = edge
        self.low = low
        self.high = high
    }

    /// The band of a button at `rect` facing `outward`: from the button's base (its side against
    /// the body) or, for a cap the body hides, from where the outline stands beside it.
    public init?(rect: CGRect, outward: CGVector, outline: [CGPoint], fromBase: Bool) {
        let tangent = CGVector(dx: -outward.dy, dy: outward.dx)
        let tangents = outline.map { Self.projection($0, tangent) }
        let base = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)]
            .map { Self.projection($0, outward) }.min()
        guard let edge = fromBase ? base : Self.localEdge(of: outline, beside: rect, outward: outward),
              let low = tangents.min(), let high = tangents.max()
        else { return nil }
        self.init(normal: outward, edge: edge, low: low, high: high)
    }

    /// Whether `point` is in the strip, up to `depth` out of the edge. Never over the device.
    public func contains(_ point: CGPoint, depth: CGFloat) -> Bool {
        let along = Self.projection(point, tangent)
        let outside = Self.projection(point, normal) - edge
        return along >= low && along <= high && outside >= 0 && outside <= depth
    }

    public static func projection(_ point: CGPoint, _ axis: CGVector) -> CGFloat {
        point.x * axis.dx + point.y * axis.dy
    }

    /// How far the device reaches along `outward` beside `rect` (the outline's points level with
    /// it), not anywhere: in perspective a nearer part of the body stands farther out elsewhere.
    public static func localEdge(of outline: [CGPoint], beside rect: CGRect, outward: CGVector) -> CGFloat? {
        let tangent = CGVector(dx: -outward.dy, dy: outward.dx)
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)]
        let span = corners.map { projection($0, tangent) }
        let margin: CGFloat = 24
        let low = (span.min() ?? 0) - margin, high = (span.max() ?? 0) + margin
        let beside = outline.filter { (low ... high).contains(projection($0, tangent)) }
        return (beside.isEmpty ? outline : beside).map { projection($0, outward) }.max()
    }
}

extension HardwareButtonHoverBand {
    /// A button the hover strips are made from: where it is, its way out, and whether the strip
    /// starts at its base (its cap shows) or at the outline beside it.
    public struct Source {
        public let rect: CGRect
        public let outward: CGVector
        public let fromBase: Bool

        public init(rect: CGRect, outward: CGVector, fromBase: Bool) {
            self.rect = rect
            self.outward = outward
            self.fromBase = fromBase
        }
    }

    /// One hover strip per device edge, 2D and 3D alike: from
    /// its buttons' innermost base, it brings out every button on that edge (each button takes
    /// the strip whose `normal` is its own way out). Keyed by the edge's axis.
    public static func axisBands(_ buttons: [Source], outline: [CGPoint]) -> [Axis: [HardwareButtonHoverBand]] {
        var edges: [EdgeKey: [HardwareButtonHoverBand]] = [:]
        for button in buttons {
            guard let band = HardwareButtonHoverBand(
                rect: button.rect, outward: button.outward, outline: outline, fromBase: button.fromBase
            ) else { continue }
            edges[EdgeKey(dx: button.outward.dx, dy: button.outward.dy), default: []].append(band)
        }
        var axes: [Axis: [HardwareButtonHoverBand]] = [:]
        for bands in edges.values {
            guard let first = bands.first else { continue }
            let edge = bands.map(\.edge).min() ?? first.edge
            axes[axis(of: first.normal), default: []].append(
                HardwareButtonHoverBand(normal: first.normal, edge: edge, low: first.low, high: first.high)
            )
        }
        return axes
    }

    /// The axis a way out runs along: a top or bottom edge's buttons share one area, a left or
    /// right edge's the other.
    public static func axis(of outward: CGVector) -> Axis {
        outward.dx == 0 ? .vertical : .horizontal
    }

    private struct EdgeKey: Hashable {
        let dx: CGFloat
        let dy: CGFloat
    }
}

/// Sizes of a hardware button's icon, in view points, shared by the control and the mirror layout.
public enum HardwareButtonControlMetrics {
    static let iconGap: CGFloat = 22
    static let iconSide: CGFloat = 24
    /// Room the mirror keeps past an edge with buttons, 2D and 3D alike (`FoldMirrorView`).
    static let edgeMargin: CGFloat = 18
    /// Past the farthest button icon (its center sits about 40 pt out of the shell): a view takes
    /// the pointer only inside its ancestors' frames, so a device's frame reaches this far past it.
    public static let buttonRoom: CGFloat = 64

    /// The 2D frame's margin for buttons on `sides`: `edgeMargin` on both ends of each axis that
    /// has a button, so the device stays centred, and none on an axis without one (an iPhone in
    /// portrait has nothing above or below). One rule for every device: a wide one (an iPad
    /// held sideways) otherwise filled the canvas and left its buttons no room.
    /// Never more than 6% of the room on that axis (as `FoldMirrorView`): a small canvas keeps
    /// the device rather than losing it to the margin.
    static func margin(for sides: [DeviceFrameButtonSide], in available: CGSize) -> CGSize {
        CGSize(
            width: sides.contains { $0 == .left || $0 == .right } ? min(edgeMargin, available.width * 0.06) : 0,
            height: sides.contains { $0 == .top || $0 == .bottom } ? min(edgeMargin, available.height * 0.06) : 0
        )
    }
}

/// A hardware button on a mirror, as Device Hub has it, for the 2D frame and the 3D model alike:
/// the pointer near any button of its group brings them all out, with an icon of what each does
/// beside it, away from the device. The button and its icon both press it: `down` on the first
/// touch, `up` on release (inside or outside), as a finger on the device; the device decides what
/// a long hold means. Without `onEdge` (a device that is not live) only the cap is drawn.
public struct HardwareButtonControl<Cap: View>: View {
    let button: MirrorHardwareButton
    /// The button's target, in view points.
    let rect: CGRect
    /// Projected device outline: the proximity band runs outside its entire edge.
    let deviceOutline: [CGPoint]
    /// Away from the device, on screen, one point long.
    let outward: CGVector
    let pointer: MirrorPointer
    /// 2D and 3D alike.
    var revealDistance: CGFloat = 80
    var hideDistance: CGFloat = 112
    /// Optional position when another control occupies the normal icon location.
    var iconPosition: CGPoint? = nil
    /// The cap can be pressed where it is drawn. A cap the 3D body hides in this pose is pressed
    /// from its icon only: its target would land over the device.
    var targetsCap = true
    /// The strip that brings this button out, shared with the other buttons of its edge (one
    /// area per edge, not one per button). Nil: a strip of its own.
    var revealBands: [HardwareButtonHoverBand]? = nil
    let onEdge: ((MirrorHardwareButton, HardwareButtonPhase) -> Void)?
    /// Told whenever the state changes, for a cap drawn elsewhere (the 3D model).
    var onState: ((HardwareButtonControlState) -> Void)? = nil
    let cap: (HardwareButtonControlState) -> Cap

    public init(
        button: MirrorHardwareButton,
        rect: CGRect,
        deviceOutline: [CGPoint],
        outward: CGVector,
        pointer: MirrorPointer,
        revealDistance: CGFloat = 80,
        hideDistance: CGFloat = 112,
        iconPosition: CGPoint? = nil,
        targetsCap: Bool = true,
        revealBands: [HardwareButtonHoverBand]? = nil,
        onEdge: ((MirrorHardwareButton, HardwareButtonPhase) -> Void)?,
        onState: ((HardwareButtonControlState) -> Void)? = nil,
        @ViewBuilder cap: @escaping (HardwareButtonControlState) -> Cap
    ) {
        self.button = button
        self.rect = rect
        self.deviceOutline = deviceOutline
        self.outward = outward
        self.pointer = pointer
        self.revealDistance = revealDistance
        self.hideDistance = hideDistance
        self.iconPosition = iconPosition
        self.targetsCap = targetsCap
        self.revealBands = revealBands
        self.onEdge = onEdge
        self.onState = onState
        self.cap = cap
    }

    @State private var near = false
    @State private var isPressed = false
    @State private var iconHovered = false
    @Environment(\.heldDeviceTurnDegrees) private var heldDeviceTurnDegrees
    @Environment(MirrorCanvasHover.self) private var canvasHover: MirrorCanvasHover?

    /// From the button's outer edge to its icon's center, and the icon's square hit area.
    private static var iconGap: CGFloat { HardwareButtonControlMetrics.iconGap }
    private static var iconSide: CGFloat { HardwareButtonControlMetrics.iconSide }
    /// How far a hidden icon sits back toward the device: it slides out from behind it.
    private static var iconTuck: CGFloat { 12 }
    /// Around an icon over a pill, how far the pointer may stray before the pill takes it back.
    private static var iconSlack: CGFloat { 4 }

    private var state: HardwareButtonControlState {
        guard onEdge != nil else { return .rest }
        if isPressed { return .pressed }
        return near ? .revealed : .rest
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            cap(state)
            if let onEdge {
                if targetsCap { target(onEdge: onEdge) }
                icon(onEdge: onEdge)
            }
        }
        .animation(.easeOut(duration: 0.15), value: state)
        .onChange(of: pointer.location, initial: true) { _, pointer in
            guard let pointer else {
                near = false
                return
            }
            // Never reveal over the screen/body; only the strips outside the device edges.
            let limit = near ? hideDistance : revealDistance
            // Over a window's pill, what is under the pointer wins: the buttons stay out only on
            // one of their icons (reached from the strip between the device and the pill), and
            // anywhere else on the pill they go in and the pill takes the pointer.
            if let canvasHover, canvasHover.overChrome {
                near = near && canvasHover.iconSpots.values.contains {
                    $0.outward == outward && $0.rect.insetBy(dx: -Self.iconSlack, dy: -Self.iconSlack).contains(pointer)
                }
                return
            }
            near = bands.contains { $0.contains(pointer, depth: limit) }
        }
        .onChange(of: state, initial: true) { _, state in onState?(state) }
        // Tells the canvas when this button is out on the screen's top or bottom edge (its
        // outward direction turned by the hold), for the pills over and under the device.
        .onChange(of: near) { publishEdge() }
        // A turn moves the button to another edge on screen.
        .onChange(of: heldDeviceTurnDegrees) { publishEdge() }
        .onDisappear {
            canvasHover?.iconSpots[button.rawValue] = nil
            canvasHover?.revealedBelow.remove(button.rawValue)
            canvasHover?.revealedAbove.remove(button.rawValue)
        }
    }

    private func publishEdge() {
        guard let canvasHover else { return }
        let radians = heldDeviceTurnDegrees * .pi / 180
        let down = outward.dx * sin(radians) + outward.dy * cos(radians)
        if near && down > 0.5 { canvasHover.revealedBelow.insert(button.rawValue) } else { canvasHover.revealedBelow.remove(button.rawValue) }
        if near && down < -0.5 { canvasHover.revealedAbove.insert(button.rawValue) } else { canvasHover.revealedAbove.remove(button.rawValue) }
    }

    private var bands: [HardwareButtonHoverBand] {
        revealBands ?? [HardwareButtonHoverBand(rect: rect, outward: outward, outline: deviceOutline, fromBase: targetsCap)]
            .compactMap { $0 }
    }

    private func target(
        onEdge: @escaping (MirrorHardwareButton, HardwareButtonPhase) -> Void
    ) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .gesture(press(onEdge))
            .onDisappear { release(onEdge) }
            .help(Text(button.localizedTitle))
            .accessibilityElement()
            .accessibilityLabel(Text(button.localizedTitle))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                onEdge(button, .down)
                onEdge(button, .up)
            }
    }

    /// Outside the device, past the button's outer edge. Secondary at rest, the accent color
    /// under the pointer or while held, as Device Hub's.
    private func icon(
        onEdge: @escaping (MirrorHardwareButton, HardwareButtonPhase) -> Void
    ) -> some View {
        // From the center to the rect's edge along `outward`, then the gap.
        var reach = abs(outward.dx) * rect.width / 2 + abs(outward.dy) * rect.height / 2 + Self.iconGap
        // Never over the device: a cap the body hides sits inside its outline, so the icon goes
        // past the outline's edge instead.
        let centerAlong = rect.midX * outward.dx + rect.midY * outward.dy
        if let edge = HardwareButtonHoverBand.localEdge(of: deviceOutline, beside: rect, outward: outward) {
            reach = max(reach, edge + Self.iconGap - centerAlong)
        }
        let center = iconPosition ?? CGPoint(x: rect.midX + outward.dx * reach, y: rect.midY + outward.dy * reach)
        let shown = near || isPressed
        let tuck = shown ? 0 : -Self.iconTuck
        let highlighted = iconHovered
        return Image(systemName: button.systemImage)
            .font(.body)
            .foregroundStyle(highlighted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            // Upright on screen whatever way the device is held: the glyph is a label, not part
            // of the device.
            .rotationEffect(.degrees(-heldDeviceTurnDegrees))
            .frame(width: Self.iconSide, height: Self.iconSide)
            .contentShape(Rectangle())
            .onHover { iconHovered = $0 }
            .gesture(press(onEdge))
            .position(center)
            .onChange(of: center, initial: true) { _, center in
                guard let canvasHover else { return }
                let side = Self.iconSide
                canvasHover.iconSpots[button.rawValue] = MirrorCanvasHover.IconSpot(
                    rect: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side),
                    outward: outward
                )
            }
            .offset(x: outward.dx * tuck, y: outward.dy * tuck)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .animation(.spring(duration: 0.3, bounce: 0.15), value: shown)
            .help(Text(button.localizedTitle))
            // The button's target already speaks for it.
            .accessibilityHidden(true)
    }

    /// Down on the first touch, up on release wherever the pointer ends, as a finger.
    private func press(
        _ onEdge: @escaping (MirrorHardwareButton, HardwareButtonPhase) -> Void
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { _ in
                guard !isPressed else { return }
                isPressed = true
                onEdge(button, .down)
            }
            .onEnded { _ in release(onEdge) }
    }

    private func release(_ onEdge: (MirrorHardwareButton, HardwareButtonPhase) -> Void) {
        guard isPressed else { return }
        isPressed = false
        onEdge(button, .up)
    }
}
