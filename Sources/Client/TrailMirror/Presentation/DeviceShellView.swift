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

                    displayContent(layout: layout)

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
                // Tracks the pointer only: hover never takes a click from the screen under it.
                .onContinuousHover(coordinateSpace: .local) { phase in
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
    private func displayContent(layout: DeviceMirrorLayout) -> some View {
        let shape = displayShape(layout: layout)
        let content = display(layout.displayRect.size)
            .frame(width: layout.displayRect.width, height: layout.displayRect.height)
            .clipShape(shape)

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

    var body: some View {
        let travel = layout.rect(forFrameRect: artwork.well?.rect ?? artwork.restRect.union(artwork.revealedRect))
        let place = layout.rect(forFrameRect: revealed ? artwork.revealedRect : artwork.restRect)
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
