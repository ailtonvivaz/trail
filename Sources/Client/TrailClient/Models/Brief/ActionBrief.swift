import Foundation

/// What the field holds after a `type` or `fill`, as read: never compared with the text sent, since
/// an input mask may format it. `secure` and `clipped` appear only when true.
public struct FieldBrief: Codable, Hashable, Sendable {
    /// Absent for a secure field.
    public let value: String?
    public let secure: Bool?
    public let clipped: Bool?

    public init(value: String?, secure: Bool? = nil, clipped: Bool? = nil) {
        self.value = value
        self.secure = secure == true ? true : nil
        self.clipped = clipped == true ? true : nil
    }

    public init(_ reading: TypedFieldReading) {
        self.init(value: reading.value, secure: reading.secure, clipped: reading.clipped)
    }
}

/// The brief form of an input receipt. With no wait
/// (`completion: dispatch`) it is only the verdict (`outcome`); with a wait it adds whether the
/// screen changed, how the wait ended and the screen after the action.
///
/// Only when they exist: `failureCode` (the wait after the action failed: `terminal` is `failed`),
/// `matchedBy` (the tolerant fallback; an exact match is the default), `field` (the text field after `type`/`fill`), `scrolled` (`scrollIntoView` scrolled first) and `element.state` (an element wait).
/// Not in it: ids of the action, session, generation and sequence, the echo of the request,
/// timing, geometry and `metadata`.
public struct ActionBrief: Codable, Hashable, Sendable {
    public let outcome: InputOutcome
    public let changed: Bool?
    public let terminal: SynchronizationTerminal?
    public let failureCode: TrailClientErrorCode?
    public let screen: ScreenBrief?
    public let matchedBy: ElementMatchKind?
    public let field: FieldBrief?
    public let scrolled: ScrollMovement?
    public let element: ElementStateBrief?

    public init(
        outcome: InputOutcome,
        changed: Bool? = nil,
        terminal: SynchronizationTerminal? = nil,
        failureCode: TrailClientErrorCode? = nil,
        screen: ScreenBrief? = nil,
        matchedBy: ElementMatchKind? = nil,
        field: FieldBrief? = nil,
        scrolled: ScrollMovement? = nil,
        element: ElementStateBrief? = nil
    ) {
        self.outcome = outcome
        self.changed = changed
        self.terminal = terminal
        self.failureCode = failureCode
        self.screen = screen
        self.matchedBy = matchedBy
        self.field = field
        self.scrolled = scrolled
        self.element = element
    }

    public init(_ receipt: ActionReceipt, format: PerceptionFormat = .compact) {
        // A `dispatch` result carries no verdict of a wait: nothing was waited for.
        let wait = receipt.synchronization.flatMap { $0.mode == .dispatch ? nil : $0 }
        let brief = wait.map { SynchronizationBrief($0, format: format) }
        self.init(
            outcome: receipt.outcome,
            // A wait that failed did not observe the screen after the action: whether it changed is
            // unknown, and `unchanged` would be a claim nobody checked.
            changed: brief?.terminal == .failed ? nil : brief?.changed,
            terminal: brief?.terminal,
            failureCode: brief?.failureCode,
            screen: brief?.screen,
            matchedBy: receipt.resolution?.matchedBy.flatMap { $0 == .exact ? nil : $0 },
            field: receipt.typedField.map(FieldBrief.init),
            scrolled: receipt.scroll.map(ScrollMovement.init),
            element: brief?.element
        )
    }
}
