import CoreGraphics
import TrailClient
import TrailLogging
import TrailMirror

/// Which fingers of a surface are touching the device, and what each does there: one pointer
/// frame per touch event with every finger down (`RemoteDeviceWorkspace.pointerFrame`), each
/// finger with its own phase, so one can lift while another keeps dragging. The surface's
/// fingers come as `SurfaceContact`s in view space; `point` maps one to the device's upright
/// normalized point, nil off the picture.
@MainActor
final class RemoteFingerRouter {
    /// What a finger does at the picture's edge.
    enum EdgePolicy {
        /// The touch follows the finger across the edge both ways: a finger that comes down off the
        /// picture lands where it crosses in, and one that slides off stays down where it crossed out
        /// until it lifts or comes back. Touched is touched, lifted is lifted.
        case crossesEdge
        /// The touch holds the last point inside until the finger lifts or comes back.
        case holdsLastPoint
    }

    /// What the drawing under the fingers should do (`RemoteTouchTrails`).
    enum Trail {
        case began(UInt8, CGPoint)
        case moved(UInt8, CGPoint)
        case ended(UInt8, CGPoint)
        case removed(UInt8)
        case cleared
    }

    private static let log = TrailLogger(.app, "mirror.input")

    private let edge: EdgePolicy
    /// The fingers on the device, each with its last device point.
    private var active: [UInt8: CGPoint] = [:]
    /// Fingers that go nowhere until they lift (past the edge, refused, taken by a gesture).
    private var ignored: Set<UInt8> = []
    /// Fingers that came down off the picture (on the bezel or around it) and have not reached it yet,
    /// with their last view location. With `crossesEdge` one that slides in lands where it crossed the
    /// edge (`ScreenEdgeEntry`, as on Trail Desktop), so the device gets an edge swipe.
    private var outside: [UInt8: CGPoint] = [:]
    /// Each finger's last view location on the picture, where `crossesEdge` finds the crossing out.
    private var lastInside: [UInt8: CGPoint] = [:]
    private var epoch: Int?

    init(edge: EdgePolicy) {
        self.edge = edge
    }

    /// Fingers now on the device.
    var activeIDs: Set<UInt8> { Set(active.keys) }

    func handle(
        _ contacts: [SurfaceContact],
        workspace: RemoteDeviceWorkspace,
        acceptsInput: Bool,
        point: (CGPoint) -> CGPoint?,
        trail: (Trail) -> Void
    ) {
        if epoch != workspace.pointerEpoch {
            // A gesture of this client took the fingers down now (the device already got `cancelled`):
            // they stay ignored until each lifts.
            if epoch != nil {
                for contact in contacts where contact.phase != .began { ignored.insert(contact.id) }
                active.removeAll()
                lastInside.removeAll()
                trail(.cleared)
            }
            epoch = workspace.pointerEpoch
        }

        var frame: [ScreenPointerContact] = []
        var began: [UInt8] = []
        func add(_ id: UInt8, _ phase: ScreenPointerPhase, _ at: CGPoint) {
            do {
                try frame.append(ScreenPointerContact(id: id, phase: phase, point: NormalizedPoint(x: at.x, y: at.y)))
            } catch {
                Self.log.debug("Pointer contact dropped id=\(id, privacy: .private) error=\(error: error)")
            }
        }

        for contact in contacts {
            let id = contact.id
            let lifted = contact.phase == .ended || contact.phase == .cancelled
            if ignored.contains(id) {
                if lifted { ignored.remove(id) }
                continue
            }
            let mapped = point(contact.location)
            // Each landing and lift, on the screen or off it: where a stuck or lost finger starts.
            if contact.phase != .moved {
                Self.log.debug("Finger id=\(Int(id), privacy: .public) began=\(contact.phase == .began, privacy: .public) ended=\(contact.phase == .ended, privacy: .public) cancelled=\(contact.phase == .cancelled, privacy: .public) onScreen=\(mapped != nil, privacy: .public) fromOutside=\(self.outside[id] != nil, privacy: .public) toDevice=\(self.active[id] != nil, privacy: .public)")
            } else if mapped != nil, outside[id] != nil {
                Self.log.debug("Finger id=\(Int(id), privacy: .public) crossed onto the screen")
            }
            guard let last = active[id] else {
                if lifted {
                    outside[id] = nil
                    continue
                }
                guard acceptsInput, let mapped else {
                    if edge == .crossesEdge, contact.phase == .began || outside[id] != nil {
                        outside[id] = contact.location
                    }
                    continue
                }
                // Not on the device yet: it lands where it first is on the picture, or where it crossed
                // the edge when it came down outside.
                let landing = outside.removeValue(forKey: id)
                    .flatMap { ScreenEdgeEntry.point(from: $0, to: contact.location, devicePoint: point) } ?? mapped
                active[id] = landing
                lastInside[id] = contact.location
                began.append(id)
                add(id, .began, landing)
                trail(.began(id, landing))
                continue
            }
            switch contact.phase {
            case .cancelled:
                active[id] = nil
                lastInside[id] = nil
                add(id, .cancelled, last)
                trail(.removed(id))
            case .ended:
                let end = mapped ?? last
                active[id] = nil
                lastInside[id] = nil
                add(id, .ended, end)
                trail(.ended(id, end))
            case .began, .moved:
                if let mapped {
                    active[id] = mapped
                    lastInside[id] = contact.location
                    add(id, .moved, mapped)
                    trail(.moved(id, mapped))
                } else if edge == .crossesEdge, let inside = lastInside[id],
                          let exit = ScreenEdgeEntry.point(from: contact.location, to: inside, devicePoint: point) {
                    // Off the picture with the finger still down: the touch stays where it crossed out.
                    active[id] = exit
                    add(id, .moved, exit)
                    trail(.moved(id, exit))
                } else {
                    add(id, .moved, last)
                }
            }
        }

        guard !frame.isEmpty, !workspace.pointerFrame(frame) else { return }
        // The device cannot take it now: the fingers that tried to land stay out until they lift.
        for id in began {
            active[id] = nil
            lastInside[id] = nil
            ignored.insert(id)
            trail(.removed(id))
        }
    }

    /// The surface went away mid-touch: the device's touch is cancelled.
    func cancelAll(workspace: RemoteDeviceWorkspace, trail: (Trail) -> Void) {
        guard !active.isEmpty else { return }
        active.removeAll()
        lastInside.removeAll()
        workspace.pointerCancelled()
        trail(.cleared)
    }
}

extension RemoteTouchTrails {
    mutating func apply(_ change: RemoteFingerRouter.Trail) {
        let time = MirrorTouchClock.now
        switch change {
        case let .began(id, point): began(id, at: point, time: time)
        case let .moved(id, point): moved(id, to: point, time: time)
        case let .ended(id, point): ended(id, at: point, time: time)
        case let .removed(id): remove(id)
        case .cleared: clear()
        }
    }
}
