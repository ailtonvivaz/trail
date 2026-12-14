import Foundation

// Scenario. The client never parses a Scenario: the daemon is the one
// authority for CLI, MCP and Desktop. These are the wire results as public values.

public struct TrailScenarioDiagnostic: Codable, Sendable, Hashable {
    public let line: Int
    public let column: Int
    public let path: String
    public let code: String
    public let message: String

    /// `file:line:column: message`, the form editors and terminals link.
    public func formatted(fileName: String) -> String {
        "\(fileName):\(line):\(column): \(message)"
    }
}

public struct TrailScenarioVariable: Codable, Sendable, Hashable {
    public let name: String
    public let required: Bool
    public let secret: Bool
    public let hasDefault: Bool?
}

public struct TrailScenarioSummary: Codable, Sendable, Hashable {
    public let name: String
    public let app: String
    public let platform: String?
    public let steps: Int
    public let erasesDataFor: [String]?
    public let variables: [TrailScenarioVariable]
}

public struct TrailScenarioValidation: Codable, Sendable, Hashable {
    public let valid: Bool
    public let diagnostics: [TrailScenarioDiagnostic]
    public let summary: TrailScenarioSummary?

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
        public let id: String?
        public let title: String?
        /// The tool the step calls (`fill`).
        public let tool: String
        public let summary: String
        public let line: Int?
        public let column: Int?
        /// `pending`, `running`, `passed`, `failed`, `skipped`.
        public let verdict: String
        public let code: String?
        public let message: String?
        public let durationMilliseconds: Int64?
        public let resolved: Resolved?
        public let evidence: Evidence?
    }

    public let id: String
    public let scenario: Source
    public let device: Device
    public let app: String
    public let startedAt: Date
    public let finishedAt: Date?
    /// `running`, `passed`, `failed`, `cancelled`.
    public let verdict: String
    public let error: Failure?
    public let steps: [Step]

    public var isFinished: Bool { verdict != "running" }
    public var passed: Bool { verdict == "passed" }
}

/// A Run and the folder that holds its run.json and evidence.
public struct TrailScenarioRunResult: Codable, Sendable, Hashable {
    public let run: TrailScenarioRun
    public let runDirectory: String
}

/// What starting a Run answers: the Run when it started, else the file's diagnostics.
public struct TrailScenarioRunStart: Codable, Sendable, Hashable {
    public let diagnostics: [TrailScenarioDiagnostic]
    public let run: TrailScenarioRun?
    public let runDirectory: String?
}
