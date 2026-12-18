import Foundation
import TrailLogging
import TrailRuntime
import TrailToolCalls
import Yams

/// Reads a Scenario file (YAML, or JSON — the same path) into a `Scenario`.
///
/// Two phases: Yams composes the text into nodes that keep their `line:column`; this reader walks
/// the nodes, builds the model and reports every problem at the node that has it. `YAMLDecoder`
/// would lose the position of semantic errors and would read `yes`/`on` as booleans: here a
/// plain scalar is `true`/`false`, `null`, a number or text.
///
/// Every step is checked by the batch's own decoder (`ToolCallDecoder`), so a file that
/// validates is a list of calls a batch would accept — no second set of rules.
public enum ScenarioParser {
    public static func parse(_ source: String) -> Result<Scenario, ScenarioValidationFailure> {
        // One leading byte order mark is part of the encoding, not of the text; the guard refuses
        // one anywhere else.
        var source = source
        if source.unicodeScalars.first == "\u{FEFF}" {
            source = String(source.unicodeScalars.dropFirst())
        }
        if let problem = ScenarioSourceGuard.firstProblem(in: source) {
            return .failure(.init(diagnostics: [problem]))
        }
        let root: Node
        do {
            guard let node = try Yams.compose(yaml: source) else {
                return .failure(.init(diagnostics: [
                    .init(position: .init(line: 1, column: 1), path: "", code: .missingKey, message: "The file is empty."),
                ]))
            }
            root = node
        } catch {
            return .failure(.init(diagnostics: [syntaxDiagnostic(error)]))
        }
        var reader = ScenarioNodeReader(lines: source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
        reader.checkStructure(root, path: "")
        let scenario = reader.scenario(root)
        if reader.diagnostics.isEmpty, let scenario {
            return .success(scenario)
        }
        return .failure(.init(diagnostics: reader.diagnostics))
    }

    static func syntaxDiagnostic(_ error: any Error) -> ScenarioDiagnostic {
        guard let error = error as? YamlError else {
            return .init(position: .init(line: 1, column: 1), path: "", code: .syntax, message: "\(error)")
        }
        switch error {
        case let .scanner(_, problem, mark, _), let .parser(_, problem, mark, _),
             let .composer(_, problem, mark, _):
            return .init(
                position: .init(line: mark.line, column: mark.column),
                path: "",
                code: .syntax,
                message: "Invalid YAML: \(problem)."
            )
        case let .duplicatedKeysInMapping(duplicates, context):
            return .init(
                position: .init(line: context.mark.line, column: context.mark.column),
                path: "",
                code: .duplicateKey,
                message: "Duplicated key \(duplicates.map { "\"\($0)\"" }.joined(separator: ", "))."
            )
        case let .reader(problem, _, _, _):
            return .init(position: .init(line: 1, column: 1), path: "", code: .syntax, message: "Unreadable text: \(problem).")
        default:
            return .init(position: .init(line: 1, column: 1), path: "", code: .syntax, message: "Invalid YAML: \(error).")
        }
    }
}

struct KeyedNode {
    let key: String
    let keyNode: Node
    let value: Node
}

struct ScenarioNodeReader {
    static let headerKeys = ["name", "description", "app", "platform", "vars", "steps"]
    static let variableKeys = ["default", "secret"]
    private static let logger = TrailLogger(.workspace, "scenario-parser")
    /// A stand-in for a variable without a default while validating: the decoder needs a value.
    static let probeValue = "x"

    /// The file's lines, to quote a step as written.
    let lines: [String]
    var diagnostics: [ScenarioDiagnostic] = []
    var declared: [ScenarioVariable] = []
    /// Nodes visited by every walk of this reader. Yams hands an alias back as the anchored node
    /// itself, so a tree can hold one node many times over and a walk visits each time: the count,
    /// not the size of the text, bounds the work.
    var visits = 0

    /// Counts one visited node; `false` once the budget is gone, with one diagnostic at the node
    /// that crossed it. Every walk over the tree calls it first and stops on `false`.
    mutating func visit(_ node: Node, path: String) -> Bool {
        visits += 1
        guard visits <= ScenarioLimits.nodeVisits else {
            if visits == ScenarioLimits.nodeVisits + 1 {
                tooLarge(node, path, .nodes, ScenarioLimits.nodeVisits, "The file is too large to read: it has more than \(ScenarioLimits.nodeVisits) nodes once repeated values are counted.")
            }
            return false
        }
        return true
    }

