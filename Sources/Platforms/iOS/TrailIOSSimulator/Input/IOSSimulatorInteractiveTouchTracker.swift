import TrailRuntime

/// Turns the per-finger frames of a live pointer gesture into the writes the `dtuhidd` transport
/// makes, without touching a wire (so it is testable on its own).
///
/// Two wires carry a touch on Xcode 27: the single-finger digitizer event and the 0x09 contact
/// report (`IOSSimulatorTouchscreenWire.contactsReport`). Only the digitizer carries the edge mark
/// that makes the system's edge gestures (Home, Notification Center, Back) fire; a 0x09 swipe from
/// the bottom edge is an ordinary touch in the app (measured on Xcode 27).
/// So a gesture whose first finger lands away from every edge is on 0x09 from its first frame (a
/// pinch that starts with one finger never hands over), and one that starts on an edge stays on the
/// digitizer path while it is the only finger. When a second finger comes down
/// (a frame with a `began` contact beside a finger that is already down) the first finger is
/// lifted on the digitizer path and every active finger is put down again in one 0x09 report
/// (`touching`), with the identifiers the frames carry. The hand-over is a lift plus a new touch
/// for the first finger: the digitizer path and the 0x09 path keep separate contact state in the
/// guest, so there is no way to continue one finger across them. The gesture then stays on 0x09
/// until it ends, even when it is back to one finger, so the finger that stays down is never
/// moved between wires again. A gesture that starts with two or more fingers is on 0x09 from its
/// first frame.
///
/// With VoiceOver on, a first finger stays on the digitizer path wherever it lands: VoiceOver reads a
/// finger at rest (a tap, a double tap) only from the digitizer, and ignores it on 0x09 (measured on
/// Xcode 27; a moving finger reached it on both). A second finger hands over as above.
///
/// On 0x09 a finger that lifts is reported once with `touching == false` in the frame it ends and
/// is left out of the following frames, which the stream's frames already do.
struct IOSSimulatorInteractiveTouchTracker: Sendable {
    enum Stage: Sendable, Equatable {
        case down
        case move
        case up
    }

    struct Contact: Sendable, Equatable {
        let id: UInt8
        let point: NormalizedPoint
        let touching: Bool
    }

    enum Step: Sendable, Equatable {
        /// One finger on the digitizer path.
        case single(NormalizedPoint, Stage)
        /// Every finger of the frame on the 0x09 path; lifted fingers carry `touching == false`.
        case contacts([Contact])
    }

    private(set) var isMultiContact = false
    /// A first finger stays on the digitizer path wherever it lands (VoiceOver is on).
    private let singleFingerOnDigitizer: Bool
    /// Whether a finger landing at this point starts on a screen edge (in the digitizer's space).
    private let startsOnEdge: @Sendable (NormalizedPoint) -> Bool

    init(singleFingerOnDigitizer: Bool = false, startsOnEdge: @escaping @Sendable (NormalizedPoint) -> Bool) {
        self.singleFingerOnDigitizer = singleFingerOnDigitizer
        self.startsOnEdge = startsOnEdge
    }
    /// Fingers still down after the last frame, with their last point.
    private(set) var active: [Contact] = []

    /// The writes one frame needs, in order.
    mutating func advance(_ event: InteractivePointerEvent) -> [Step] {
        let frame = event.contacts.map {
            Contact(id: $0.id, point: $0.point, touching: Self.isDown($0.phase))
        }
        var steps: [Step] = []
        let wasEmpty = active.isEmpty
        if !isMultiContact, wasEmpty, frame.count == 1, frame[0].touching, !singleFingerOnDigitizer,
           !startsOnEdge(frame[0].point)
        {
            isMultiContact = true
        }
        if !isMultiContact {
            if frame.count == 1 {
                let contact = frame[0]
                let stage: Stage = wasEmpty && contact.touching ? .down : (contact.touching ? .move : .up)
                active = contact.touching ? [contact] : []
                return [.single(contact.point, stage)]
            }
            // A second finger: hand the first one over to 0x09.
            if !wasEmpty, let first = active.first {
                let landed = frame.first { $0.id == first.id }?.point ?? first.point
                steps.append(.single(landed, .up))
            }
            isMultiContact = true
        }
        steps.append(.contacts(frame))
        active = frame.filter(\.touching)
        return steps
    }

    /// The writes that put every finger still down back up (a gesture cut short).
    func release() -> [Step] {
        guard !active.isEmpty else { return [] }
        if isMultiContact {
            return [.contacts(active.map { Contact(id: $0.id, point: $0.point, touching: false) })]
        }
        return [.single(active[0].point, .up)]
    }

    private static func isDown(_ phase: InteractivePointerPhase) -> Bool {
        phase == .began || phase == .moved
    }
}
