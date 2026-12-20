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
    /// In a see-through window of its own: the device open fills a room of this shape (width over
    /// height) in `contentRect`, so the window never resizes on a fold. Nil: the model fits the rect.
    var reservedAspect: CGFloat? = nil
    /// Set while its window turns: the room held at this size, centered on `contentRect`.
    var reservedPin: CGSize? = nil
    @State private var touch = TouchTrail()
    @State private var pointer = MirrorPointer()
    /// How much the camera's rect is grown so the drawn body just fills the room
    /// (`correctReservedFit`): the camera keeps a margin around what it frames. Starts where the
    /// iPhone Duo settles open in either hold, so a turn lands without a visible correction.
    @State private var reservedFit: CGFloat = 1.05
    /// This view's frame in the canvas, to bring the canvas's pointer into it.
    @State private var canvasFrame: CGRect = .zero
    @Environment(\.mirrorPaused) private var mirrorPaused
    /// The pointer over the whole canvas in a window of the device's own; nil elsewhere.
    @Environment(MirrorCanvasHover.self) private var canvasHover: MirrorCanvasHover?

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
                FoldMirrorMetalView(controller: foldMirror, presenceGlow: isLive ? model.presence.ringColor : nil)
                    .allowsHitTesting(false)
                slots.foldInput(CanvasFoldContext(driver: driver, touch: $touch))
                    .frame(width: proxy.size.width, height: proxy.size.height)
                FoldEdgeGrip(
                    driver: driver,
                    isReady: model.isReady && !model.refusesInput,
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
                            if model.refusesInput {
                                if phase == .down { model.notifyBlockedInput() }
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
                guard canvasHover == nil else { return }
                if case .active(let location) = phase { pointer.location = location } else { pointer.location = nil }
            }
            // In a window of the device's own the pointer comes from the whole canvas: the button
            // icons in the gap under a pill keep it there.
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MirrorCanvasHover.space)) } action: {
                canvasFrame = $0
            }
            .onChange(of: canvasHover?.location) { _, location in
                pointer.location = location.map { CGPoint(x: $0.x - canvasFrame.minX, y: $0.y - canvasFrame.minY) }
            }
            // The model's corners as drawn, for a see-through window's resize corners.
            .onChange(of: CornersKey(outline: foldMirror.drawnDeviceOutline, frame: canvasFrame), initial: true) { _, key in
                guard let canvasHover else { return }
                let corners = MirrorCanvasCorner.allCases.reduce(into: [MirrorCanvasCorner: CGPoint]()) { corners, corner in
                    if let point = corner.farthest(of: key.outline) {
                        corners[corner] = CGPoint(x: key.frame.minX + point.x, y: key.frame.minY + point.y)
                    }
                }
                canvasHover.foldDeviceCorners = corners.isEmpty ? nil : corners
            }
            .onDisappear { canvasHover?.foldDeviceCorners = nil }
            .onChange(of: proxy.size, initial: true) { _, size in
                foldMirror.layoutChanged(viewSize: size, contentRect: paddedContentRect(size: size))
            }
            .onChange(of: contentRect) { _, rect in
                foldMirror.layoutChanged(viewSize: proxy.size, contentRect: paddedContentRect(size: proxy.size, rect: rect))
            }
            .onChange(of: ReservedShape(aspect: reservedAspect, pin: reservedPin), initial: true) { old, shape in
                foldMirror.framesAnimationEnd = shape.pin != nil
                // A turn ending: the view is still the turn's square here and takes its own size
                // next, which frames it (framed now, the square would show it too large for a frame).
                guard !(old.pin != nil && shape.pin == nil) else { return }
                foldMirror.layoutChanged(viewSize: proxy.size, contentRect: paddedContentRect(size: proxy.size))
            }
            .task(id: ReservedFitKey(outline: foldMirror.buttonDeviceOutline, size: proxy.size, area: contentRect, aspect: reservedAspect)) {
                await correctReservedFit(size: proxy.size)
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

    /// Space for the icons between the model and the bars, limited on short windows. In a
    /// see-through window, the room kept for the device open, grown by `reservedFit`.
    private func paddedContentRect(size: CGSize, rect: CGRect? = nil) -> CGRect? {
        guard let area = rect ?? contentRect else { return nil }
        if let box = reservedBox(in: area) {
            if reservedPin == nil { foldMirror.reservedBox = box }
            let grown = box.insetBy(dx: -box.width * (reservedFit - 1) / 2, dy: -box.height * (reservedFit - 1) / 2)
            // Turning, the view is a larger square: the rect stays inside the view the canvas will
            // have once the window has turned, so the device is framed the same on the way as when
            // it lands.
            return reservedPin == nil ? grown : grown.intersection(box.insetBy(dx: -DeviceCanvasLayout.buttonIconMargin, dy: 0))
        }
        foldMirror.reservedBox = nil
        let inset = min(18, area.height * 0.06)
        // Beside the model too: a side button's icon sits 22 pt past the edge and is 24 pt wide,
        // so a model framed to the canvas's side cut its icon off.
        let sideInset = min(18, area.width * 0.06)
        return area.insetBy(dx: sideInset, dy: inset)
    }

    /// The room kept for the device open: fitted to `area`, or held at its size while the window
    /// turns; nil outside a see-through window.
    private func reservedBox(in area: CGRect) -> CGRect? {
        guard let reservedAspect else { return nil }
        if let reservedPin {
            return CGRect(x: area.midX - reservedPin.width / 2, y: area.midY - reservedPin.height / 2,
                          width: reservedPin.width, height: reservedPin.height)
        }
        return DeviceCanvasLayout.foldReservedRect(in: area, bounds: area, horizontalInset: 0, aspect: reservedAspect)
    }

    /// Once the model stops moving, scales the camera's rect so the drawn body meets the room's
    /// edge.
    private func correctReservedFit(size: CGSize) async {
        do {
            try await Task.sleep(for: .milliseconds(250))
        } catch {
            AppUILog.canvas.debug("Fold reserved fit superseded before it measured")
            return
        }
        // Turning, the model is on its way: the fit waits for it to land.
        guard reservedPin == nil, let area = contentRect, let box = reservedBox(in: area) else { return }
        // The screens' outline is there only while the model stands still; the body, edges and all,
        // is what has to fit the room.
        guard foldMirror.buttonDeviceOutline.count > 2, let body = foldMirror.drawnBodyBounds() else { return }
        let minX = body.minX, maxX = body.maxX, minY = body.minY, maxY = body.maxY
        // An outline from another layout (the window still resizing) is not centered on the room.
        let center = CGPoint(x: (maxX + minX) / 2, y: (maxY + minY) / 2)
        guard abs(center.x - box.midX) < box.width * 0.1, abs(center.y - box.midY) < box.height * 0.1 else {
            AppUILog.canvas.debug("Fold reserved fit skipped: the outline is off the room's center")
            return
        }
        let ratio = min(box.width / (maxX - minX), box.height / (maxY - minY))
        guard abs(ratio - 1) > 0.005 else { return }
        reservedFit = min(max(reservedFit * ratio, 0.9), 1.6)
        foldMirror.layoutChanged(viewSize: size, contentRect: paddedContentRect(size: size))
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

private struct CornersKey: Equatable {
    let outline: [CGPoint]
    let frame: CGRect
}

private struct ReservedShape: Equatable {
    let aspect: CGFloat?
    let pin: CGSize?
}

private struct ReservedFitKey: Equatable {
    let outline: [CGPoint]
    let size: CGSize
    let area: CGRect?
    let aspect: CGFloat?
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