    // MARK: Header

    mutating func scenario(_ root: Node) -> Scenario? {
        guard let pairs = mapping(root, path: "", what: "The scenario") else { return nil }
        rejectUnknown(pairs, allowed: Self.headerKeys, path: "")
        let fields = first(pairs)

        if let node = fields["vars"] {
            declared = variables(node.value)
        }
        let name = required(fields["name"], in: root, key: "name").flatMap { string($0.value, path: "name") }
        let description = fields["description"].flatMap { string($0.value, path: "description") }
        let app = required(fields["app"], in: root, key: "app").flatMap { node in
            string(node.value, path: "app").flatMap { identifier in
                runtimeCheck(node.value, path: "app") { try ApplicationTarget(identifier: identifier) }
                    .map { _ in identifier }
            }
        }
        var platform: DevicePlatform?
        if let node = fields["platform"], let raw = string(node.value, path: "platform") {
            platform = DevicePlatform(rawValue: raw)
            if platform == nil {
                fail(node.value, "platform", .invalidValue, "Unknown platform \"\(raw)\"; use ios or android.")
            }
        }

        var steps: [ScenarioStep] = []
        if let node = required(fields["steps"], in: root, key: "steps") {
            if let sequence = node.value.sequence {
                if sequence.isEmpty {
                    fail(node.value, "steps", .missingKey, "A scenario needs at least one step.")
                }
                if sequence.count > ScenarioLimits.steps {
                    tooLarge(sequence[ScenarioLimits.steps], "steps[\(ScenarioLimits.steps)]", .steps, ScenarioLimits.steps, "A scenario has at most \(ScenarioLimits.steps) steps.")
                }
                for (index, stepNode) in sequence.enumerated().prefix(ScenarioLimits.steps) {
                    if let step = step(stepNode, index: index, app: app) {
                        steps.append(step)
                    }
                }
            } else {
                fail(node.value, "steps", .invalidValue, "`steps` is a list of steps.")
            }
        }
        guard let name, let app else { return nil }
        let scenario = Scenario(name: name, description: description, app: app, platform: platform, vars: declared, steps: steps)
        for (index, step) in steps.enumerated() {
            if let misuse = scenario.secretMisuse(in: step, index: index),
               let stepNode = fields["steps"]?.value.sequence?[index]
            {
                fail(locate(misuse.field, in: stepNode, tool: step.tool) ?? stepNode, "steps[\(index)].\(step.tool)", .invalidValue, misuse.message)
            }
        }
        return scenario
    }

    /// `NAME: default` or `NAME: { secret: true, default: value }`.
    mutating func variables(_ node: Node) -> [ScenarioVariable] {
        guard let pairs = mapping(node, path: "vars", what: "`vars`") else { return [] }
        var variables: [ScenarioVariable] = []
        var seen: Set<String> = []
        for pair in pairs {
            let path = "vars.\(pair.key)"
            // A repeated name is reported by `checkStructure`; the first declaration stands.
            guard seen.insert(pair.key).inserted else { continue }
            if seen.count > ScenarioLimits.variables {
                tooLarge(pair.keyNode, "vars", .variables, ScenarioLimits.variables, "A scenario declares at most \(ScenarioLimits.variables) variables.")
                break
            }
            guard ToolCallVariables.isName(pair.key) else {
                fail(pair.keyNode, path, .invalidValue, "A variable name is UPPER_SNAKE_CASE, like EMAIL or API_TOKEN.")
                continue
            }
            var variable = ScenarioVariable(name: pair.key)
            if let scalar = pair.value.scalar {
                // `NAME:` and `NAME: ~` have no default, like `NAME: {}`; an empty default is `""`.
                variable.defaultValue = Self.isNull(scalar) ? nil : scalar.string
            } else if let fields = mapping(pair.value, path: path, what: "A variable") {
                rejectUnknown(fields, allowed: Self.variableKeys, path: path)
                for field in fields {
                    switch field.key {
                    case "default":
                        if let scalar = field.value.scalar {
                            variable.defaultValue = scalar.string
                        } else {
                            fail(field.value, "\(path).default", .invalidValue, "\(path).default is text.")
                        }
                    case "secret": variable.secret = bool(field.value, path: "\(path).secret") ?? false
                    default: break
                    }
                }
            }
            variables.append(variable)
        }
        return variables
    }

