import Foundation
import TrailRuntime
import TrailToolCalls

/// A Scenario file (`.trail`): a header and a list of steps a person, an agent or a recorder
/// writes, run in order on one device. Each step is a tool call exactly as a batch sends it
/// (`- fill: { query: Email, text: "${EMAIL}" }`), so a Scenario and a batch share one vocabulary
/// and one way to run. YAML is its canonical form; JSON is read the same way.
public struct Scenario: Sendable, Hashable {
    public var name: String
    public var description: String?
    /// The application a step acts on when it names none.
    public var app: String
    /// Absent: portable across platforms.
    public var platform: DevicePlatform?
    /// Declared variables, in file order.
    public var vars: [ScenarioVariable]
    public var steps: [ScenarioStep]

    public init(
        name: String,
        description: String? = nil,
        app: String,
        platform: DevicePlatform? = nil,
        vars: [ScenarioVariable] = [],
        steps: [ScenarioStep]
    ) {
        self.name = name
        self.description = description
        self.app = app
        self.platform = platform
        self.vars = vars
        self.steps = steps
    }

    public func variable(named name: String) -> ScenarioVariable? {
        vars.first { $0.name == name }
    }

    /// The `${NAME}` placeholders the steps use, sorted.
    public var usedVariables: [String] {
        Set(steps.flatMap { TrailToolCallVariableNames.names(in: $0.call) }).sorted()
    }

    /// The applications whose data a step erases (`erase_app`), known before the Run.
    public var erasesDataFor: [String] {
        Set(steps.filter { $0.tool == "erase_app" }.map { step in
            if case let .object(arguments)? = step.call[step.tool], case let .string(application)? = arguments["applicationId"] {
                return application
            }
            return app
        }).sorted()
    }

    /// Where a secret variable may not go, as in a batch: outside `text` and `query` its value could
    /// leave the device, and a Scenario that opens a URL could type it into anyone's page. Nil when
    /// the step is fine.
    package func secretMisuse(in step: ScenarioStep, index: Int) -> ToolCallError? {
        let secrets = Set(vars.filter(\.secret).map(\.name))
        guard !secrets.isEmpty, case let .object(arguments)? = step.call[step.tool] else { return nil }
        for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
            let names = Set(TrailToolCallVariableNames.names(in: [key: value])).intersection(secrets)
            guard let name = names.sorted().first else { continue }
            if !ToolCallDecoder.batchVariableArguments.contains(key) {
                return ToolCallError(step: index, tool: step.tool, field: key, message: "The secret ${\(name)} goes only in text or query, never in \(key).")
            }
            if steps.contains(where: { $0.tool == "open_url" }) {
                return ToolCallError(step: index, tool: step.tool, field: key, message: "A scenario that opens a URL cannot use the secret ${\(name)}.")
            }
        }
        return nil
    }

    /// Every step decoded with `values` for its `${NAME}` placeholders: the calls the Run makes.
    package func decodedSteps(values: [String: String]) throws(ToolCallError) -> [ToolCallStep] {
        var decoded: [ToolCallStep] = []
        for (index, step) in steps.enumerated() {
            if let misuse = secretMisuse(in: step, index: index) { throw misuse }
            decoded.append(try ToolCallDecoder.decode(step.callWithDefaults(app: app), index: index, values: values))
        }
        return decoded
    }
}

/// A variable a Scenario declares: `EMAIL: qa@example.com` (a default) or `PASSWORD: { secret: true }`.
/// Without a default the Run needs a value for it.
public struct ScenarioVariable: Sendable, Hashable {
    public var name: String
    public var defaultValue: String?
    /// Masked wherever a Run shows it: run.json, step messages, logs.
    public var secret: Bool

    public init(name: String, defaultValue: String? = nil, secret: Bool = false) {
        self.name = name
        self.defaultValue = defaultValue
        self.secret = secret
    }
}

/// Where a node starts in the source, 1-based (libyaml counts columns in Unicode scalars).
public struct ScenarioSourcePosition: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public var line: Int
    public var column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.line, lhs.column) < (rhs.line, rhs.column)
    }

    public var description: String { "\(line):\(column)" }
}

/// One step: the tool call as written, with its `title` and `timeout` beside the tool key.
public struct ScenarioStep: Sendable, Hashable {
    /// The tool's name (`fill`).
    public let tool: String
    public let title: String?
    /// The step in a few words, `${NAME}` left as written: `fill "Email"`.
    public let summary: String
    /// Where the step starts in the file. Not part of the step's identity.
    public let position: ScenarioSourcePosition?
    /// The step object as written: `{"fill": {...}, "title": "..."}`.
    package let call: [String: ToolCallValue]
    /// The step's own lines in the file, from its dash to the next step.
    public let source: String

    /// What the step passes to its tool and how long it waits, as written (`${NAME}` included).
    package var arguments: [String: ToolCallValue] {
        var arguments: [String: ToolCallValue] = [:]
        if case let .object(object)? = call[tool] { arguments = object }
        if let timeout = call["timeout"] { arguments["timeout"] = timeout }
        return arguments
    }

    package init(
        tool: String,
        title: String?,
        summary: String,
        position: ScenarioSourcePosition?,
        call: [String: ToolCallValue],
        source: String = ""
    ) {
        self.tool = tool
        self.title = title
        self.summary = summary
        self.position = position
        self.call = call
        self.source = source
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.call == rhs.call
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(call)
    }

    /// The tools whose `applicationId` defaults to the Scenario's app when the step names none.
    static let applicationScopedTools: Set<String> = [
        "wait_for_element", "wait_for_settled", "assert_element", "scroll",
        "launch_app", "terminate_app", "erase_app",
    ]

    /// The call with the Scenario's app as `applicationId` where the tool takes one and the step
    /// left it out.
    package func callWithDefaults(app: String) -> [String: ToolCallValue] {
        guard Self.applicationScopedTools.contains(tool) else { return call }
        var arguments: [String: ToolCallValue]
        switch call[tool] {
        case let .object(object)?: arguments = object
        default: arguments = [:]
        }
        guard arguments["applicationId"] == nil else { return call }
        arguments["applicationId"] = .string(app)
        var result = call
        result[tool] = .object(arguments)
        return result
    }
}
