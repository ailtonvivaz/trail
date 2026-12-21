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
