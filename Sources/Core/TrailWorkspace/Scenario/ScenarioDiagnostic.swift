/// One problem in a Scenario file, at the node that has it.
public struct ScenarioDiagnostic: Sendable, Hashable, Codable, CustomStringConvertible {
    public enum Code: String, Sendable, Hashable, Codable, CaseIterable {
        /// The text is not YAML (or JSON).
        case syntax
        case duplicateKey
        case unknownKey
        case unknownVerb
        case missingVerb
        case multipleVerbs
        case missingKey
        /// Wrong type, or a value the runtime refuses.
        case invalidValue
        case undeclaredVariable
    }

    public var position: ScenarioSourcePosition
    /// Where in the document: `steps[3].tap.label`.
    public var path: String
    public var code: Code
    public var message: String

    public init(position: ScenarioSourcePosition, path: String, code: Code, message: String) {
        self.position = position
        self.path = path
        self.code = code
        self.message = message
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
