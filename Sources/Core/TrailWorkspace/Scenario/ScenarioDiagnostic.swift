/// One problem in a Scenario file, at the node that has it.
public struct ScenarioDiagnostic: Sendable, Hashable, Codable, CustomStringConvertible {
    public enum Code: String, Sendable, Hashable, Codable, CaseIterable {
        /// The text is not YAML (or JSON).
        case syntax
        case duplicateKey
        case unknownKey
        case unknownTool
        case missingTool
        case multipleTools
        case missingKey
        /// Wrong type, or a value the runtime refuses.
        case invalidValue
        case undeclaredVariable
        /// The file crosses one of `ScenarioLimits`; `limit` says which.
        case tooLarge
    }

    /// The limit a `tooLarge` file crosses.
    public struct Limit: Sendable, Hashable, Codable {
        public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
            /// The file's text, in UTF-8 bytes.
            case fileSize
            /// Collections nested in one another.
            case nesting
            /// `*` characters that could start an alias.
            case aliases
            /// One text value, in UTF-8 bytes.
            case text
            /// Nodes read, counting each repeated value every time.
            case nodes
            case steps
            case variables
        }

        public var kind: Kind
        public var maximum: Int

        public init(_ kind: Kind, maximum: Int) {
            self.kind = kind
            self.maximum = maximum
        }
    }

    public var position: ScenarioSourcePosition
    /// Where in the document: `steps[3].tap.query`.
    public var path: String
    public var code: Code
    public var message: String
    /// Set exactly when `code` is `tooLarge`.
    public var limit: Limit?

    public init(position: ScenarioSourcePosition, path: String, code: Code, message: String) {
        self.position = position
        self.path = path
        self.code = code
        self.message = message
    }

    /// A file that crosses `limit`.
    public init(position: ScenarioSourcePosition, path: String, limit: Limit, message: String) {
        self.init(position: position, path: path, code: .tooLarge, message: message)
        self.limit = limit
    }

    /// `line:column: message`.
    public var description: String { "\(position): \(message)" }

    /// The compiler form editors and terminals link: `file:line:column: message`.
    public func formatted(fileName: String) -> String {
        "\(fileName):\(position.line):\(position.column): \(message)"
    }
}

/// A file that cannot become a Scenario. Holds every semantic problem at once; a syntax error
/// stops at itself, since nothing after it can be trusted.
public struct ScenarioValidationFailure: Error, Sendable, Hashable {
    public let diagnostics: [ScenarioDiagnostic]

    public init(diagnostics: [ScenarioDiagnostic]) {
        self.diagnostics = diagnostics.sorted { $0.position < $1.position }
    }
}
