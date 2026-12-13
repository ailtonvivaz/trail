import Foundation
import TrailToolCalls

/// Where the `${NAME}` values of a batch come from, the same for the CLI and the MCP server: values the
/// caller passed (`--env`, `--env-file`) first, then `TRAIL_VAR_NAME` in the environment. No other
/// environment variable is read, so a batch can never name a token the user keeps for something else.
public enum TrailActionBatchVariables {
    public static let environmentPrefix = "TRAIL_VAR_"

    /// The values of every name the steps use. A name with no value refuses the batch before it runs.
    public static func resolve(
        steps: [TrailActionBatchStep],
        explicit: [String: String] = [:],
        environment: [String: String]
    ) throws -> [String: String] {
        var values: [String: String] = [:]
        var missing: [String] = []
        for name in names(in: steps) {
            if let value = explicit[name] ?? environment[environmentPrefix + name] {
                values[name] = value
            } else if !missing.contains(name) {
                missing.append(name)
            }
        }
        guard missing.isEmpty else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "No value for " + missing.map { "${\($0)}" }.joined(separator: ", ")
                    + ". Set " + missing.map { environmentPrefix + $0 }.joined(separator: ", ")
                    + " in the environment.",
                details: missing.map { .init(key: "variable", value: $0) }
            )
        }
        return values
    }

    /// The `${NAME}` names the steps use, in order, once each.
    public static func names(in steps: [TrailActionBatchStep]) -> [String] {
        var names: [String] = []
        func visit(_ value: ToolCallValue) {
            switch value {
            case let .string(text):
                for name in ToolCallVariables.names(in: text) where !names.contains(name) { names.append(name) }
            case let .array(items): items.forEach(visit)
            case let .object(object): object.keys.sorted().forEach { visit(object[$0]!) }
            default: break
            }
        }
        for step in steps { visit(.object(step)) }
        return names
    }
}
