import Foundation
import TrailRuntime
import TrailToolCalls
import Yams

/// Prints a Scenario in its one canonical YAML form: header in a fixed order, the tool first in
/// each step, arguments as a flow mapping with sorted keys. A recorder or an agent prints through
/// here, so the same Scenario always diffs to nothing, and the text reads back to the same steps.
public enum ScenarioWriter {
    public static let schemaComment = "# yaml-language-server: $schema=trail-scenario.schema.json\n"

    public static func yaml(_ scenario: Scenario) throws -> String {
        try schemaComment + Yams.serialize(node: node(scenario), width: -1, allowUnicode: true)
    }

    static func node(_ scenario: Scenario) -> Node {
        var pairs: [(Node, Node)] = [(key("name"), text(scenario.name))]
        if let description = scenario.description { pairs.append((key("description"), text(description))) }
        pairs.append((key("app"), text(scenario.app)))
        if let platform = scenario.platform { pairs.append((key("platform"), text(platform.rawValue))) }
        if !scenario.vars.isEmpty {
            pairs.append((key("vars"), block(scenario.vars.map { (key($0.name), variable($0)) })))
        }
        pairs.append((key("steps"), .sequence(.init(scenario.steps.map(step), Tag(.seq), .block))))
        return block(pairs)
    }

    static func variable(_ variable: ScenarioVariable) -> Node {
        if !variable.secret, let value = variable.defaultValue { return text(value) }
        var pairs: [(Node, Node)] = []
        if variable.secret { pairs.append((key("secret"), plain("true"))) }
        if let value = variable.defaultValue { pairs.append((key("default"), text(value))) }
        return flow(pairs)
    }

    static func step(_ step: ScenarioStep) -> Node {
        // A tool without arguments or modifiers is just its name: `- go_home`.
        if step.call.count == 1, step.call[step.tool] == .object([:]) {
            return plain(step.tool)
        }
        var pairs: [(Node, Node)] = [(key(step.tool), value(step.call[step.tool] ?? .object([:])))]
        for modifier in ["id", "title", "timeout"] {
            if let value = step.call[modifier] { pairs.append((key(modifier), self.value(value))) }
        }
        return block(pairs)
    }

    // MARK: Nodes

    static func value(_ value: ToolCallValue) -> Node {
        switch value {
        case .null: plain("null")
        case let .bool(flag): plain(flag ? "true" : "false")
        case let .integer(number): plain(String(number))
        case let .number(number): plain(number == number.rounded() ? String(format: "%.1f", number) : String(number))
        case let .string(string): text(string)
        case let .array(values): .sequence(.init(values.map(self.value), Tag(.seq), .flow))
        case .object(let object) where object.isEmpty: flow([])
        case let .object(object): flow(object.keys.sorted().map { (key($0), self.value(object[$0]!)) })
        }
    }

    static func key(_ name: String) -> Node { plain(name) }

    static func plain(_ value: String) -> Node {
        .scalar(.init(value, Tag(.str), .plain))
    }

    /// Text quoted when a YAML reader could take it for something else (`no`, `1.0`, `null`, ``),
    /// so other tools read what the Scenario means; the emitter quotes the rest when it must.
    static func text(_ value: String) -> Node {
        .scalar(.init(value, Tag(.str), looksTyped(value) ? .doubleQuoted : .any))
    }

    static func looksTyped(_ value: String) -> Bool {
        let lowered = value.lowercased()
        if ["", "~", "null", "true", "false", "yes", "no", "on", "off", "y", "n"].contains(lowered) { return true }
        return Double(value) != nil || Int(value) != nil
            || value.range(of: #"^[-+]?(0x|0o|\.)"#, options: .regularExpression) != nil
    }

    static func block(_ pairs: [(Node, Node)]) -> Node {
        .mapping(.init(pairs, Tag(.map), .block))
    }

    static func flow(_ pairs: [(Node, Node)]) -> Node {
        .mapping(.init(pairs, Tag(.map), .flow))
    }
}