    // MARK: Steps

    mutating func step(_ node: Node, index: Int, app: String?) -> ScenarioStep? {
        let path = "steps[\(index)]"
        // `- go_home`: a tool without arguments, written as its name.
        if let scalar = node.scalar {
            let tool = scalar.string
            guard ToolCallDecoder.argumentKeys(of: tool) != nil else {
                fail(node, "\(path).\(tool)", .unknownTool, "Unknown tool \(tool). Tools: \(ToolCallTools.names.joined(separator: ", ")).")
                return nil
            }
            return decodedStep(tool: tool, call: [tool: .object([:])], node: node, index: index, app: app)
        }
        guard let pairs = mapping(node, path: path, what: "A step") else { return nil }
        if let id = pairs.first(where: { $0.key == "id" }) {
            fail(id.keyNode, "\(path).id", .unknownKey, "A step has no id: name the element inside query and the step with title.")
            return nil
        }
        let toolPairs = pairs.filter { !ToolCallDecoder.stepKeys.contains($0.key) }
        guard toolPairs.count == 1, let toolPair = toolPairs.first else {
            if toolPairs.isEmpty {
                fail(node, path, .missingTool, "A step needs one tool, like `- tap: { query: Save }`.")
            } else {
                fail(toolPairs[1].keyNode, path, .multipleTools, "A step has one tool; found \(toolPairs.map(\.key).joined(separator: ", ")).")
            }
            return nil
        }
        let tool = toolPair.key
        let toolPath = "\(path).\(tool)"
        guard let keys = ToolCallDecoder.argumentKeys(of: tool) else {
            fail(toolPair.keyNode, toolPath, .unknownTool, "Unknown tool \(tool). Tools: \(ToolCallTools.names.joined(separator: ", ")).")
            return nil
        }
        let before = diagnostics.count
        if let arguments = toolPair.value.mapping {
            for pair in arguments.compactMap(keyed) where !keys.contains(pair.key) {
                fail(pair.keyNode, "\(toolPath).\(pair.key)", .unknownKey, "Unknown argument \(pair.key). \(tool) takes: \(keys.sorted().joined(separator: ", ")).")
            }
        }
        checkVariables(node, path: path)
        checkNoElementReferences(toolPair.value, path: toolPath)
        guard diagnostics.count == before else { return nil }

        guard case var .object(call) = value(node, path: path) else { return nil }
        // `- go_home:` with nothing after it is the same step as `- go_home`.
        if call[tool] == .null { call[tool] = .object([:]) }
        return decodedStep(tool: tool, call: call, node: node, index: index, app: app)
    }

    /// Checks the step with the batch's decoder and keeps it as written.
    mutating func decodedStep(
        tool: String,
        call: [String: ToolCallValue],
        node: Node,
        index: Int,
        app: String?
    ) -> ScenarioStep? {
        let path = "steps[\(index)]"
        let toolPath = "\(path).\(tool)"
        let draft = ScenarioStep(tool: tool, title: nil, summary: tool, position: position(node), call: call)
        let probe = Dictionary(declared.map { ($0.name, $0.defaultValue ?? Self.probeValue) }, uniquingKeysWith: { first, _ in first })
        let decoded: ToolCallStep
        do {
            decoded = try ToolCallDecoder.decode(draft.callWithDefaults(app: app ?? "com.example.app"), index: index, values: probe)
        } catch {
            fail(locate(error.field, in: node, tool: tool) ?? node, error.field.map { "\(toolPath).\($0)" } ?? path, .invalidValue, error.message)
            return nil
        }
        return ScenarioStep(
            tool: tool,
            title: decoded.title,
            summary: decoded.summary,
            position: position(node),
            call: call,
            source: source(of: node)
        )
    }

