import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// The live 2D screen: the picture fitted in its viewport, the presence ring around it without a
/// shell, the touches, and the app's input and overlays (`DeviceCanvasSlots.screenInput`,
/// `screenOverlay`). Never paints black on the canvas without a shell around it
/// (`DeviceScreenBackdrop`).
struct CanvasScreen<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots
    /// The quarter turn the shell around the screen is drawn at; nil without a shell. A shell
    /// drawn for another turn than the screen's (the turned one still resolving) gets the
    /// picture turned to match it.
    var shellTurns: Int? = nil
    /// Physical Android without a shell: `HeldDeviceView` turns the whole mirror as the device is
    /// held, and the picture is laid out as the panel at rest. Each epoch's picture is turned back
    /// by its own interface turn: it stands upright once the held turn and the picture's agree,
    /// and turns with the device while the picture lags behind.
    var turnsWithDevice = false
    @State private var touch = TouchTrail()
    @Environment(\.mirrorPaused) private var mirrorPaused
    @Environment(\.canvasDensity) private var density

    /// The vision simulation, or the paused mirror's blur over the last frame: while the mirror
    /// is down, and from a visibility pause (window hidden, in the strip) until the first live frame.
    private var videoEffect: VisualAccessibilityEffect {
        mirrorPaused || model.canvasStream?.isPausedForVisibility == true ? .pausedMirror : model.screenEffect
    }

    /// The shell turn the picture's rotation is reconciled against: the panel at rest when the
    /// mirror itself turns with the device.
    private var pictureShellTurns: Int? { shellTurns ?? (turnsWithDevice ? 0 : nil) }

    private var isAndroid: Bool { model.canvasDevice.platform == .android }

    var body: some View {
        GeometryReader { proxy in
            let stream = model.canvasStream
            let transform = coordinateTransform(stream: stream, viewportSize: proxy.size)
            let hasShell = shellTurns != nil
            let hasPresentedFrame = stream?.hasPresentedFrame ?? false
            let context = CanvasScreenContext(
                viewport: proxy.size,
                transform: transform,
                hasShell: hasShell,
                touch: $touch
            )
            ZStack {
                // Keeps the input surface and the overlays at the viewport's size while nothing
                // is painted (no shell, no picture yet).
                Color.clear
                    .contentShape(.rect)
                // Until the first decoded frame a screen inside its shell is dark, as a device's
                // screen is before it draws. Without a shell nothing is painted: a black block on
                // the canvas is never shown (`DeviceScreenBackdrop`).
                if DeviceScreenBackdrop.resolve(
                    isLive: true,
                    hasShell: hasShell,
                    hasPresentedFrame: hasPresentedFrame
                ) == .awaitingPicture {
                    Color.black
                }
                if let stream, let transform {
                    // Without a shell, the presence ring goes around the picture itself (with a
                    // shell, `DeviceShellView` draws it from the shell's silhouette). A shape of its
                    // own behind the video: nothing is composited over the live screen.
                    // Only under a picture: a black block on the canvas is never shown.
                    if !hasShell, hasPresentedFrame {
                        let glow: MirrorPlatformColor? = model.watchedTrailName != nil ? .systemOrange : model.presence.ringColor
                        let pad = PresenceGlow.defaultPad
                        Group {
                            if let glow {
                                PresenceGlow(
                                    color: glow,
                                    cornerRadius: screenCornerRadius(fitted: transform.fittedRect.size),
                                    inset: .zero,
                                    pad: pad
                                )
                                .frame(
                                    width: transform.fittedRect.width + pad * 2,
                                    height: transform.fittedRect.height + pad * 2
                                )
                                .position(x: transform.fittedRect.midX, y: transform.fittedRect.midY)
                                .transition(.opacity)
                            }
                        }
                        .animation(.smooth(duration: 0.4), value: glow == nil)
                    }
                    // The whole viewport: the view fits the picture itself, so a new epoch's size,
                    // turn and first image change in one transaction (`VideoDisplayBridge
                    // .presentEpoch`), not on SwiftUI's next update.
                    VideoDisplayView(
                        bridge: stream.displayBridge,
                        sourceSize: transform.sourceSize,
                        rotation: transform.rotation,
                        rotationForEpoch: { [model, pictureShellTurns, turnsWithDevice, isAndroid] geometry in
                            Self.pictureRotation(
                                stream: geometry, model: model, shellTurns: pictureShellTurns,
                                turnsWithDevice: turnsWithDevice, isAndroid: isAndroid
                            )
                        },
                        effect: videoEffect
                    )
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        // Without a shell, the display's own rounded corners.
                        .mask {
                            screenShape(fitted: transform.fittedRect.size)
                                .frame(width: transform.fittedRect.width, height: transform.fittedRect.height)
                                .position(x: transform.fittedRect.midX, y: transform.fittedRect.midY)
                        }
                        .allowsHitTesting(false)
                    if !hasShell, hasPresentedFrame {
                        // Without a shell nothing sets the screen off the canvas when both are
                        // the same color: a hairline in the system's separator color, whatever
                        // the app on the device paints.
                        screenShape(fitted: transform.fittedRect.size)
                            .strokeBorder(.separator, lineWidth: 1)
                            .frame(width: transform.fittedRect.width, height: transform.fittedRect.height)
                            .position(x: transform.fittedRect.midX, y: transform.fittedRect.midY)
                            .allowsHitTesting(false)
                    }
                }
                // Input over the whole viewport, even before the first picture (keys reach a
                // device whose stream is still coming).
                slots.screenInput(context)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                if let stream, let transform {
                    // Touches from the CLI, MCP or another mirror, with their ring.
                    MirrorRemoteTouchView(touches: stream.remoteTouches, transform: transform)
                    // Under a pointer the pointer is the ring: only the trail is drawn behind it.
                    MirrorTouchView(touch: $touch, transform: transform, drawsRing: density == .touch)
                }
                // Over the input: an overlay's own controls take input, and everything else in it
                // passes through to the device.
                slots.screenOverlay(context)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .accessibilityLabel("mirror.accessibility_label")
    }

    /// The picture's outline without a shell: the display's own rounded corners, as the
    /// platform reports them, where the picture is laid out as the panel at rest
    /// (`turnsWithDevice`), so the panel's own corners apply; else square.
    private func screenShape(fitted: CGSize) -> UnevenRoundedRectangle {
        guard turnsWithDevice, let screen = model.screenGeometry, let radii = screen.cornerRadii,
              screen.pixelWidth > 0, screen.pixelHeight > 0
        else { return UnevenRoundedRectangle() }
        // Upright corners (clockwise from top-left) back to the panel at rest.
        let upright = [radii.topLeft, radii.topRight, radii.bottomRight, radii.bottomLeft]
        let turns = screen.contentRotation.rawValue
        let native = (0 ..< 4).map { upright[($0 + turns) % 4] }
        let points = min(fitted.width, fitted.height) / CGFloat(min(screen.pixelWidth, screen.pixelHeight))
        return UnevenRoundedRectangle(
            topLeadingRadius: native[0] * points,
            bottomLeadingRadius: native[3] * points,
            bottomTrailingRadius: native[2] * points,
            topTrailingRadius: native[1] * points,
            style: .circular
        )
    }

    private func screenCornerRadius(fitted: CGSize) -> CGFloat {
        guard turnsWithDevice, let screen = model.screenGeometry, let radii = screen.cornerRadii,
              screen.pixelWidth > 0, screen.pixelHeight > 0
        else { return 0 }
        let points = min(fitted.width, fitted.height) / CGFloat(min(screen.pixelWidth, screen.pixelHeight))
        return max(radii.topLeft, radii.topRight, radii.bottomRight, radii.bottomLeft) * points
    }

    private static func pictureRotation(
        stream: MirrorStreamGeometry, model: Model, shellTurns: Int?, turnsWithDevice: Bool, isAndroid: Bool
    ) -> ScreenContentRotation {
        if turnsWithDevice, model.bareScreenTurns != nil {
            return ScreenOrientationReconciler.bareScreenRotation(stream: stream)
        }
        return ScreenOrientationReconciler.pictureRotation(
            stream: stream,
            screen: model.screenGeometry,
            shellTurns: shellTurns,
            isAndroid: isAndroid,
            isFoldable: model.foldability
        )
    }

    private func coordinateTransform(stream: MirrorStreamSession?, viewportSize: CGSize) -> ScreenCoordinateTransform? {
        guard let streamGeometry = stream?.geometry else { return nil }
        return ScreenCoordinateTransform(
            sourceSize: streamGeometry.size,
            viewportSize: viewportSize,
            rotation: Self.pictureRotation(
                stream: streamGeometry, model: model, shellTurns: pictureShellTurns,
                turnsWithDevice: turnsWithDevice, isAndroid: isAndroid
            ),
            frameIsHalfTurned: ScreenOrientationReconciler.frameIsHalfTurned(
                stream: streamGeometry,
                screen: model.screenGeometry,
                isAndroid: isAndroid
            )
        )
    }
}
