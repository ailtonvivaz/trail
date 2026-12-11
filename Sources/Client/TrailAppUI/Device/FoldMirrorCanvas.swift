import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// The 3D fold mirror: the rendered device over the whole canvas, with the app's input over it
/// (`DeviceCanvasSlots.foldInput`), which maps a point through the skinned screen to the lit
/// panel's upright point; anything else (the other panel, the body, the background) is not the
/// device screen. The hinge grip, the remote touches' names and the hardware buttons are the
/// canvas's own.
struct FoldMirrorCanvas<Model: DeviceCanvasModel, Slots: DeviceCanvasSlots>: View {
    let model: Model
    let slots: Slots
    let driver: FoldDeviceDriver
    /// Where the model is framed, in this view's coordinates; nil frames it in the whole view.
    let contentRect: CGRect?
    /// A cached scene of a device not live yet shows no presence ring, as the 2D mirror.
    let isLive: Bool
    @State private var touch = TouchTrail()
    @State private var pointer = MirrorPointer()
    @Environment(\.mirrorPaused) private var mirrorPaused
    /// The canvas is being resized: the 3D scene's presence glow waits for the size to settle.
    @Environment(\.presenceGlowSuspended) private var suspended

    /// How long the picture kept from the last visit shows sharp before it reads as not live: a
    /// return to the device usually gets its live video in under a second (measured 0.75 s).
    static var cachedFrameGrace: Duration { .seconds(1) }

    private var foldMirror: FoldMirrorController { driver.mirror }