    /// The lines of a step, from its dash to the next line that is not part of it, without the
    /// list's indentation. A step that does not start its own line (JSON, one-line lists) is
    /// written again from its nodes.
    func source(of node: Node) -> String {
        let start = position(node)
        if lines.indices.contains(start.line - 1) {
            let first = lines[start.line - 1]
            let indentation = first.prefix { $0 == " " }.count
            let lead = first.unicodeScalars.prefix(start.column - 1).dropFirst(indentation)
            if lead.first == "-", lead.dropFirst().allSatisfy({ $0 == " " }) {
                let rest = lines[start.line...].prefix { line in
                    let text = line.drop { $0 == " " }
                    return text.isEmpty || text == "\r" || line.count - text.count > indentation
                }
                var block = [first] + rest
                while let last = block.last, last.allSatisfy(\.isWhitespace) { block.removeLast() }
                return block.map { String($0.dropFirst(min(indentation, $0.prefix { $0 == " " }.count))) }
                    .joined(separator: "\n")
            }
        }
        do {
            return try Yams.serialize(node: Node([node])).trimmingCharacters(in: .newlines)
        } catch {
            Self.logger.debug("Step text not written again", ["error": .error(error)])
            return ""
        }
    }

    /// Every `${NAME}` in the step names a declared variable.
    mutating func checkVariables(_ node: Node, path: String) {
        let names = Set(declared.map(\.name))
        for scalar in scalars(node, path: path) {
            for name in ToolCallVariables.names(in: scalar.string) where !names.contains(name) {
                fail(.scalar(scalar), path, .undeclaredVariable, "${\(name)} is not declared; add it under vars.")
            }
        }
    }

    /// `@e3` lives in one agent's screen; a file names elements by label, id or role.
    mutating func checkNoElementReferences(_ node: Node, path: String) {
        guard visit(node, path: path), let pairs = node.mapping else { return }
        for pair in pairs.compactMap(keyed) {
            if ["query", "within", "elementId"].contains(pair.key), let text = pair.value.scalar?.string,
               ToolCallVariables.isElementReference(text) || (pair.key == "elementId")
            {
                fail(pair.value, "\(path).\(pair.key)", .invalidValue, "\(text) names an element of one screen read; a scenario names it by accessibilityIdentifier, else by label or role.")
            } else {
                checkNoElementReferences(pair.value, path: "\(path).\(pair.key)")
            }
        }
    }

    /// The node of `field` (`query.label`) inside the step's arguments.
    func locate(_ field: String?, in step: Node, tool: String) -> Node? {
        guard let field else { return nil }
        if ToolCallDecoder.stepKeys.contains(field) {
            return step.mapping?.first { $0.key.string == field }?.value
        }
        var current = step.mapping?.first { $0.key.string == tool }?.value
        for part in field.split(separator: ".") {
            current = current?.mapping?.first { $0.key.string == String(part) }?.value
        }
        return current
    }

    // MARK: Structure

    /// Mappings read by key text, in one pass over the tree: Yams tells `TRUE` from `"TRUE"` (two
    /// tags), the file means one key, so a repeat is refused at the second key. Also refuses a
    /// scalar longer than the limit.
    mutating func checkStructure(_ node: Node, path: String) {
        guard visit(node, path: path) else { return }
        switch node {
        case let .scalar(scalar):
            if scalar.string.utf8.count > ScenarioLimits.scalarBytes {
                tooLarge(node, path, .text, ScenarioLimits.scalarBytes, "Text longer than \(ScenarioLimits.scalarBytes) bytes.")
            }
        case let .mapping(mapping):
            var seen: Set<String> = []
            for pair in mapping {
                guard let key = pair.key.scalar?.string else {
                    // Reported where the keys are read; the value is still checked.
                    checkStructure(pair.value, path: path)
                    continue
                }
                let at = path.isEmpty ? key : "\(path).\(key)"
                checkStructure(pair.key, path: at)
                if !seen.insert(key).inserted {
                    fail(pair.key, at, .duplicateKey, "Duplicated key \"\(key)\".")
                    continue
                }
                checkStructure(pair.value, path: at)
            }
        case let .sequence(sequence):
            for (index, element) in sequence.enumerated() {
                checkStructure(element, path: "\(path)[\(index)]")
            }
        case .alias:
            break
        }
    }

    // MARK: Values

