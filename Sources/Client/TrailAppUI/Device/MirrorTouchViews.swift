import SwiftUI
import TrailClient
import TrailMedia
import TrailMirror

/// The touch under the pointer or finger over the 2D mirror (`TouchTrail`): the same drawing the
/// 3D mirror and the exports get. It redraws only while something shows; once the lift has faded
/// the touch is cleared, which stops the timeline.
struct MirrorTouchView: View {
    @Binding var touch: TouchTrail
    let transform: ScreenCoordinateTransform
    /// Whether the ring under the finger is drawn; off where the pointer is that ring (the
    /// Desktop's touch pointer), so only the trail follows it.
    var drawsRing = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: touch.isEmpty)) { timeline in
            Canvas { context, _ in
                let time = timeline.date.timeIntervalSinceReferenceDate
                guard touch.isVisible(at: time) else { return }
                context.withCGContext { cg in
                    touch.draw(
                        in: cg,
                        at: time,
                        color: MirrorPlatformColor.canvasAccent.cgColor,
                        reduceMotion: reduceMotion,
                        drawsRing: drawsRing
                    ) { point in
                        transform.viewPoint(fromNormalizedDevicePoint: point)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: touch.liftTime) { await clearOnceFaded() }
    }

    @MainActor
    private func clearOnceFaded() async {
        guard let lift = touch.liftTime else { return }
        let remaining = lift + TouchTrail.tailSeconds - MirrorTouchClock.now
        do {
            try await Task.sleep(for: .seconds(max(0, remaining)))
        } catch is CancellationError {
            // A new touch replaced this one; it clears itself.
            return
        } catch {
            AppUILog.canvas.debug(
                "Mirror touch clear failed error=\(error: error)"
            )
            return
        }
        guard touch.liftTime == lift else { return }
        touch.clear()
    }
}

/// The remote touches over the 2D mirror, under the same transform as the mirror's own touch:
/// each trail in its client's color, and each client's cursor with its shape and name beside it
/// (a touch without an author keeps the accent color, its ring and no name).
struct MirrorRemoteTouchView: View {
    let touches: MirrorRemoteTouches
    let transform: ScreenCoordinateTransform

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: touches.isEmpty)) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    let moments = touches.touches.authoredMoments(at: now)
                    guard !moments.isEmpty else { return }
                    context.withCGContext { cg in
                        for (moment, author) in moments {
                            moment.trail.draw(
                                in: cg,
                                at: moment.time,
                                color: color(of: author).cgColor,
                                reduceMotion: reduceMotion,
                                // A client's cursor is the ring under its finger.
                                drawsRing: appearance(of: author) == nil
                            ) { point in
                                transform.viewPoint(fromNormalizedDevicePoint: point)
                            }
                        }
                    }
                }
                RemoteTouchCursorLayer(
                    touches: touches,
                    now: now,
                    screen: transform.fittedRect,
                    ringShape: TouchPointerPicture.flatShape(in: transform)
                ) { point in
                    transform.viewPoint(fromNormalizedDevicePoint: point)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func appearance(of author: TrailClientAuthor?) -> DriverAppearance? {
        author.flatMap { touches.appearances.appearance(for: $0.instanceID) }
    }

    private func color(of author: TrailClientAuthor?) -> MirrorPlatformColor {
        appearance(of: author)?.color ?? .canvasAccent
    }
}

/// Each client's cursor on a mirror whose `place` maps an upright normalized device point to the
/// view (nil where it is hidden: the 3D model's other half): the touch pointer's picture
/// (`TouchPointerPicture`) in the client's color, through `ringShape` at that view point (a scale
/// on the flat mirror, the screen's projection in 3D), and the client's shape and name beside it.
/// Laid out in a top-leading `ZStack`.
struct RemoteTouchCursorLayer: View {
    let touches: MirrorRemoteTouches
    let now: TimeInterval
    /// The area the names keep inside, in the same view coordinates as `place`.
    let screen: CGRect
    /// Single-agent control mode keeps floating name tags off by default (the bottom control pill
    /// already names the controlling agent and avoids bezel clipping).
    var showsNameTags = false
    let ringShape: (CGPoint) -> CGAffineTransform?
    let place: (CGPoint) -> CGPoint?

