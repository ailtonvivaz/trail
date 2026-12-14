import Foundation

/// One step of a batch, in the brief form: what it was and how it ended.
///
/// Only when they exist: `id`, `title`, `code` and `message` (the step failed or was cancelled),
/// `effectUncertain` and `note`. Not in it: the tool (the summary starts with it) and the duration.
public struct ActionBatchStepBrief: Codable, Hashable, Sendable {
    public let summary: String
    public let verdict: TrailActionBatchStepVerdict
    public let id: String?
    public let title: String?
    public let code: String?
    public let message: String?
    public let effectUncertain: Bool?
    public let note: String?

    public init(_ step: TrailActionBatchStepResult) {
        summary = step.summary
        verdict = step.verdict
        id = step.id
        title = step.title
        code = step.code
        message = step.message
        effectUncertain = step.effectUncertain == true ? true : nil
        note = step.note
    }
}

/// The brief form of a batch: its verdict, a line per step, the step that stopped it (1-based, as
/// a person counts) and the screen after the last step that ran. Steps skipped after a stop are
/// counted, not listed. Not in it: timestamps, the device and the full answer of each step
/// (`get_batch` / `trail batch show` read them by `batchId`).
public struct ActionBatchBrief: Codable, Hashable, Sendable {
    public let batchId: String
    public let verdict: TrailActionBatchVerdict
    public let steps: [ActionBatchStepBrief]
    public let stoppedAt: Int?
    public let skipped: Int?
    public let screen: ScreenBrief?

    public init(_ result: TrailActionBatchResult, format: PerceptionFormat = .compact) {
        batchId = result.batchID
        verdict = result.verdict
        let ran = result.steps.filter { $0.verdict != .skipped && $0.verdict != .pending }
        steps = ran.map(ActionBatchStepBrief.init)
        stoppedAt = result.stoppedAt.map { $0 + 1 }
        let skippedCount = result.steps.count - ran.count
        skipped = skippedCount > 0 ? skippedCount : nil
        screen = result.synchronization?.terminalSnapshot.map { ScreenBrief($0, format: format) }
    }
}

/// The brief form of an assertion: whether it held, the element's last state and the screen read.
public struct ElementAssertionBrief: Codable, Hashable, Sendable {
    public let passed: Bool
    public let element: ElementStateBrief?
    public let screen: ScreenBrief?

    public init(_ assertion: TrailElementAssertion, format: PerceptionFormat = .compact) {
        passed = assertion.passed
        element = assertion.synchronization.element.map(ElementStateBrief.init)
        screen = assertion.synchronization.terminalSnapshot.map { ScreenBrief($0, format: format) }
    }
}
