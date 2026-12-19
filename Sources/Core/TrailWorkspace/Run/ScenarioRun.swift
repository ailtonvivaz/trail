import Foundation
import TrailRuntime
import TrailToolCalls

/// One execution of a Scenario on one device: what `run.json` holds and what the `scenarioRun`
/// topic carries. Provisional shape of the Recording `profile: run`; no compatibility
/// promised.
public struct ScenarioRun: Codable, Sendable, Hashable {
    public enum Verdict: String, Codable, Sendable, Hashable, CaseIterable {
        case running
        case passed
        case failed
        case cancelled
    }

    public struct Source: Codable, Sendable, Hashable {
        public var name: String
        public var fileName: String
        public var sha256: String
    }

    public struct Device: Codable, Sendable, Hashable {
        public var id: String
        public var platform: DevicePlatform
        public var name: String?

        public init(id: String, platform: DevicePlatform, name: String?) {
            self.id = id
            self.platform = platform
            self.name = name
        }
    }

    public struct Failure: Codable, Sendable, Hashable {
        public var code: String
        public var message: String
    }

    /// The client that started the Run.
    public struct Starter: Codable, Sendable, Hashable {
        public var clientKind: SessionClientKind
        public var clientName: String?

        public init(clientKind: SessionClientKind, clientName: String?) {
            self.clientKind = clientKind
            self.clientName = clientName
        }
    }

    public var id: String
    public var scenario: Source
    public var device: Device
    public var app: String
    public var startedBy: Starter?
    public var startedAt: Date
    public var finishedAt: Date?
    public var verdict: Verdict
    /// A problem of the Run itself, before or between steps (platform mismatch, Session lost).
    public var error: Failure?
    public var steps: [ScenarioRunStep]

    public var isFinished: Bool { verdict != .running }
}

public struct ScenarioRunStep: Codable, Sendable, Hashable {
    public enum Verdict: String, Codable, Sendable, Hashable, CaseIterable {
        case pending
        case running
        case passed
        case failed
        case skipped
    }

    public struct Resolved: Codable, Sendable, Hashable {
        /// Where the action landed, normalized. Evidence, never a locator.
        public var point: NormalizedPoint?
        public var frameInScreenPoints: ScreenRect?
    }

    public struct Evidence: Codable, Sendable, Hashable {
        /// Paths relative to the Run directory.
        public var screenshot: String?
        public var snapshot: String?
        /// Why evidence is missing; the step's verdict never depends on it.
        public var error: String?
    }

    public var index: Int
    public var title: String?
    /// The tool the step calls (`fill`).
    public var tool: String
    /// The step in a few words, secrets masked: `tap "Save"`.
    public var summary: String
    /// What the step passes to its tool, as written: `${NAME}` stays a name, never its value.
    public var arguments: [String: ToolCallValue]?
    /// The step's own lines in the file.
    public var source: String?
    public var line: Int?
    public var column: Int?
    public var verdict: Verdict
    public var code: String?
    public var message: String?
    public var durationMilliseconds: UInt64?
    /// Set when the step failed but the action may have reached the device.
    public var effectUncertain: Bool?
    public var resolved: Resolved?
    public var evidence: Evidence?
}