    /// The node as the JSON value a batch would send.
    mutating func value(_ node: Node, path: String = "") -> ToolCallValue {
        guard visit(node, path: path) else { return .null }
        switch node {
        case let .scalar(scalar):
            guard scalar.style == .plain else { return .string(scalar.string) }
            switch scalar.string {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null", "~", "": return .null
            default:
                // Decimal numbers only: `0x10`, `1_000` and `.5` stay text.
                guard scalar.string.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?/) != nil else {
                    return .string(scalar.string)
                }
                if let integer = Int(scalar.string) { return .integer(integer) }
                if let number = Double(scalar.string), number.isFinite { return .number(number) }
                return .string(scalar.string)
            }
        case let .mapping(mapping):
            var object: [String: ToolCallValue] = [:]
            for pair in mapping {
                object[pair.key.string ?? ""] = value(pair.value, path: path)
            }
            return .object(object)
        case let .sequence(sequence):
            var array: [ToolCallValue] = []
            for element in sequence {
                array.append(value(element, path: path))
            }
            return .array(array)
        case let .alias(alias):
            return .string(alias.anchor.rawValue)
        }
    }

    static func isNull(_ scalar: Node.Scalar) -> Bool {
        scalar.style == .plain && ["", "~", "null", "Null", "NULL"].contains(scalar.string)
    }

    mutating func scalars(_ node: Node, path: String = "") -> [Node.Scalar] {
        guard visit(node, path: path) else { return [] }
        switch node {
        case let .scalar(scalar):
            return [scalar]
        case let .mapping(mapping):
            var found: [Node.Scalar] = []
            for pair in mapping { found += scalars(pair.value, path: path) }
            return found
        case let .sequence(sequence):
            var found: [Node.Scalar] = []
            for element in sequence { found += scalars(element, path: path) }
            return found
        case .alias:
            return []
        }
    }

    // MARK: Helpers

    func position(_ node: Node) -> ScenarioSourcePosition {
        guard let mark = node.mark else { return .init(line: 1, column: 1) }
        return .init(line: mark.line, column: mark.column)
    }

    mutating func fail(_ node: Node, _ path: String, _ code: ScenarioDiagnostic.Code, _ message: String) {
        diagnostics.append(.init(position: position(node), path: path, code: code, message: message))
    }

    mutating func tooLarge(
        _ node: Node, _ path: String, _ kind: ScenarioDiagnostic.Limit.Kind, _ maximum: Int, _ message: String
    ) {
        diagnostics.append(.init(position: position(node), path: path, limit: .init(kind, maximum: maximum), message: message))
    }

    func keyed(_ pair: (key: Node, value: Node)) -> KeyedNode? {
        guard let key = pair.key.scalar?.string else { return nil }
        return KeyedNode(key: key, keyNode: pair.key, value: pair.value)
    }

    mutating func mapping(_ node: Node, path: String, what: String) -> [KeyedNode]? {
        guard let mapping = node.mapping else {
            fail(node, path, .invalidValue, "\(what) is a mapping of keys.")
            return nil
        }
        var pairs: [KeyedNode] = []
        for pair in mapping {
            guard let keyed = keyed(pair) else {
                fail(pair.key, path, .invalidValue, "A key is plain text.")
                continue
            }
            pairs.append(keyed)
        }
        return pairs
    }

    func first(_ pairs: [KeyedNode]) -> [String: KeyedNode] {
        var fields: [String: KeyedNode] = [:]
        for pair in pairs where fields[pair.key] == nil {
            fields[pair.key] = pair
        }
        return fields
    }

    mutating func rejectUnknown(_ pairs: [KeyedNode], allowed: [String], path: String) {
        for pair in pairs where !allowed.contains(pair.key) {
            let at = path.isEmpty ? pair.key : "\(path).\(pair.key)"
            fail(pair.keyNode, at, .unknownKey, "Unknown key \(pair.key). Keys: \(allowed.joined(separator: ", ")).")
        }
    }

    mutating func required(_ pair: KeyedNode?, in node: Node, key: String) -> KeyedNode? {
        guard let pair else {
            fail(node, key, .missingKey, "The scenario needs \(key).")
            return nil
        }
        return pair
    }

    mutating func string(_ node: Node, path: String) -> String? {
        guard let scalar = node.scalar, !scalar.string.isEmpty else {
            fail(node, path, .invalidValue, "\(path) is non-empty text.")
            return nil
        }
        return scalar.string
    }

    mutating func bool(_ node: Node, path: String) -> Bool? {
        switch node.scalar?.string {
        case "true": return true
        case "false": return false
        default:
            fail(node, path, .invalidValue, "\(path) is true or false.")
            return nil
        }
    }

    mutating func runtimeCheck<Value>(_ node: Node, path: String, _ build: () throws -> Value) -> Value? {
        do {
            return try build()
        } catch let error as TrailError {
            fail(node, path, .invalidValue, error.message)
        } catch {
            fail(node, path, .invalidValue, "\(error)")
        }
        return nil
    }
}
