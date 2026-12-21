import SwiftUI
import ImageIO
import TrailClient

/// The provider's physical shell with arbitrary content in its display opening, clipped to the
/// display's corner radii and masks. The live mirror and every non-live device state (off,
/// booting, stopping, failed) share it, so the device never appears as a bare rectangle.
///
/// `display` receives the display opening's size on screen (the video and touch surface).
public struct DeviceShellView<Display: View, Fallback: View>: View {
    let frame: MirrorDeviceFrame
    /// Presses the frame's hardware buttons; nil where the frame is only a picture.
    let onHardwareButton: ((MirrorHardwareButton, HardwareButtonPhase) -> Void)?
    /// The presence ring's color while an agent controls the device (`DevicePresenceController`);
    /// nil without one.
    let presenceGlow: MirrorPlatformColor?
    let display: (CGSize) -> Display
    let fallback: () -> Fallback
    /// Read only by the buttons: a pointer move never re-renders the shell or the live screen.
    @State private var pointer = MirrorPointer()
    /// The pointer over the whole canvas in a window of the device's own; nil elsewhere.
    @Environment(MirrorCanvasHover.self) private var canvasHover: MirrorCanvasHover?
    @Environment(\.heldDeviceTurnDegrees) private var turnDegrees
    /// This view's frame in the canvas, to bring the canvas's pointer into it.
    @State private var canvasFrame: CGRect = .zero

    public init(
        frame: MirrorDeviceFrame,
        onHardwareButton: ((MirrorHardwareButton, HardwareButtonPhase) -> Void)? = nil,
        presenceGlow: MirrorPlatformColor? = nil,
        @ViewBuilder display: @escaping (CGSize) -> Display,
        @ViewBuilder fallback: @escaping () -> Fallback
    ) {
        self.frame = frame
        self.onHardwareButton = onHardwareButton
        self.presenceGlow = presenceGlow
        self.display = display
        self.fallback = fallback
    }

