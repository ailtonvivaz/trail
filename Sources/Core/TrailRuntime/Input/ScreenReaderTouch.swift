/// How a touch meets a screen reader that explores by touch (VoiceOver, TalkBack), the same for
/// every client (CLI, MCP, scripts, the apps): every touch reaches the reader as a person's finger,
/// never past it, and the reader decides what it does. A tap moves the reader's focus to what is
/// under the finger and reads it; a double tap activates the focused element; a swipe moves
/// through the elements.
///
/// An element action is what a person does to that element with the reader on: a tap touches it
/// (the reader focuses and reads it); a double tap or a long press first touches it, so the
/// reader's own gesture (double tap to activate, double tap and hold) acts on this element and not
/// on whatever had the focus before. A physical touch at a point goes as it is. With the reader
/// off, or where the host's touches pass the reader (`ScreenReaderState.touchReachesReader`),
/// nothing changes.
public enum ScreenReaderTouch {
    /// Between the focusing touch and the gesture: past the reader's double-tap window (TalkBack's
    /// 300 ms, VoiceOver's alike) and the start of its focus speech, so the two never read as one
    /// gesture.
    public static let focusSettleNanoseconds: UInt64 = 450_000_000

    /// Whether a touch reaches the reader: it is on, and the host's touches go through it.
    public static func reachesReader(_ state: ScreenReaderState?) -> Bool {
        guard let state, state.enabled else { return false }
        return state.touchReachesReader != false
    }

    /// The touch a person makes on the element before `request`'s gesture so the reader's gesture
    /// acts on it: a tap on the same grounded element. Nil when there is none to make: the reader
    /// does not take the touch, the action is a tap (the focusing touch itself), or it types (the
    /// platform focuses its field).
    public static func focusRequest(
        before request: PlatformInputActionRequest,
        reader: ScreenReaderState?
    ) -> PlatformInputActionRequest? {
        guard reachesReader(reader), case let .element(action) = request.action else { return nil }
        switch action {
        case let .doubleTap(applicationID, target), let .longPress(applicationID, target, _):
            return PlatformInputActionRequest(
                actionID: request.actionID,
                action: .element(.tap(applicationID: applicationID, target: target)),
                grounding: request.grounding
            )
        case .tap, .type, .fill:
            return nil
        }
    }
}

// MARK: - Swipes

extension ScreenReaderTouch {
    /// A one-finger move that lifts within this is a swipe to the reader (next, previous, a rotor step); one
    /// that stays down longer explores, the reader following the finger. A person's swipe takes about 100 ms
    /// and exploring takes seconds; a mouse drag on a mirror takes 200 to 300 ms, which the reader would
    /// read as exploring (VoiceOver reads a swipe only up to about 200 ms).
    public static let swipeWindowNanoseconds: UInt64 = 400_000_000
    /// How long a swipe takes when it reaches the reader: well inside VoiceOver's and TalkBack's windows.
    public static let swipeMilliseconds: UInt64 = 100

    /// `request` as the reader takes it: a one-finger swipe that lifts within `swipeWindowNanoseconds`
    /// reaches the reader at a person's swipe speed. Everything else, and a swipe meant to scroll past the
    /// reader, is unchanged.
    public static func readerRequest(
        _ request: InputActionRequest,
        reader: ScreenReaderState?
    ) throws -> InputActionRequest {
        guard reachesReader(reader),
              !request.scrollsPastScreenReader,
              case let .physical(.swipe(from, to, duration)) = request.action,
              duration.milliseconds > swipeMilliseconds,
              duration.milliseconds * 1_000_000 <= swipeWindowNanoseconds
        else { return request }
        return try InputActionRequest(
            actionID: request.actionID,
            action: .physical(.swipe(from: from, to: to, duration: InputDuration(milliseconds: swipeMilliseconds))),
            completion: request.completion,
            scrollIntoView: request.scrollIntoView,
            expectScreenReader: request.expectScreenReader,
            scrollsPastScreenReader: request.scrollsPastScreenReader
        )
    }
}

// MARK: - Live pointer

/// A live one-finger pointer (a mirror) with the reader on, held back until it shows what it is, so the
/// reader gets the gesture a person's finger makes:
///
/// - lifts within `ScreenReaderTouch.swipeWindowNanoseconds` after moving: a swipe, sent at a person's speed;
/// - lifts within it without moving: the tap as it was, with its own length (so a double tap stays one);
/// - still down at the end of the window: the finger goes down where it is now and follows live (exploring,
///   or touch and hold).
///
/// Several fingers, and every gesture with the reader off, pass as they come.
struct ScreenReaderPointerShaper: Sendable {
    /// An event to send, `offsetNanoseconds` after the decision.
    struct Timed: Sendable, Hashable {
        let event: InteractivePointerEvent
        let offsetNanoseconds: UInt64
    }

