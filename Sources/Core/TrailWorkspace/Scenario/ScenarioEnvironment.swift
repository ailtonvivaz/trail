import Foundation
import TrailRuntime

/// The values of a Scenario's variables for one Run.
///
/// The client gathers what the user gave (`--env`, an env file, its own process environment) for
/// the declared names only; the daemon applies defaults and `required` here, the same for every
/// surface.
public struct ScenarioEnvironment: Sendable, Hashable {
    public let values: [String: String]
    public let mask: ScenarioSecretMask

    public init(scenario: Scenario, provided: [String: String]) throws {
        let undeclared = provided.keys.filter { scenario.variable(named: $0) == nil }.sorted()
        guard undeclared.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Not declared in the scenario's env: \(undeclared.joined(separator: ", "))."
            )
        }
        var values: [String: String] = [:]
        var missing: [String] = []
        for variable in scenario.env {
            if let value = provided[variable.name] ?? variable.defaultValue {
                values[variable.name] = value
            } else if variable.required {
                missing.append(variable.name)
            }
        }
        // A variable used in a step needs a value even when not marked required.
        let used = Set(scenario.steps.flatMap { $0.action.texts.flatMap(\.variables) })
        missing += used.filter { values[$0] == nil && !missing.contains($0) }.sorted()
        guard missing.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "No value for \(missing.joined(separator: ", ")); pass --env NAME=value.",
                details: missing.map { .init(key: "variable", value: $0) }
            )
        }
        self.values = values
        mask = ScenarioSecretMask(
            secrets: scenario.env.filter(\.secret).compactMap { values[$0.name] }
        )
    }
}

/// Hides secret values in everything a Run shows: step messages, errors echoed from the runtime,
/// run.json and logs.
public struct ScenarioSecretMask: Sendable, Hashable {
    public static let placeholder = "••••"
    /// Longest first, so a secret that contains another is hidden whole.
    private let secrets: [String]

    /// Each secret is also hidden in its JSON-escaped form (`"` → `\"`, `\` → `\\`, control
    /// characters), so masking text that is already JSON (an evidence snapshot) misses nothing.
    public init(secrets: [String]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var forms = Set<String>()
        for secret in secrets where !secret.isEmpty {
            forms.insert(secret)
            if let data = try? encoder.encode(secret),
               let quoted = String(data: data, encoding: .utf8),
               quoted.count >= 2
            {
                forms.insert(String(quoted.dropFirst().dropLast()))
            }
        }
        self.secrets = forms.sorted { $0.count > $1.count }
    }

    public var isEmpty: Bool { secrets.isEmpty }

    public func apply(_ text: String) -> String {
        secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: Self.placeholder) }
    }
}
