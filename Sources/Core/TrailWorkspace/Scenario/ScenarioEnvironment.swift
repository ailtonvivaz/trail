import Foundation
import TrailRuntime

/// The values of a Scenario's variables for one Run.
///
/// The client gathers what the user gave (`--env`, an env file, its own process environment) for
/// the declared names only; the daemon applies defaults here, the same for every surface.
public struct ScenarioEnvironment: Sendable, Hashable {
    public let values: [String: String]
    /// Hides the secret values in the text Trail writes about the Run.
    public let mask: SecretMask

    public init(scenario: Scenario, provided: [String: String]) throws {
        let undeclared = provided.keys.filter { scenario.variable(named: $0) == nil }.sorted()
        guard undeclared.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Not declared in the scenario's vars: \(undeclared.joined(separator: ", "))."
            )
        }
        var values: [String: String] = [:]
        var missing: [String] = []
        for variable in scenario.vars {
            if let value = provided[variable.name] ?? variable.defaultValue {
                values[variable.name] = value
            } else {
                missing.append(variable.name)
            }
        }
        guard missing.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "No value for \(missing.joined(separator: ", ")); pass --env NAME=value.",
                details: missing.map { .init(key: "variable", value: $0) }
            )
        }
        self.values = values
        mask = SecretMask(secrets: scenario.vars.filter(\.secret).compactMap { values[$0.name] })
    }
}