    var body: some View {
        ForEach(touches.touches.cursors(at: now)) { cursor in
            if let appearance = touches.appearances.appearance(for: cursor.author.instanceID),
               let finger = place(cursor.point),
               // No shape where the screen's projection is degenerate (3D, edge-on): no name
               // without its cursor.
               let shape = ringShape(finger)
            {
                Group {
                    // Centered on the finger, like the pointer's hot spot.
                    Color.clear
                        .frame(width: 0, height: 0)
                        .overlay {
                            TouchPointerCursor(shape: shape, pressed: cursor.pressed, color: appearance.color)
                                .fixedSize()
                        }
                        .offset(x: finger.x, y: finger.y)
                    if showsNameTags, cursor.showsName {
                        RemoteTouchNameTag(author: cursor.author, appearance: appearance)
                            .modifier(TagPlacement(finger: finger, screen: screen))
                    }
                }
                .opacity(cursor.opacity)
            }
        }
    }
}

/// A remote touch's client, like a shared canvas's cursor label: its shape in white and its name
/// on its color (the mock's `DriverNameTag`).
struct RemoteTouchNameTag: View {
    let author: TrailClientAuthor
    let appearance: DriverAppearance

    var body: some View {
        HStack(spacing: 3) {
            // The same shape as in the device controls' presence pill.
            PresenceShape(kind: appearance.shape)
                .fill(.white)
                .frame(width: 7, height: 7)
            // The client's own name is data; without one, its kind.
            if let name = author.name { Text(verbatim: name) } else { Text(author.kindTitle) }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color(platform: appearance.color)))
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        .fixedSize()
    }
}

/// Puts the tag below and right of the ring under the finger, flipped to the other side near the
/// screen's right or bottom edge as the viewer sees it. The 2D screen turns with the held device
/// (`HeldDeviceView`); the name never does: it is laid out upright around the finger and turned
/// back by the hold, so a sideways iPhone's names still read level. (The 3D mirror's names sit
/// over the view, outside any turn: 0 there.)
private struct TagPlacement: ViewModifier {
    let finger: CGPoint
    let screen: CGRect

    @Environment(\.heldDeviceTurnDegrees) private var turnDegrees

    func body(content: Content) -> some View {
        let unit = TouchTrail.unit(width: screen.width, height: screen.height)
        let gap = TouchTrail.ringDiameter * unit * 0.5 + 2
        // The finger where the viewer sees it, normalized and upright, to pick the side.
        let radians = turnDegrees * .pi / 180
        let cx = (finger.x - screen.minX) / max(screen.width, 1) - 0.5
        let cy = (finger.y - screen.minY) / max(screen.height, 1) - 0.5
        let seenX = 0.5 + cx * cos(radians) - cy * sin(radians)
        let seenY = 0.5 + cx * sin(radians) + cy * cos(radians)
        let flipX = seenX > 0.6, flipY = seenY > 0.86
        let alignment = Alignment(horizontal: flipX ? .trailing : .leading, vertical: flipY ? .bottom : .top)
        Color.clear
            .frame(width: 0, height: 0)
            .overlay(alignment: alignment) {
                content
                    .alignmentGuide(flipX ? .trailing : .leading) { flipX ? $0[.trailing] + gap : $0[.leading] - gap }
                    .alignmentGuide(flipY ? .bottom : .top) { flipY ? $0[.bottom] + gap : $0[.top] - gap }
            }
            .rotationEffect(.degrees(-turnDegrees))
            .offset(x: finger.x, y: finger.y)
    }
}
