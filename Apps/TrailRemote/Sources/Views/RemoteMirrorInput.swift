import SwiftUI
import TrailMedia
import TrailMirror

/// The fingers on the device's flat screen: one pointer frame per touch event with every finger down
/// (`RemoteFingerRouter` → `RemoteDeviceWorkspace.pointerFrame`), so the device recognizes taps,
/// long presses, swipes and pinches itself, and one finger can lift while another keeps dragging
/// (up to five; a sixth is ignored). Each finger's touch is drawn under it (`RemoteTouchTrails`,
/// TrailMedia's `TouchTrail`, as the Desktop and the exports draw it). A hardware keyboard types
/// into the device (`deviceKeyboardInput`). The canvas and Full Screen both lay it over the screen;
/// `devicePoint` maps a point of this view to the device's upright normalized point, nil off the
/// picture, and `place` maps a normalized point back to this view. The software keyboard is left
/// out until it is solved (study.md §4.1).
struct RemoteScreenTouchInput: View {
    let workspace: RemoteDeviceWorkspace
    let acceptsInput: Bool
    let devicePoint: (CGPoint) -> CGPoint?
    let place: (CGPoint) -> CGPoint
    /// Esc on a hardware keyboard, instead of going to the device (Full Screen's way out).
    var onEscape: (() -> Void)?
    /// Where off the screen a finger may land and still swipe in, in window space; nil for the
    /// whole window (Full Screen).
    var reachArea: () -> CGRect? = { nil }

    @State private var router = RemoteFingerRouter(edge: .crossesEdge)
    @State private var trails = RemoteTouchTrails()
    /// A finger landed: the keyboard focus follows.
    @State private var focusRequest = 0

    private var effectiveAcceptsInput: Bool {
        acceptsInput && !workspace.refusesInput
    }

    var body: some View {
        ZStack {
            MultiTouchSurface(reachArea: reachArea, onTouchDown: { focusRequest += 1 }) { contacts in
                if let block = workspace.touchBlock {
                    if contacts.contains(where: { $0.phase == .began && devicePoint($0.location) != nil }) {
                        workspace.presence.notifyBlockedTouch(block)
                    }
                    return
                }
                router.handle(contacts, workspace: workspace, acceptsInput: effectiveAcceptsInput, point: devicePoint) {
                    trails.apply($0)
                }
            }
            RemoteTouchTrailsView(trails: $trails, place: place)
        }
        .deviceKeyboardInput(for: workspace, acceptsInput: effectiveAcceptsInput, focusRequest: focusRequest, onEscape: onEscape)
        .onChange(of: acceptsInput && workspace.touchBlock == nil) { _, accepts in
            if !accepts { cancelTouches() }
        }
        .onDisappear { cancelTouches() }
    }

    /// The device's touch is cancelled and the drawing goes (the view left, or input stopped).
    private func cancelTouches() {
        router.cancelAll(workspace: workspace) { trails.apply($0) }
        trails.clear()
    }
}

/// A finger on a foldable's 3D mirror: one that lands on the lit screen touches the device there
/// (the point mapped through the 3D screen; each finger on its own, as on the flat screen); one
/// that lands anywhere else turns the model, which settles in the nearest official placement when
/// let go and turns the device with it. Two fingers off the screen twisting roll the model. The
/// hinge grip and the drawing are the canvas's (`FoldMirrorCanvas`), which draws one touch: the
/// first finger on the screen.
struct RemoteFoldInput: View {
    let workspace: RemoteDeviceWorkspace
    let driver: FoldDeviceDriver
    @Binding var touch: TouchTrail
    let acceptsInput: Bool

    @State private var router = RemoteFoldTouchRouter()
    #if DEBUG
    @AppStorage(RemoteFoldTouchRouter.showsEdgeBandKey) private var showsEdgeBand = false
    #endif
    /// The model settled in an official placement after a turn: the haptic's trigger.
    @State private var settleCount = 0
    @State private var focusRequest = 0

    init(workspace: RemoteDeviceWorkspace, driver: FoldDeviceDriver, touch: Binding<TouchTrail>, acceptsInput: Bool) {
        self.workspace = workspace
        self.driver = driver
        _touch = touch
        self.acceptsInput = acceptsInput
    }

    private var effectiveAcceptsInput: Bool {
        acceptsInput && !workspace.refusesInput
    }

    var body: some View {
        // Off the lit screen a finger turns the model, so nothing off this surface is its own.
        ZStack {
            MultiTouchSurface(reachArea: { .null }, onTouchDown: { focusRequest += 1 }) { contacts in
                if let block = workspace.touchBlock {
                    if contacts.contains(where: {
                        $0.phase == .began && (driver.mirror.normalizedDevicePoint(atViewPoint: $0.location) != nil
                            || RemoteFoldTouchRouter.isNearScreen($0.location, mirror: driver.mirror))
                    }) {
                        workspace.presence.notifyBlockedTouch(block)
                    }
                    return
                }
                let settled = router.handle(
                    contacts,
                    workspace: workspace,
                    driver: driver,
                    acceptsInput: effectiveAcceptsInput,
                    drawing: { drawn(by: $0) }
                )
                if settled { settleCount += 1 }
            }
            #if DEBUG
            if showsEdgeBand {
                FoldEdgeBandDebugView(mirror: driver.mirror).allowsHitTesting(false)
            }
            #endif
        }
        .deviceKeyboardInput(for: workspace, acceptsInput: effectiveAcceptsInput, focusRequest: focusRequest)
        .remoteHaptic(trigger: settleCount) { _, _ in RemoteFeedback.settle }
        .onChange(of: acceptsInput && workspace.touchBlock == nil) { _, accepts in
            if !accepts { endGestures() }
        }
        .onDisappear { endGestures() }
    }

