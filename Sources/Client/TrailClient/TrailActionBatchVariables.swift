import Foundation
import TrailToolCalls

/// Where the `${NAME}` values of a batch come from, the same for the CLI and the MCP server: values the
/// caller passed (`--env`, `--env-file`) first, then `TRAIL_VAR_NAME` in the environment. No other
/// environment variable is read, so a batch can never name a token the user keeps for something else.
public enum TrailActionBatchVariables {
    public static let environmentPrefix = "TRAIL_VAR_"

    /// The arguments a `${NAME}` may fill: text typed into the app and the query that finds a field.
    /// Anywhere else (a URL, launch arguments) the value could leave the device, so it is refused.
    public static let argumentsTakingVariables: Set<String> = ["text", "query"]

    /// The values of every name the steps use. A name with no value, or one outside `text` and
    /// `query`, refuses the batch before it runs.
    public static func resolve(
        steps: [TrailActionBatchStep],
        explicit: [String: String] = [:],
        environment: [String: String]
    ) throws -> [String: String] {
        try requireVariablesInTextAndQuery(steps)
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

    private static func requireVariablesInTextAndQuery(_ steps: [TrailActionBatchStep]) throws {
        // A page opened by URL could be anyone's: a value typed into it would leave the device.
        if !names(in: steps).isEmpty, let index = steps.firstIndex(where: { $0["open_url"] != nil }) {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Step \(index + 1) (open_url): a batch that opens a URL cannot use ${NAME}; open it in its own call first.",
                details: [.init(key: "step", value: String(index + 1)), .init(key: "tool", value: "open_url")]
            )
        }
        for (offset, step) in steps.enumerated() {
            for (tool, arguments) in step {
                guard case let .object(arguments) = arguments else { continue }
                for (key, value) in arguments where !argumentsTakingVariables.contains(key) {
                    if let name = names(in: [[key: value]]).first {
                        throw TrailClientError(
                            code: .invalidArgument,
                            message: "Step \(offset + 1) (\(tool)): ${\(name)} goes only in text or query, never in \(key).",
                            details: [
                                .init(key: "step", value: String(offset + 1)),
                                .init(key: "field", value: key),
                            ]
                        )
                    }
                }
            }
        }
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