    enum Output: Sendable, Hashable {
        /// Send the event now.
        case pass
        /// Send nothing yet.
        case hold
        /// Send these, in order, each at its offset.
        case send([Timed])
    }

    /// A finger that moved less than this (normalized) is a tap.
    static let tapDistance = 0.01
    static let swipeSteps: UInt64 = 5

    private struct Held: Sendable {
        let began: InteractivePointerEvent
        let beganAt: UInt64
        var last: InteractivePointerEvent
        var farthest = 0.0
    }

    private var held: [String: Held] = [:]

    /// When a held gesture decides it explores, without a new event: `nil` when nothing is held.
    func deadline(of gestureID: String) -> UInt64? {
        held[gestureID].map { $0.beganAt &+ ScreenReaderTouch.swipeWindowNanoseconds }
    }

    mutating func receive(_ event: InteractivePointerEvent, at now: UInt64, readerReaches: Bool) throws -> Output {
        guard var gesture = held[event.gestureID] else {
            guard event.phase == .began, event.fingerCount == 1, readerReaches else { return .pass }
            held[event.gestureID] = Held(began: event, beganAt: now, last: event)
            return .hold
        }
        guard event.fingerCount == 1 else {
            // A second finger: the gesture is no longer the reader's one-finger swipe or tap.
            held[event.gestureID] = nil
            return .send([Timed(event: gesture.began, offsetNanoseconds: 0), Timed(event: event, offsetNanoseconds: 0)])
        }
        gesture.farthest = max(gesture.farthest, Self.distance(gesture.began.point, event.point))
        gesture.last = event
        let elapsed = now &- gesture.beganAt
        switch event.phase {
        case .began, .moved:
            guard elapsed >= ScreenReaderTouch.swipeWindowNanoseconds else {
                held[event.gestureID] = gesture
                return .hold
            }
            held[event.gestureID] = nil
            return .send([Timed(event: try Self.began(event), offsetNanoseconds: 0)])
        case .cancelled:
            // Nothing reached the device: nothing to lift.
            held[event.gestureID] = nil
            return .send([])
        case .ended:
            held[event.gestureID] = nil
            if elapsed >= ScreenReaderTouch.swipeWindowNanoseconds {
                // Decided late (no event came in between): a touch and hold where it lifted.
                return .send([
                    Timed(event: try Self.began(event), offsetNanoseconds: 0),
                    Timed(event: event, offsetNanoseconds: elapsed &- ScreenReaderTouch.swipeWindowNanoseconds),
                ])
            }
            guard gesture.farthest >= Self.tapDistance else {
                return .send([
                    Timed(event: gesture.began, offsetNanoseconds: 0),
                    Timed(event: event, offsetNanoseconds: elapsed),
                ])
            }
            return .send(try Self.swipe(from: gesture.began, to: event))
        }
    }

    /// The window ran out with the finger still down: it goes down where it is now.
    mutating func expire(_ gestureID: String, at now: UInt64) throws -> [Timed] {
        guard let gesture = held[gestureID], now &- gesture.beganAt >= ScreenReaderTouch.swipeWindowNanoseconds else {
            return []
        }
        held[gestureID] = nil
        return [Timed(event: try Self.began(gesture.last), offsetNanoseconds: 0)]
    }

    private static func began(_ event: InteractivePointerEvent) throws -> InteractivePointerEvent {
        try InteractivePointerEvent(
            gestureID: event.gestureID,
            sequence: event.sequence,
            phase: .began,
            point: event.point
        )
    }

    /// From where the finger went down to where it lifted, in a straight line at a person's speed.
    private static func swipe(from began: InteractivePointerEvent, to ended: InteractivePointerEvent) throws -> [Timed] {
        let step = ScreenReaderTouch.swipeMilliseconds * 1_000_000 / swipeSteps
        var timed = [Timed(event: began, offsetNanoseconds: 0)]
        for index in 1 ..< swipeSteps {
            let share = Double(index) / Double(swipeSteps)
            let point = try NormalizedPoint(
                x: began.point.x + (ended.point.x - began.point.x) * share,
                y: began.point.y + (ended.point.y - began.point.y) * share
            )
            timed.append(Timed(
                event: try InteractivePointerEvent(
                    gestureID: began.gestureID,
                    sequence: began.sequence &+ index,
                    phase: .moved,
                    point: point
                ),
                offsetNanoseconds: step * index
            ))
        }
        timed.append(Timed(event: ended, offsetNanoseconds: step * swipeSteps))
        return timed
    }

    private static func distance(_ a: NormalizedPoint, _ b: NormalizedPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }
}