    /// The paused mirror's blur over the live picture. The picture kept from the last visit is
    /// never blurred from here: the controller blurs it itself once overdue, so the first live
    /// frame after it never takes this view's blur a tick late.
    private var showsPausedLook: Bool {
        !foldMirror.showsCachedFrame && mirrorPaused
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // The Metal view only draws: the platform would deliver input to it directly and
                // the SwiftUI gestures above would never see it (the 2D video view does the same).
                FoldMirrorMetalView(controller: foldMirror, presenceGlow: isLive && !suspended ? model.presence.ringColor : nil)
                    .allowsHitTesting(false)
                slots.foldInput(CanvasFoldContext(driver: driver, touch: $touch))
                    .frame(width: proxy.size.width, height: proxy.size.height)
                FoldEdgeGrip(
                    driver: driver,
                    isReady: model.isReady && !model.presence.isControlledByAgent,
                    pointer: pointer.location
                )
                // Each remote client's cursor and name, where the lit screen shows its finger.
                if let touches = model.canvasStream?.remoteTouches {
                    FoldRemoteTouchTags(foldMirror: foldMirror, touches: touches)
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                        .allowsHitTesting(false)
                }
                ForEach(foldMirror.buttonAnchors) { anchor in
                    HardwareButtonControl(
                        button: anchor.button, rect: anchor.rect, deviceOutline: foldMirror.buttonDeviceOutline,
                        outward: anchor.outward, pointer: pointer, revealDistance: 80, hideDistance: 112,
                        iconPosition: iconPosition(for: anchor, size: proxy.size),
                        targetsCap: anchor.isCapVisible,
                        revealBands: (revealBands[HardwareButtonHoverBand.axis(of: anchor.outward)] ?? [])
                            .filter { $0.normal == anchor.outward },
                        onEdge: model.isReady ? { [model] button, phase in
                            if model.presence.isControlledByAgent {
                                if phase == .down { model.presence.notifyBlockedInput() }
                                return
                            }
                            model.hardwareButton(button, phase: phase)
                        } : nil,
                        onState: { foldMirror.buttonStateChanged(anchor.id, state: $0) }
                    ) { _ in EmptyView() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .onContinuousHover { phase in
                if case .active(let location) = phase { pointer.location = location } else { pointer.location = nil }
            }
            .onChange(of: proxy.size, initial: true) { _, size in
                foldMirror.layoutChanged(viewSize: size, contentRect: paddedContentRect(size: size))
            }
            .onChange(of: contentRect) { _, rect in
                foldMirror.layoutChanged(viewSize: proxy.size, contentRect: paddedContentRect(size: proxy.size, rect: rect))
            }
            // The vision simulation, or the paused mirror's blur over the last frame. The picture
            // kept from the last visit stays sharp while the live video is expected any moment
            // (optimistic) and goes out of focus once overdue
            // (`FoldMirrorController.cachedFrameOverdue`).
            .onChange(of: showsPausedLook ? .pausedMirror : model.screenEffect, initial: true) { _, effect in
                foldMirror.visualEffectChanged(effect)
            }
            .task(id: foldMirror.showsCachedFrame) {
                guard foldMirror.showsCachedFrame else { return }
                do {
                    try await Task.sleep(for: Self.cachedFrameGrace)
                } catch {
                    AppUILog.canvas.debug("Fold mirror kept picture grace ended before it ran out")
                    return
                }
                foldMirror.cachedFrameOverdue()
            }
            // The touch is drawn onto the lit screen, so it folds and turns with it.
            .onChange(of: touch, initial: true) { _, touch in foldMirror.touchChanged(touch) }
        }
        .accessibilityLabel("mirror.accessibility_label")
    }

    /// One hover strip per edge (`HardwareButtonHoverBand.axisBands`); each button takes its own edge's.
    private var revealBands: [Axis: [HardwareButtonHoverBand]] {
        HardwareButtonHoverBand.axisBands(
            foldMirror.buttonAnchors.map {
                .init(rect: $0.rect, outward: $0.outward, fromBase: $0.isCapVisible)
            },
            outline: foldMirror.buttonDeviceOutline
        )
    }

    /// Space for the icons between the model and the bars, limited on short windows.
    private func paddedContentRect(size: CGSize, rect: CGRect? = nil) -> CGRect? {
        guard let area = rect ?? contentRect else { return nil }
        let inset = min(18, area.height * 0.06)
        // Beside the model too: a side button's icon sits 22 pt past the edge and is 24 pt wide,
        // so a model framed to the canvas's side cut its icon off.
        let sideInset = min(18, area.width * 0.06)
        return area.insetBy(dx: sideInset, dy: inset)
    }

    /// Keep the icon's full hit target clear of the folding grip. Search along the body edge,
    /// choosing the closest free point and keeping the result inside the canvas.
    private func iconPosition(for anchor: FoldButtonAnchor, size: CGSize) -> CGPoint {
        var reach = abs(anchor.outward.dx) * anchor.rect.width / 2
            + abs(anchor.outward.dy) * anchor.rect.height / 2 + 22
        // A cap the body hides sits inside the outline: its icon goes past the outline's edge.
        let centerAlong = anchor.rect.midX * anchor.outward.dx + anchor.rect.midY * anchor.outward.dy
        if let edge = HardwareButtonHoverBand.localEdge(
            of: foldMirror.buttonDeviceOutline, beside: anchor.rect, outward: anchor.outward
        ) {
            reach = max(reach, edge + 22 - centerAlong)
        }
        let base = CGPoint(x: anchor.rect.midX + anchor.outward.dx * reach,
                           y: anchor.rect.midY + anchor.outward.dy * reach)
        guard let grip = foldMirror.edgeGrip else { return base }
        let angle = atan2(grip.along.dy, grip.along.dx) - .pi / 2
        let width = abs(cos(angle)) * 30 + abs(sin(angle)) * 92
        let height = abs(sin(angle)) * 30 + abs(cos(angle)) * 92
        let occupied = CGRect(x: grip.anchor.x - width / 2, y: grip.anchor.y - height / 2,
                              width: width, height: height).insetBy(dx: -16, dy: -16)
        let tangent = CGVector(dx: -anchor.outward.dy, dy: anchor.outward.dx)
        for distance in stride(from: CGFloat(0), through: 160, by: 8) {
            for sign: CGFloat in distance == 0 ? [1] : [-1, 1] {
                let point = CGPoint(x: base.x + tangent.dx * distance * sign,
                                    y: base.y + tangent.dy * distance * sign)
                let target = CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24)
                if !occupied.intersects(target), CGRect(origin: .zero, size: size).contains(target) {
                    return point
                }
            }
        }
        return base
    }
}

/// The remote clients' cursors and names over the 3D mirror: each projected from the lit screen
/// every frame while a touch plays or a cursor stands by (the model can turn under it); the
/// trails themselves are drawn into the screen's texture.
private struct FoldRemoteTouchTags: View {
    let foldMirror: FoldMirrorController
    let touches: MirrorRemoteTouches

    var body: some View {
        TimelineView(.animation(paused: touches.isEmpty && !touches.touches.hasStandby)) { timeline in
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    RemoteTouchCursorLayer(
                        touches: touches,
                        now: timeline.date.timeIntervalSinceReferenceDate,
                        screen: CGRect(origin: .zero, size: proxy.size),
                        ringShape: { foldMirror.touchRingViewShape(at: $0) }
                    ) { point in
                        foldMirror.viewPoint(forNormalizedDevicePoint: point)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
        }
    }
}

/// The grip beside the turning half's free edge, as Bitrig's simulator has: dragging it carries
/// that edge along (the hinge takes the angle whose edge lands under the pointer or finger), the
/// real hinge following as with the slider, and letting go coasts to shut or flat on a flick
/// (`HingeFling`). Under a pointer it shows only when the pointer comes near; under a finger there
/// is no hover to reveal it, so it always shows, with a 44 pt target. VoiceOver adjusts it a step
/// at a time.
private struct FoldEdgeGrip: View {
    let driver: FoldDeviceDriver
    /// The device's session is ready: a pointer shows the grip only then, a finger sees it dimmed
    /// until then.
    let isReady: Bool
    /// The pointer over the mirror, tracked by the mirror itself: a hover area of the grip's own
    /// would take the clicks meant for the device screen. Nil under a finger.
    let pointer: CGPoint?

