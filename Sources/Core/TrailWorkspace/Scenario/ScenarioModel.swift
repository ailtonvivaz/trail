import Foundation
import TrailRuntime

/// A Scenario file (`.trailscn`): a script a person, an agent or the recorder writes,
/// run step by step against one device. YAML is its canonical form; JSON is read the same way.
public struct Scenario: Sendable, Hashable {
    public var name: String
    public var description: String?
    /// The application every element step acts on.
    public var app: String
    /// Absent: portable across platforms.
    public var platform: DevicePlatform?
    /// Declared variables, in file order.
    public var env: [ScenarioEnvVariable]
    public var steps: [ScenarioStep]

    public init(
        name: String,
        description: String? = nil,
        app: String,
        platform: DevicePlatform? = nil,
        env: [ScenarioEnvVariable] = [],
        steps: [ScenarioStep]
    ) {
        self.name = name
        self.description = description
        self.app = app
        self.platform = platform
        self.env = env
        self.steps = steps
    }

    public func variable(named name: String) -> ScenarioEnvVariable? {
        env.first { $0.name == name }
    }
}

public struct ScenarioEnvVariable: Sendable, Hashable {
    public var name: String
    public var defaultValue: String?
    public var required: Bool
    /// Masked wherever a Run shows it: run.json, step messages, logs.
    public var secret: Bool

    public init(name: String, defaultValue: String? = nil, required: Bool = false, secret: Bool = false) {
        self.name = name
        self.defaultValue = defaultValue
        self.required = required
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

public struct ScenarioStep: Sendable, Hashable {
    public var action: ScenarioAction
    /// Stable name for reports and diffs; the position in `steps` is the identity otherwise.
    public var id: String?
    /// The human caption of the step and of its evidence in the Run.
    public var title: String?
    /// Ceiling of this step's implicit wait or assertion. `nil` = the default.
    public var timeout: ScenarioTimeout?
    /// Where the step starts in the file. Not part of the step's identity.
    public var position: ScenarioSourcePosition?

    public init(
        _ action: ScenarioAction,
        id: String? = nil,
        title: String? = nil,
        timeout: ScenarioTimeout? = nil,
        position: ScenarioSourcePosition? = nil
    ) {
        self.action = action
        self.id = id
        self.title = title
        self.timeout = timeout
        self.position = position
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.action == rhs.action && lhs.id == rhs.id && lhs.title == rhs.title && lhs.timeout == rhs.timeout
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(action)
        hasher.combine(id)
        hasher.combine(title)
        hasher.combine(timeout)
    }
}

/// A step timeout, written `500ms` or `15s`.
public struct ScenarioTimeout: Sendable, Hashable, Codable, CustomStringConvertible {
    public static let `default` = ScenarioTimeout(uncheckedMilliseconds: 10000)
    /// The element wait's own ceiling.
    public static let maximumMilliseconds = SynchronizationLimits.maximumTimeoutMilliseconds

    /// Below this the wait's own poll and quiet window do not fit.
    public static let minimumMilliseconds: UInt64 = 100

    public let milliseconds: UInt64

    public init(milliseconds: UInt64) throws {
        guard (Self.minimumMilliseconds ... Self.maximumMilliseconds).contains(milliseconds) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A step timeout must be between 100ms and \(Self.maximumMilliseconds / 1000)s."
            )
        }
        self.milliseconds = milliseconds
    }

    init(uncheckedMilliseconds: UInt64) {
        milliseconds = uncheckedMilliseconds
    }

    /// `15s` when whole seconds, else `1500ms`: the form the writer emits.
    public var description: String {
        milliseconds % 1000 == 0 ? "\(milliseconds / 1000)s" : "\(milliseconds)ms"
    }
}

/// Text that may name declared variables as `${NAME}`, resolved only when the Run starts.
public struct ScenarioText: Sendable, Hashable, CustomStringConvertible {
    public enum Part: Sendable, Hashable {
        case literal(String)
        case variable(String)
    }

    public let parts: [Part]

    /// Splits `${NAME}` references out of `raw`. `NAME` is `UPPER_SNAKE_CASE`, as in `env`; any
    /// other `$` stays literal.
    public init(parsing raw: String) {
        var parts: [Part] = []
        var literal = ""
        var index = raw.startIndex
        while index < raw.endIndex {
            if raw[index...].hasPrefix("${"),
               let close = raw[index...].firstIndex(of: "}")
            {
                let name = String(raw[raw.index(index, offsetBy: 2) ..< close])
                if ScenarioText.isVariableName(name) {
                    if !literal.isEmpty {
                        parts.append(.literal(literal))
                        literal = ""
                    }
                    parts.append(.variable(name))
                    index = raw.index(after: close)
                    continue
                }
            }
            literal.append(raw[index])
            index = raw.index(after: index)
        }
        if !literal.isEmpty || parts.isEmpty {
            parts.append(.literal(literal))
        }
        self.parts = parts
    }

    public init(_ literal: String) {
        self.init(parsing: literal)
    }

    public var variables: [String] {
        parts.compactMap { part in
            if case let .variable(name) = part { name } else { nil }
        }
    }

    /// The text as written in the file.
    public var description: String {
        parts.map { part in
            switch part {
            case let .literal(text): text
            case let .variable(name): "${\(name)}"
            }
        }.joined()
    }