    /// The canvas's one touch follows the first finger on the screen.
    private func drawn(by change: RemoteFingerRouter.Trail) {
        let time = MirrorTouchClock.now
        switch change {
        case let .began(id, point):
            guard router.drawingID == nil else { return }
            router.drawingID = id
            touch.began(at: point, time: time)
        case let .moved(id, point):
            if id == router.drawingID { touch.moved(to: point, time: time) }
        case let .ended(id, point):
            guard id == router.drawingID else { return }
            router.drawingID = nil
            touch.ended(at: point, time: time)
        case let .removed(id):
            guard id == router.drawingID else { return }
            router.drawingID = nil
            touch.clear()
        case .cleared:
            router.drawingID = nil
            touch.clear()
        }
    }

    /// The view went away mid-gesture: the device's touch is cancelled and a turn lets go.
    private func endGestures() {
        router.cancelAll(workspace: workspace, driver: driver) { drawn(by: $0) }
        touch.clear()
    }
}

/// Where each finger on a foldable's mirror goes: to the device (landed on the lit screen or in the
/// band around it), to turning the model (landed farther out: the first pans, two roll) or nowhere.
@MainActor
final class RemoteFoldTouchRouter {
    private enum Route {
        case device
        case turn
        case ignored
    }

    /// How far around the lit screen a finger still goes to the device: an edge swipe starts just
    /// off the display, and on the 3D model that landing would turn it. A
    /// finger in the band reaches the device where it crosses onto the screen, as on the flat mirror.
    /// 36 pt, chosen on an iPhone with the band drawn (debug menu). Debug:
    /// `-debug.fold3d.edgeBand <points>` tries another width.
    static var edgeBand: CGFloat {
        #if DEBUG
        let tried = UserDefaults.standard.double(forKey: "debug.fold3d.edgeBand")
        if tried > 0 { return tried }
        #endif
        return 36
    }

    #if DEBUG
    /// The debug menu's switch that draws the band over the model (`FoldEdgeBandDebugView`); off.
    static let showsEdgeBandKey = "debug.fold3d.showEdgeBand"
    #endif

    private let fingers = RemoteFingerRouter(edge: .crossesEdge)
    private var routes: [UInt8: Route] = [:]
    /// The finger panning the model, and where it landed.
    private var panID: UInt8?
    private var panStart = CGPoint.zero
    /// The two fingers rolling the model, the angle between them last seen and the roll so far
    /// (degrees, clockwise on screen).
    private var rollIDs: (UInt8, UInt8)?
    private var rollLast = 0.0
    private var rollTotal = 0.0
    /// The finger the canvas's touch is drawn for.
    var drawingID: UInt8?

    /// Routes a frame; true when a turn let go and the model settled.
    func handle(
        _ contacts: [SurfaceContact],
        workspace: RemoteDeviceWorkspace,
        driver: FoldDeviceDriver,
        acceptsInput: Bool,
        drawing: (RemoteFingerRouter.Trail) -> Void
    ) -> Bool {
        var settled = false
        for contact in contacts where routes[contact.id] == nil {
            if !acceptsInput {
                routes[contact.id] = .ignored
            } else if driver.mirror.normalizedDevicePoint(atViewPoint: contact.location) != nil
                || Self.isNearScreen(contact.location, mirror: driver.mirror)
            {
                routes[contact.id] = .device
            } else {
                routes[contact.id] = .turn
            }
        }

        let device = contacts.filter { routes[$0.id] == .device }
        if !device.isEmpty {
            fingers.handle(
                device,
                workspace: workspace,
                acceptsInput: acceptsInput,
                point: { driver.mirror.normalizedDevicePoint(atViewPoint: $0) },
                trail: drawing
            )
        }

        let turning = contacts.filter { routes[$0.id] == .turn }
        for contact in turning {
            if contact.id == panID {
                if Self.lifted(contact) {
                    panID = nil
                    if driver.endTurn(.pan) { settled = true }
                } else {
                    driver.turned(pan: CGSize(
                        width: contact.location.x - panStart.x,
                        height: contact.location.y - panStart.y
                    ))
                }
            } else if panID == nil, contact.phase == .began {
                guard driver.beginTurn(.pan) else {
                    routes[contact.id] = .ignored
                    continue
                }
                panID = contact.id
                panStart = contact.location
                driver.turned(pan: .zero)
            }
        }

        let live = turning.filter { !Self.lifted($0) && routes[$0.id] == .turn }
        if let (first, second) = rollIDs {
            let a = live.first { $0.id == first }
            let b = live.first { $0.id == second }
            if let a, let b {
                let angle = Self.angle(a.location, b.location)
                rollTotal += Self.wrapped(angle - rollLast)
                rollLast = angle
                // SwiftUI's rotation runs clockwise on screen; the turn counts counterclockwise.
                driver.turned(roll: -rollTotal)
            } else {
                rollIDs = nil
                if driver.endTurn(.roll) { settled = true }
            }
        } else if live.count >= 2, acceptsInput, driver.beginTurn(.roll) {
            rollIDs = (live[0].id, live[1].id)
            rollLast = Self.angle(live[0].location, live[1].location)
            rollTotal = 0
        }

        for contact in contacts where Self.lifted(contact) { routes[contact.id] = nil }
        return settled
    }