    @Environment(\.canvasDensity) private var density
    @State private var near = false
    @State private var dragging = false

    /// How close the pointer brings the grip out (it hides again only past `hide`, so it never
    /// blinks at the boundary).
    private static let reveal: CGFloat = 100
    private static let hide: CGFloat = 140
    /// A VoiceOver adjustment's step.
    private static let accessibilityStep = 15.0
    #if DEBUG
    /// Debug: `defaults write <bundle id> debug.fold3d.showGrip -bool YES` keeps the grip out, so
    /// window captures can check where it lands in each pose.
    private static let pinned = UserDefaults.standard.bool(forKey: "debug.fold3d.showGrip")
    #else
    private static let pinned = false
    #endif

    private var mirror: FoldMirrorController { driver.mirror }

    var body: some View {
        if let grip = mirror.edgeGrip, mirror.threeDOpacity > 0, isReady || density == .touch {
            let position = grip.anchor
            let isTouch = density == .touch
            let shown = isTouch || near || dragging || Self.pinned
            Capsule()
                // Semantic: reads on a dark and a light screen alike (never a fixed white).
                .fill(.secondary)
                .shadow(color: .black.opacity(isTouch ? 0.25 : 0), radius: 2)
                .frame(width: 8, height: 64)
                // Under a finger, a 44 pt target around the bar.
                .frame(width: isTouch ? 44 : 30, height: 92)
                .contentShape(Rectangle())
                // Long side down the edge.
                // Spelled `Double` on both terms: inferred, `.pi` is ambiguous to Swift 6.2's
                // type checker and the app does not compile under Xcode 26.
                .rotationEffect(
                    .radians(Double(atan2(grip.along.dy, grip.along.dx)) - Double.pi / 2)
                )
                .canvasGrabPointer(active: dragging)
                .gesture(dragGesture)
                .accessibilityElement()
                .accessibilityLabel(Text("fold3d.edge_grip"))
                .accessibilityHint(Text("fold3d.edge_grip.hint"))
                .accessibilityValue(angleValue)
                .accessibilityAdjustableAction { direction in
                    guard isReady, let angle else { return }
                    switch direction {
                    case .increment: drive(to: angle + Self.accessibilityStep)
                    case .decrement: drive(to: angle - Self.accessibilityStep)
                    @unknown default: break
                    }
                }
                .position(position)
                .opacity(shown ? (isReady ? 1 : 0.4) : 0)
                .allowsHitTesting(shown && isReady)
                .animation(.easeOut(duration: 0.2), value: shown)
                .onChange(of: pointer, initial: true) { _, pointer in
                    guard let pointer else {
                        near = false
                        return
                    }
                    let distance = hypot(pointer.x - position.x, pointer.y - position.y)
                    if distance < Self.reveal { near = true } else if distance > Self.hide { near = false }
                }
                .onDisappear {
                    guard dragging else { return }
                    dragging = false
                    driver.endEdgeDrag()
                }
        }
    }

    /// The hinge angle shown: the drive in progress, else the device's reading.
    private var angle: Double? {
        driver.hingeDriveAngle ?? driver.fold?.hingeAngleDegrees
    }

    /// The angle as VoiceOver reads it, in whole degrees.
    private var angleValue: Text {
        guard let angle else { return Text(verbatim: "") }
        let degrees = Int(angle.rounded())
        return Text("fold3d.edge_grip.value \(degrees)")
    }

    private func drive(to degrees: Double) {
        driver.driveHinge(to: degrees)
        driver.endHingeDrive()
    }

    private var dragGesture: some Gesture {
        // Global: the grip follows the edge as the hinge turns, so a local drag would move under
        // the pointer and fight itself.
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !dragging {
                    guard driver.beginEdgeDrag() else { return }
                    dragging = true
                }
                driver.edgeDragged(by: value.translation)
            }
            .onEnded { _ in
                guard dragging else { return }
                dragging = false
                driver.endEdgeDrag()
            }
    }
}
