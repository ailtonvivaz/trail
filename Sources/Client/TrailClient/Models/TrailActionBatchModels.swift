import Foundation
import TrailToolCalls

/// One step of an action batch: a tool name with that tool's arguments, as the MCP tool takes them,
/// plus the optional `id`, `title` and `timeout` keys.
public typealias TrailActionBatchStep = [String: ToolCallValue]

public enum TrailActionBatchVerdict: String, Codable, Sendable, Hashable {
    case running, passed, failed, cancelled
}

public enum TrailActionBatchStepVerdict: String, Codable, Sendable, Hashable {
    case pending, running, passed, failed, skipped
}

/// How one step ended, in one line.
public struct TrailActionBatchStepResult: Codable, Sendable, Hashable {
    public let index: Int
    public let id: String?
    public let title: String?
    public let tool: String
    public let summary: String
    public let verdict: TrailActionBatchStepVerdict
    /// `sync_timeout`, `assertion_failed`, `cancelled` or the tool's own error code.
    public let code: String?
    public let message: String?
    public let durationMilliseconds: Int64?
    /// The input may have reached the device before the step failed.
    public let effectUncertain: Bool?
    public let note: String?

    public init(
        index: Int,
        id: String? = nil,
        title: String? = nil,
        tool: String,
        summary: String,
        verdict: TrailActionBatchStepVerdict,
        code: String? = nil,
        message: String? = nil,
        durationMilliseconds: Int64? = nil,
        effectUncertain: Bool? = nil,
        note: String? = nil
    ) {
        self.index = index
        self.id = id
        self.title = title
        self.tool = tool
        self.summary = summary
        self.verdict = verdict
        self.code = code
        self.message = message
        self.durationMilliseconds = durationMilliseconds
        self.effectUncertain = effectUncertain
        self.note = note
    }
}

/// A batch as the daemon answers it: a line per step, the step that stopped it and the screen after
/// the last step that ran.
public struct TrailActionBatchResult: Codable, Sendable, Hashable {
    public let batchID: String
    public let deviceID: String
    public let verdict: TrailActionBatchVerdict
    public let startedAt: Date
    public let finishedAt: Date?
    public let stoppedAt: Int?
    public let steps: [TrailActionBatchStepResult]
    public let synchronization: SynchronizationResult?

    private enum CodingKeys: String, CodingKey {
        case batchID = "batchId"
        case deviceID = "deviceId"
        case verdict, startedAt, finishedAt, stoppedAt, steps, synchronization
    }

    public init(
        batchID: String,
        deviceID: String,
        verdict: TrailActionBatchVerdict,
        startedAt: Date,
        finishedAt: Date? = nil,
        stoppedAt: Int? = nil,
        steps: [TrailActionBatchStepResult],
        synchronization: SynchronizationResult? = nil
    ) {
        self.batchID = batchID
        self.deviceID = deviceID
        self.verdict = verdict
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.stoppedAt = stoppedAt
        self.steps = steps
        self.synchronization = synchronization
    }
}

/// A batch with the full answer of each step that ran, as that step's own call would have given it.
public struct TrailActionBatchDetail: Codable, Sendable, Hashable {
    public let result: TrailActionBatchResult
    /// One object per step that ran, keyed as in the contract (`index`, `receipt`, `synchronization`,
    /// `scroll`, `element`, `applicationOperation`, `applicationId`).
    public let steps: [ToolCallValue]

    public init(result: TrailActionBatchResult, steps: [ToolCallValue]) {
        self.result = result
        self.steps = steps
    }
}

/// An assertion's answer: whether the element condition held within the timeout, and the screen read.
public struct TrailElementAssertion: Codable, Sendable, Hashable {
    public let passed: Bool
    public let synchronization: SynchronizationResult

    public init(passed: Bool, synchronization: SynchronizationResult) {
        self.passed = passed
        self.synchronization = synchronization
    }
}