    /// The view went away mid-gesture: the device's touch is cancelled and a turn lets go.
    func cancelAll(
        workspace: RemoteDeviceWorkspace,
        driver: FoldDeviceDriver,
        drawing: (RemoteFingerRouter.Trail) -> Void
    ) {
        fingers.cancelAll(workspace: workspace, trail: drawing)
        if panID != nil {
            panID = nil
            driver.endTurn(.pan)
        }
        if rollIDs != nil {
            rollIDs = nil
            driver.endTurn(.roll)
        }
        routes.removeAll()
    }

    private static func lifted(_ contact: SurfaceContact) -> Bool {
        contact.phase == .ended || contact.phase == .cancelled
    }

    /// Whether `location` is within `edgeBand` of the lit screen as the model shows it now (turned,
    /// folded, in perspective): its distance to the screen's outline in the view (`screenOutline`).
    /// Runs once per finger that lands off the screen: sixteen kept mesh places posed and projected
    /// (no ray, no mesh search), then plane geometry.
    static func isNearScreen(_ location: CGPoint, mirror: FoldMirrorController) -> Bool {
        distance(from: location, toOutline: screenOutline(mirror)) <= edgeBand
    }

    /// The outline's points in the upright normalized screen, clockwise from the top left: each
    /// corner kept inside the screen's rounded corner (a point in the curve is off the screen and
    /// lands nowhere), three along each side just inside the edge so a folding inner screen bends
    /// with its hinge.
    private static let outlinePoints: [CGPoint] = {
        let edge: CGFloat = 0.01, corner: CGFloat = 0.05
        let along: [CGFloat] = [0.25, 0.5, 0.75]
        return [CGPoint(x: corner, y: corner)] + along.map { CGPoint(x: $0, y: edge) }
            + [CGPoint(x: 1 - corner, y: corner)] + along.map { CGPoint(x: 1 - edge, y: $0) }
            + [CGPoint(x: 1 - corner, y: 1 - corner)] + along.reversed().map { CGPoint(x: $0, y: 1 - edge) }
            + [CGPoint(x: corner, y: 1 - corner)] + along.reversed().map { CGPoint(x: edge, y: $0) }
    }()

    /// Points of the lit screen's edge, in order around it, where the view shows them now.
    static func screenOutline(_ mirror: FoldMirrorController) -> [CGPoint] {
        mirror.screenOutline(throughNormalizedDevicePoints: outlinePoints)
    }

    /// The distance from `point` to the closed outline through `outline` (infinite without one).
    static func distance(from point: CGPoint, toOutline outline: [CGPoint]) -> CGFloat {
        guard let first = outline.first else { return .infinity }
        guard outline.count > 1 else { return hypot(point.x - first.x, point.y - first.y) }
        var nearest = CGFloat.infinity
        for index in outline.indices {
            let a = outline[index]
            let b = outline[(index + 1) % outline.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            let t = length > 0 ? max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length)) : 0
            nearest = min(nearest, hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy)))
        }
        return nearest
    }

    private static func angle(_ a: CGPoint, _ b: CGPoint) -> Double {
        atan2(b.y - a.y, b.x - a.x) * 180 / .pi
    }

    /// The shortest way round, in -180...180.
    private static func wrapped(_ delta: Double) -> Double {
        var delta = delta
        while delta > 180 { delta -= 360 }
        while delta < -180 { delta += 360 }
        return delta
    }
}

#if DEBUG
/// Debug only: the lit screen's outline (green) and the band around it whose fingers go to the
/// device (orange), the same outline `RemoteFoldTouchRouter` measures, redrawn twice a second as
/// the model turns and folds.
private struct FoldEdgeBandDebugView: View {
    let mirror: FoldMirrorController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
            Canvas { context, _ in
                // Read so each tick draws again: the model turns and folds without this view knowing.
                _ = timeline.date
                let outline = RemoteFoldTouchRouter.screenOutline(mirror)
                guard outline.count > 2 else { return }
                var path = Path()
                path.addLines(outline)
                path.closeSubpath()
                context.stroke(
                    path,
                    with: .color(.orange.opacity(0.35)),
                    style: StrokeStyle(lineWidth: RemoteFoldTouchRouter.edgeBand * 2, lineJoin: .round)
                )
                context.fill(path, with: .color(.green.opacity(0.18)))
            }
        }
    }
}
#endif