    public var body: some View {
        GeometryReader { proxy in
            if let layout = DeviceMirrorLayout(
                frame: frame,
                availableSize: proxy.size,
                margin: HardwareButtonControlMetrics.margin(
                    for: frame.hardwareButtons.map { DeviceFrameButtonSide($0.rect, in: frame.frameSize) },
                    in: proxy.size
                )
            ) {
                ZStack(alignment: .topLeading) {
                    // Built only while someone else uses the device: no second copy of the
                    // artwork otherwise.
                    Group {
                        if let presenceGlow {
                            presenceRing(layout: layout, color: presenceGlow)
                                .transition(.opacity)
                        }
                    }
                    .animation(.smooth(duration: 0.4), value: presenceGlow == nil)

                    ForEach(frame.underlays) { layer in
                        artwork(layer, layout: layout)
                    }

                    displayContent(layout: layout, size: proxy.size)

                    ForEach(frame.overlays) { layer in
                        artwork(layer, layout: layout)
                    }

                    let bounds = layout.frameRect
                    let outline = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                                   CGPoint(x: bounds.maxX, y: bounds.maxY), CGPoint(x: bounds.minX, y: bounds.maxY)]
                    // One hover strip per side, as in 3D: it brings out every button on that side.
                    let bands = HardwareButtonHoverBand.axisBands(
                        frame.hardwareButtons.map {
                            .init(
                                rect: layout.rect(forFrameRect: $0.rect),
                                outward: DeviceFrameButtonSide($0.rect, in: frame.frameSize).outward,
                                fromBase: true
                            )
                        },
                        outline: outline
                    )
                    ForEach(frame.hardwareButtons) { button in
                        let side = DeviceFrameButtonSide(button.rect, in: frame.frameSize)
                        let rect = layout.rect(forFrameRect: button.rect)
                        HardwareButtonControl(
                            button: button.button,
                            rect: rect,
                            deviceOutline: outline,
                            outward: side.outward,
                            pointer: pointer,
                            revealBands: (bands[HardwareButtonHoverBand.axis(of: side.outward)] ?? [])
                                .filter { $0.normal == side.outward },
                            onEdge: onHardwareButton
                        ) { state in
                            if let artwork = button.artwork {
                                DeviceFrameButtonCap(
                                    artwork: artwork,
                                    layout: layout,
                                    revealed: state == .revealed,
                                    pressed: state == .pressed
                                )
                            }
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                // In a window of the device's own the pointer comes from the canvas: the hover
                // strips and the icons reach past this view (into the gap under a pill).
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MirrorCanvasHover.space)) } action: {
                    canvasFrame = $0
                }
                .onChange(of: canvasHover?.location) { _, location in
                    pointer.location = location.map { shellPoint($0, size: proxy.size) }
                }
                // Tracks the pointer only: hover never takes a click from the screen under it.
                .onContinuousHover(coordinateSpace: .local) { phase in
                    guard canvasHover == nil else { return }
                    switch phase {
                    case let .active(location): pointer.location = location
                    case .ended: pointer.location = nil
                    }
                }
                .accessibilityElement(children: .contain)
            } else {
                fallback()
            }
        }
    }

    /// A canvas point in this view's own (unturned) space: around its center, turned back by the
    /// hold (a held-sideways iPhone is the portrait shell turned a quarter).
    private func shellPoint(_ point: CGPoint, size: CGSize) -> CGPoint {
        let dx = point.x - canvasFrame.midX, dy = point.y - canvasFrame.midY
        let radians = -turnDegrees * .pi / 180
        let x = dx * cos(radians) - dy * sin(radians)
        let y = dx * sin(radians) + dy * cos(radians)
        return CGPoint(x: x + size.width / 2, y: y + size.height / 2)
    }

    /// A rect in this view's own space (`size`) on the canvas: turned by the hold about the view's
    /// center, which is the center of its frame there.
    private func canvasRect(_ rect: CGRect, size: CGSize) -> CGRect {
        let radians = turnDegrees * .pi / 180
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)].map { point in
            let dx = point.x - size.width / 2, dy = point.y - size.height / 2
            return CGPoint(x: canvasFrame.midX + dx * cos(radians) - dy * sin(radians),
                           y: canvasFrame.midY + dx * sin(radians) + dy * cos(radians))
        }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        return CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0,
                      width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
    }

    private func displayShape(layout: DeviceMirrorLayout) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            cornerRadii: RectangleCornerRadii(
                topLeading: frame.cornerRadii.topLeft * layout.scale,
                bottomLeading: frame.cornerRadii.bottomLeft * layout.scale,
                bottomTrailing: frame.cornerRadii.bottomRight * layout.scale,
                topTrailing: frame.cornerRadii.topRight * layout.scale
            ),
            style: .continuous
        )
    }

    /// Single-pass Metal SDF presence glow aligned behind the opaque device shell using the exact
    /// `frameRect` and `cornerRadii` from `layout`.
    private func presenceRing(layout: DeviceMirrorLayout, color: MirrorPlatformColor) -> some View {
        let pad = PresenceGlow.defaultPad
        let inset = CGSize(
            width: max(2, layout.frameRect.width * 0.022),
            height: max(1.5, layout.frameRect.height * 0.008)
        )
        let bezelWidth = max(0, (layout.frameRect.width - layout.displayRect.width) * 0.5)
        let displayCorner = max(
            frame.cornerRadii.topLeft,
            frame.cornerRadii.topRight,
            frame.cornerRadii.bottomLeft,
            frame.cornerRadii.bottomRight
        ) * layout.scale
        let outerCorner: CGFloat? = displayCorner > 0 ? displayCorner + bezelWidth : nil
        return PresenceGlow(
            color: color,
            cornerRadius: outerCorner,
            inset: inset,
            pad: pad
        )
        .frame(width: layout.frameRect.width + pad * 2, height: layout.frameRect.height + pad * 2)
        .position(x: layout.frameRect.midX, y: layout.frameRect.midY)
    }

    @ViewBuilder
    private func displayContent(layout: DeviceMirrorLayout, size: CGSize) -> some View {
        let shape = displayShape(layout: layout)
        let radius = max(frame.cornerRadii.topLeft, frame.cornerRadii.topRight,
                         frame.cornerRadii.bottomLeft, frame.cornerRadii.bottomRight) * layout.scale
        let content = display(layout.displayRect.size)
            .frame(width: layout.displayRect.width, height: layout.displayRect.height)
            .clipShape(shape)
            // Where the screen and the body are on the canvas: a window's resize corners sit on the
            // body's corners and keep clear of the screen.
            .onChange(of: PublishedAreas(frame: canvasFrame, size: size, turn: turnDegrees,
                                         display: layout.displayRect, body: layout.frameRect), initial: true) { _, areas in
                guard let canvasHover else { return }
                let inset = frame.bodyInsetShare * max(areas.body.width, areas.body.height)
                canvasHover.screenArea = MirrorCanvasHover.ScreenArea(rect: canvasRect(areas.display, size: areas.size), radius: radius)
                canvasHover.bodyArea = canvasRect(areas.body.insetBy(dx: inset, dy: inset), size: areas.size)
            }
            .onDisappear {
                canvasHover?.screenArea = nil
                canvasHover?.bodyArea = nil
            }

        if frame.masks.isEmpty {
            content
                .position(x: layout.displayRect.midX, y: layout.displayRect.midY)
        } else {
            content
                .mask { DeviceDisplayMaskView(frame: frame, layout: layout) }
                .position(x: layout.displayRect.midX, y: layout.displayRect.midY)
        }
    }

    private func artwork(
        _ layer: MirrorDeviceFrameLayer,
        layout: DeviceMirrorLayout
    ) -> some View {
        let rect = layout.rect(for: layer)
        return DeviceFrameLayerImage(layer: layer)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct PublishedAreas: Equatable {
    let frame: CGRect
    let size: CGSize
    let turn: Double
    let display: CGRect
    let body: CGRect
}

/// The side of the device a button sits on. The buttons of one side come out together, as a
/// group: reaching for the volume rail shows all of it.
enum DeviceFrameButtonSide: Hashable {
    case left, right, top, bottom

    /// The frame edge the button lies against: a cap sticks out past its own edge, so the nearest
    /// one is its side. A guess from where its centre falls broke near a corner: on an iPad held
    /// sideways the volume rail sits on the bottom edge but far to the right, and was taken for
    /// the power button's right side.
    init(_ frameRect: CGRect, in frameSize: CGSize) {
        let distances: [(DeviceFrameButtonSide, CGFloat)] = [
            (.left, frameRect.minX),
            (.right, frameSize.width - frameRect.maxX),
            (.top, frameRect.minY),
            (.bottom, frameSize.height - frameRect.maxY),
        ]
        self = distances.min { $0.1 < $1.1 }?.0 ?? .left
    }

    /// Away from the device, one point long.
    var outward: CGVector {
        switch self {
        case .left: CGVector(dx: -1, dy: 0)
        case .right: CGVector(dx: 1, dy: 0)
        case .top: CGVector(dx: 0, dy: -1)
        case .bottom: CGVector(dx: 0, dy: 1)
        }
    }
}

/// The cap at rest, slid out, or pushed in with its pressed art. A cap behind the case is masked
/// by its well, so the case's translucent edge stays a light outline around it.
private struct DeviceFrameButtonCap: View {
    let artwork: MirrorDeviceFrameButtonArtwork
    let layout: DeviceMirrorLayout
    let revealed: Bool
    let pressed: Bool

    private static let haloOpacity = 0.45
    private static let haloRadius: CGFloat = 0.75
    private static let revealShortfall: CGFloat = 1

    /// Out, the cap stops 1 pt short of the artwork's place, so it still touches the body: the full
    /// travel left a 1 pt see-through line between them.
    private var capRect: CGRect {
        let rest = layout.rect(forFrameRect: artwork.restRect)
        guard revealed else { return rest }
        let place = layout.rect(forFrameRect: artwork.revealedRect)
        let dx = rest.midX - place.midX, dy = rest.midY - place.midY
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > Self.revealShortfall else { return place }
        return place.offsetBy(dx: dx / length * Self.revealShortfall, dy: dy / length * Self.revealShortfall)
    }

    var body: some View {
        let travel = layout.rect(forFrameRect: artwork.well?.rect ?? artwork.restRect.union(artwork.revealedRect))
        let place = capRect
        let cap = DeviceFrameInlineImageView(image: pressed ? (artwork.pressedImage ?? artwork.image) : artwork.image)
            .frame(width: place.width, height: place.height)
            // Device Hub rims the cap with light so it reads off the window: DeviceKit's cap art
            // is flat dark grey. Semantic, so it is a light rim on a dark Mac and a dark one on a
            // light Mac; the well keeps it outside the case.
            .shadow(color: .primary.opacity(Self.haloOpacity), radius: Self.haloRadius)
            .position(x: place.midX - travel.minX, y: place.midY - travel.minY)
            .frame(width: travel.width, height: travel.height)
        Group {
            if let well = artwork.well {
                cap.mask {
                    DeviceFrameInlineImageView(image: well.image)
                        .frame(width: travel.width, height: travel.height)
                }
            } else {
                cap
            }
        }
        .position(x: travel.midX, y: travel.midY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct DeviceFrameInlineImageView: View {
    let image: MirrorDeviceFrameInlineImage

    var body: some View {
        if let source = CGImageSourceCreateWithData(image.png as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            Image(decorative: decoded, scale: 1)
                .resizable()
                .interpolation(.high)
        }
    }
}

extension MirrorDeviceFrame {
    /// Whether the shell's top and bottom edges on screen carry hardware buttons, shown after
    /// `netQuarterTurns` clockwise quarter turns from its drawing (on its side, an iPhone has them
    /// on both).
    public func verticalButtonEdges(netQuarterTurns: Int) -> (top: Bool, bottom: Bool) {
        // A clockwise quarter turn takes each side to the next one in this order.
        let order: [DeviceFrameButtonSide] = [.top, .right, .bottom, .left]
        let turns = (netQuarterTurns % 4 + 4) % 4
        let onScreen = hardwareButtons.compactMap { button -> DeviceFrameButtonSide? in
            let side = DeviceFrameButtonSide(button.rect, in: frameSize)
            return order.firstIndex(of: side).map { order[($0 + turns) % 4] }
        }
        return (onScreen.contains(.top), onScreen.contains(.bottom))
    }

    /// How far in from the frame's edge the body is, as a share of the frame's longer side: the
    /// frame keeps room past the body for the caps to slide out, and the body starts where the
    /// nearest cap at rest lies.
    public var bodyInsetShare: CGFloat {
        let size = frameSize
        guard size.width > 0, size.height > 0 else { return 0 }
        let room = hardwareButtons.compactMap { $0.artwork?.restRect }.map { rest in
            switch DeviceFrameButtonSide(rest, in: size) {
            case .left: rest.minX
            case .right: size.width - rest.maxX
            case .top: rest.minY
            case .bottom: size.height - rest.maxY
            }
        }.min() ?? 0
        return max(0, room) / max(size.width, size.height)
    }

    /// Room the 2D mirror keeps free on each side of the shell for its hardware buttons' icons,
    /// for a shell shown after `netQuarterTurns` clockwise quarter turns from its drawing: the
    /// buttons on the frame's left/right edges face left/right on an even turn, top/bottom on an
    /// odd one. Zero without buttons on the horizontal axis. The same rule `DeviceShellView` lays
    /// out with (`HardwareButtonControlMetrics.margin`), so a window sized for the device agrees.
    public func horizontalButtonRoom(netQuarterTurns: Int) -> CGFloat {
        let sides = hardwareButtons.map { DeviceFrameButtonSide($0.rect, in: frameSize) }
        let facesHorizontal = netQuarterTurns.isMultiple(of: 2)
            ? sides.contains { $0 == .left || $0 == .right }
            : sides.contains { $0 == .top || $0 == .bottom }
        return facesHorizontal ? HardwareButtonControlMetrics.edgeMargin : 0
    }
}
