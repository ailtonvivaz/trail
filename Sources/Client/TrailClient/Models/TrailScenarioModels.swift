import Foundation
import TrailToolCalls

// Scenario. The client never parses a Scenario: the daemon is the one
// authority for CLI, MCP and Desktop. These are the wire results as public values.

public struct TrailScenarioDiagnostic: Codable, Sendable, Hashable {
    public let line: Int
    public let column: Int
    public let path: String
    public let code: String
    public let message: String
    /// The limit crossed, when `code` is `tooLarge`.
    public let limit: TrailScenarioLimit?

    /// `file:line:column: message`, the form editors and terminals link.
    public func formatted(fileName: String) -> String {
        "\(fileName):\(line):\(column): \(message)"
    }
}

/// A limit a Scenario file crosses. `kind` is `fileSize`, `nesting`, `aliases`, `text`, `nodes`,
/// `steps` or `variables`; `fileSize` and `text` count UTF-8 bytes.
public struct TrailScenarioLimit: Codable, Sendable, Hashable {
    public let kind: String
    public let maximum: Int
}

public struct TrailScenarioVariable: Codable, Sendable, Hashable {
    public let name: String
    public let required: Bool
    public let secret: Bool
    public let hasDefault: Bool?
    /// The file's default; nil for a secret variable.
    public let defaultValue: String?
}

/// One step before it runs: what it calls, with what, and its own lines in the file.
public struct TrailScenarioStepCall: Codable, Sendable, Hashable {
    public let index: Int
    public let title: String?
    public let tool: String
    public let summary: String
    /// As written, `timeout` included; a variable stays `${NAME}`.
    public let arguments: [String: ToolCallValue]
    public let source: String
    public let line: Int?
    public let column: Int?
}

public struct TrailScenarioSummary: Codable, Sendable, Hashable {
    public let name: String
    public let app: String
    public let platform: String?
    public let steps: Int
    public let erasesDataFor: [String]?
    public let variables: [TrailScenarioVariable]
    public private(set) var stepCalls: [TrailScenarioStepCall]?

    /// Without the step list, which whoever holds the file already has.
    package var brief: Self {
        var copy = self
        copy.stepCalls = nil
        return copy
    }
}

public struct TrailScenarioValidation: Codable, Sendable, Hashable {
    public let valid: Bool
    public let diagnostics: [TrailScenarioDiagnostic]
    public private(set) var summary: TrailScenarioSummary?

    package var brief: Self {
        var copy = self
        copy.summary = summary?.brief
        return copy
    }

    package var erasureWarning: String {
        guard let apps = summary?.erasesDataFor, !apps.isEmpty else { return "" }
        return " This Scenario erases app data for " + apps.joined(separator: ", ") + "."
    }
}

public struct TrailScenarioRun: Codable, Sendable, Hashable {
    public struct Source: Codable, Sendable, Hashable {
        public let name: String
        public let fileName: String
        public let sha256: String
    }

    public struct Device: Codable, Sendable, Hashable {
        public let id: String
        public let platform: String
        public let name: String?
    }

    /// The client that started the Run.
    public struct Starter: Codable, Sendable, Hashable {
        public let clientKind: TrailClientKind
        public let clientName: String?
    }

    public struct Failure: Codable, Sendable, Hashable {
        public let code: String
        public let message: String
    }

    public struct Step: Codable, Sendable, Hashable {
        public struct Point: Codable, Sendable, Hashable {
            public let x: Double
            public let y: Double
        }

        public struct Rect: Codable, Sendable, Hashable {
            public let x: Double
            public let y: Double
            public let width: Double
            public let height: Double
        }

        public struct Resolved: Codable, Sendable, Hashable {
            public let point: Point?
            public let frameInScreenPoints: Rect?
        }

        public struct Evidence: Codable, Sendable, Hashable {
            public let screenshot: String?
            public let snapshot: String?
            public let error: String?
        }

        public let index: Int
        public let title: String?
        /// The tool the step calls (`fill`).
        public let tool: String
        public let summary: String
        /// As written: a variable stays `${NAME}`, a secret never shows.
        public fileprivate(set) var arguments: [String: ToolCallValue]?
        /// The step's own lines in the file.
        public fileprivate(set) var source: String?
        public let line: Int?
        public let column: Int?
        /// `pending`, `running`, `passed`, `failed`, `skipped`.
        public let verdict: String
        public let code: String?
        public let message: String?
        public let durationMilliseconds: Int64?
        public let effectUncertain: Bool?
        public let resolved: Resolved?
        public let evidence: Evidence?
    }

    public let id: String
    public let scenario: Source
    public let device: Device
    public let app: String
    public let startedBy: Starter?
    public let startedAt: Date
    public let finishedAt: Date?
    /// `running`, `passed`, `failed`, `cancelled`.
    public let verdict: String
    public let error: Failure?
    public fileprivate(set) var steps: [Step]

    public var isFinished: Bool { verdict != "running" }
    public var passed: Bool { verdict == "passed" }
}

/// A Run and the folder on the Mac that holds its run.json and evidence (nil in the `scenarioRun` topic).
public struct TrailScenarioRunResult: Codable, Sendable, Hashable {
    public private(set) var run: TrailScenarioRun
    public let runDirectory: String?

    /// Without what each step was written with: the CLI and the MCP server answer with this.
    package var brief: Self {
        var copy = self
        for index in copy.run.steps.indices {
            copy.run.steps[index].arguments = nil
            copy.run.steps[index].source = nil
        }
        return copy
    }
}

/// How a call names a Run: by its id, or by the device it runs (or last ran) on.
public enum TrailScenarioRunSelector: Sendable, Hashable {
    case run(String)
    case device(String)

    var runID: String? {
        if case let .run(id) = self { id } else { nil }
    }

    var deviceID: String? {
        if case let .device(id) = self { id } else { nil }
    }
}

/// What starting a Run answers: the Run when it started, else the file's diagnostics.
public struct TrailScenarioRunStart: Codable, Sendable, Hashable {
    public let diagnostics: [TrailScenarioDiagnostic]
    public let run: TrailScenarioRun?
    public let runDirectory: String?
}
