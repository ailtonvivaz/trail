import Foundation

/// What an element wait or an element-targeted action reports: the last state it saw.
public struct ElementStateBrief: Codable, Hashable, Sendable {
    public let state: ElementWaitState

    public init(state: ElementWaitState) {
        self.state = state
    }

    public init(_ outcome: ElementWaitOutcome) {
        self.init(state: outcome.state)
    }
}

/// The brief form of a wait: how it ended, whether the screen changed
/// and the screen after it, in the same shape an action with a wait carries. Not in it: the mode,
/// signal, observation count, timing and the `baseline` and visual references.
///
/// `failureCode` only when the wait failed; `element` only for an element wait.
public struct SynchronizationBrief: Codable, Hashable, Sendable {
    public let terminal: SynchronizationTerminal
    public let changed: Bool
    public let screen: ScreenBrief?
    public let failureCode: TrailClientErrorCode?
    public let element: ElementStateBrief?

    public init(
        terminal: SynchronizationTerminal,
        changed: Bool,
        screen: ScreenBrief? = nil,
        failureCode: TrailClientErrorCode? = nil,
        element: ElementStateBrief? = nil
    ) {
        self.terminal = terminal
        self.changed = changed
        self.screen = screen
        self.failureCode = failureCode
        self.element = element
    }

    public init(_ result: SynchronizationResult, format: PerceptionFormat = .compact) {
        self.init(
            terminal: result.terminal,
            changed: result.changed,
            screen: result.terminalSnapshot.map { ScreenBrief($0, format: format) },
            failureCode: result.failureCode,
            element: result.element.map(ElementStateBrief.init)
        )
    }

    public init(_ wait: SynchronizationWaitResult, format: PerceptionFormat = .compact) {
        self.init(wait.synchronization, format: format)
    }
}