    /// The text with every variable replaced. A missing value is a programming error upstream:
    /// the Run resolves the whole environment before the first step.
    public func resolved(_ values: [String: String]) throws -> String {
        try parts.map { part in
            switch part {
            case let .literal(text):
                return text
            case let .variable(name):
                guard let value = values[name] else {
                    throw TrailError(
                        code: .invalidArgument,
                        message: "Variable ${\(name)} has no value."
                    )
                }
                return value
            }
        }.joined()
    }

    static func isVariableName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || ("A" ... "Z").contains(first) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ("A" ... "Z").contains($0) || ("0" ... "9").contains($0) }
    }
}

/// The step's selector: exactly the runtime's `ElementQuery`, with text that may hold variables.
public struct ScenarioQuery: Sendable, Hashable {
    public var value: ScenarioText?
    public var label: ScenarioText?
    /// `accessibilityIdentifier`; the file writes it `id`.
    public var id: ScenarioText?
    public var role: PerceptionRole?
    public var index: Int?

    public init(
        value: ScenarioText? = nil,
        label: ScenarioText? = nil,
        id: ScenarioText? = nil,
        role: PerceptionRole? = nil,
        index: Int? = nil
    ) {
        self.value = value
        self.label = label
        self.id = id
        self.role = role
        self.index = index
    }

    public var texts: [ScenarioText] { [value, label, id].compactMap(\.self) }

    /// Only `value` set: the file writes it as a plain string.
    var isShortForm: Bool {
        value != nil && label == nil && id == nil && role == nil && index == nil
    }

    /// The runtime query, through the runtime's own validation.
    public func elementQuery(_ values: [String: String]) throws -> ElementQuery {
        try ElementQuery(
            value: value.map { try $0.resolved(values) },
            label: label.map { try $0.resolved(values) },
            accessibilityIdentifier: id.map { try $0.resolved(values) },
            role: role,
            index: index
        )
    }
}

/// An element condition: what `waitFor`, the assertions and `scroll` wait for.
public struct ScenarioWait: Sendable, Hashable {
    public var query: ScenarioQuery
    public var until: ElementWaitUntil
    /// Only with `until: hasText`.
    public var text: ScenarioText?

    public init(query: ScenarioQuery, until: ElementWaitUntil = .appears, text: ScenarioText? = nil) {
        self.query = query
        self.until = until
        self.text = text
    }

    public func condition(_ values: [String: String]) throws -> ElementWaitCondition {
        try ElementWaitCondition(
            query: query.elementQuery(values),
            until: until,
            text: text.map { try $0.resolved(values) }
        )
    }
}

/// The verbs: the MCP's own names and fields.
public enum ScenarioAction: Sendable, Hashable {
    case launch(app: String?, clearState: Bool, relaunch: Bool)
    case terminate(app: String?)
    case clearData(app: String?)
    case openUrl(ScenarioText)
    case tap(ScenarioQuery)
    case doubleTap(ScenarioQuery)
    case longPress(ScenarioQuery, duration: InputDuration?)
    /// Replaces the field's value and reads it back.
    case fill(ScenarioQuery, text: ScenarioText)
    /// With a query: appends to that field. Without: types into the focused field.
    case type(ScenarioQuery?, text: ScenarioText)
    case clear(ScenarioQuery)
    case pressKey(InputKey)
    case back
    case home
    case swipe(from: NormalizedPoint, to: NormalizedPoint, duration: InputDuration?)
    /// `until` nil: one page.
    case scroll(until: ScenarioWait?, direction: ScrollDirection, within: ScenarioQuery?, maxSwipes: Int?)
    case waitFor(ScenarioWait)
    case assertVisible(ScenarioQuery)
    case assertNotVisible(ScenarioQuery)
    case assertText(ScenarioQuery, text: ScenarioText)

    public var verb: ScenarioVerb {
        switch self {
        case .launch: .launch
        case .terminate: .terminate
        case .clearData: .clearData
        case .openUrl: .openUrl
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .longPress: .longPress
        case .fill: .fill
        case .type: .type
        case .clear: .clear
        case .pressKey: .pressKey
        case .back: .back
        case .home: .home
        case .swipe: .swipe
        case .scroll: .scroll
        case .waitFor: .waitFor
        case .assertVisible: .assertVisible
        case .assertNotVisible: .assertNotVisible
        case .assertText: .assertText
        }
    }

    /// Every text that may carry `${VAR}`.
    public var texts: [ScenarioText] {
        switch self {
        case .launch, .terminate, .clearData, .pressKey, .back, .home, .swipe:
            []
        case let .openUrl(url):
            [url]
        case let .tap(query), let .doubleTap(query), let .longPress(query, _), let .clear(query),
             let .assertVisible(query), let .assertNotVisible(query):
            query.texts
        case let .fill(query, text), let .assertText(query, text):
            query.texts + [text]
        case let .type(query, text):
            (query?.texts ?? []) + [text]
        case let .scroll(until, _, within, _):
            (until.map { $0.query.texts + [$0.text].compactMap(\.self) } ?? []) + (within?.texts ?? [])
        case let .waitFor(wait):
            wait.query.texts + [wait.text].compactMap(\.self)
        }
    }
}
