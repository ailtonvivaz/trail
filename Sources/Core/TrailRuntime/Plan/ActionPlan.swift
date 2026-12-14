import Foundation

/// An ordered list of tool calls run on one device, each through the same runtime operation as its
/// own call: what an agent's batch and a Scenario's steps both become before they run.
public struct ActionPlan: Sendable, Hashable {
    public let steps: [ActionPlanStep]

    public init(steps: [ActionPlanStep]) {
        self.steps = steps
    }
}

public struct ActionPlanStep: Sendable, Hashable {
    /// What the step does, already checked: the request its own call would make.
    public enum Call: Sendable, Hashable {
        /// `completion` nil = the plan's default (settled on the screen).
        case input(
            action: InputAction,
            completion: InputCompletionPolicy?,
            scrollIntoView: Bool,
            expectScreenReader: ScreenReaderExpectation?
        )
        case wait(SynchronizationWaitRequest)
        /// An element wait whose unmet condition is a failed check (`assertion_failed`), not a
        /// timeout.
        case assertElement(SynchronizationWaitRequest)
        case scroll(ScrollRequest)
        case application(ActionPlanApplicationOperation)
    }

    public let index: Int
    /// The tool name as written (`fill`).
    public let tool: String
    public let id: String?
    public let title: String?
    /// The step in a few words, secrets never in it: `fill @e3`.
    public let summary: String
    /// The step's implicit wait and default settle; nil = `ActionPlanExecutor.defaultTimeoutMilliseconds`.
    public let timeoutMilliseconds: UInt64?
    public let call: Call

    public init(
        index: Int,
        tool: String,
        id: String? = nil,
        title: String? = nil,
        summary: String,
        timeoutMilliseconds: UInt64? = nil,
        call: Call
    ) {
        self.index = index
        self.tool = tool
        self.id = id
        self.title = title
        self.summary = summary
        self.timeoutMilliseconds = timeoutMilliseconds
        self.call = call
    }
}

/// The application operations a plan can run, as their own calls run them.
public enum ActionPlanApplicationOperation: Sendable, Hashable {
    case launch(String?, ApplicationLaunchOptions)
    case activate(String?)
    case terminate(String?)
    case uninstall(String)
    case reset(String?)
    case clearData(String?)
    case openURL(URL)

    /// The application whose data this operation erases, when it erases data. `nil` inside = the
    /// selected application.
    var erasesData: String?? {
        switch self {
        case let .uninstall(application): .some(application)
        case let .reset(application), let .clearData(application): .some(application)
        default: nil
        }
    }
}

/// How each operation of a plan reaches the device: the same calls the single tools make. The
/// daemon implements it over its own request path; tests over fakes.
public protocol ActionStepPerformer: Sendable {
    func performInput(_ request: InputActionRequest) async throws -> ActionReceipt
    func waitForSynchronization(_ request: SynchronizationWaitRequest) async throws -> SynchronizationResult
    func scroll(_ request: ScrollRequest) async throws -> ScrollResult
    func performApplicationOperation(_ operation: ActionPlanApplicationOperation) async throws -> ApplicationOperationReceipt
}

// MARK: Result

public struct ActionPlanResult: Sendable, Hashable {
    public enum Verdict: String, Sendable, Hashable, CaseIterable {
        case running
        case passed
        case failed
        case cancelled
    }

    public var verdict: Verdict
    public var startedAt: Date
    public var finishedAt: Date?
    /// The step that ended the plan early.
    public var stoppedAt: Int?
    public var steps: [ActionPlanStepResult]
    /// The screen after the last step that ran.
    public var synchronization: SynchronizationResult?

    public var isFinished: Bool { verdict != .running }
}

public struct ActionPlanStepResult: Sendable, Hashable {
    public enum Verdict: String, Sendable, Hashable, CaseIterable {
        case pending
        case running
        case passed
        case failed
        case skipped
    }

    /// Codes of a step's own verdict; a runtime failure carries the runtime's code.
    public enum Code {
        /// A wait did not hold in time.
        public static let syncTimeout = "sync_timeout"
        /// An assertion did not hold in time: the app did not show what was expected.
        public static let assertionFailed = "assertion_failed"
        public static let cancelled = "cancelled"
    }

    public let index: Int
    public let tool: String
    public let id: String?
    public let title: String?
    public let summary: String
    public var verdict: Verdict
    public var code: String?
    public var message: String?
    public var durationMilliseconds: UInt64?
    /// The input may have reached the device before the step failed; it was not sent again.
    public var effectUncertain: Bool
    /// Something worth knowing about a passed step (a settle that timed out).
    public var note: String?
    /// The step's full answer, as its own call gives it.
    public var detail: ActionPlanStepDetail?
}

/// What one step's own call answered.
public enum ActionPlanStepDetail: Sendable, Hashable {
    case input(ActionReceipt)
    case synchronization(SynchronizationResult)
    case scroll(ScrollResult)
    case application(ApplicationOperationReceipt, settled: SynchronizationResult?)
}
