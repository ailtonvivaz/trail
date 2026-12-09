import Foundation
import TrailRuntime
import Yams

/// Reads a Scenario file (YAML, or JSON — the same path) into a `Scenario`.
///
/// Two phases: Yams composes the text into nodes that keep their
/// `line:column`; this reader walks the nodes, builds the model and reports every problem at the
/// node that has it. `YAMLDecoder` would lose the position of semantic errors and would read
/// `yes`/`on` as booleans. Scalars are read as raw text; booleans are only `true`/`false`.
///
/// Every value the runtime validates (query, wait condition, scroll, input text, durations) is
/// checked here by building the runtime's own type, so a file that validates is a file the
/// runtime accepts — no second set of rules.
public enum ScenarioParser {
    public static func parse(_ source: String) -> Result<Scenario, ScenarioValidationFailure> {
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
        var reader = ScenarioNodeReader()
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

private struct KeyedNode {
    let key: String
    let keyNode: Node
    let value: Node
}

private struct ScenarioNodeReader {
    static let envelopeKeys = ["name", "description", "app", "platform", "env", "steps"]
    static let variableKeys = ["default", "required", "secret"]
    /// A stand-in for every variable while validating: the runtime's checks need a value.
    static let probeValue = "x"

    var diagnostics: [ScenarioDiagnostic] = []
    var declared: Set<String> = []
    /// The scenario's app when it is a valid identifier: the target the runtime checks run with.
    var probeApplication: String?

    var probeValues: [String: String] {
        Dictionary(uniqueKeysWithValues: declared.map { ($0, Self.probeValue) })
    }

    // MARK: Envelope

    mutating func scenario(_ root: Node) -> Scenario? {
        guard let pairs = mapping(root, path: "", what: "The scenario") else { return nil }
        rejectUnknown(pairs, allowed: Self.envelopeKeys, path: "")
        let fields = first(pairs)

        var env: [ScenarioEnvVariable] = []
        if let node = fields["env"] {
            env = environment(node.value)
            declared = Set(env.map(\.name))
        }
        let name = required(fields["name"], in: root, key: "name", path: "").flatMap { string($0.value, path: "name") }
        let description = fields["description"].flatMap { string($0.value, path: "description") }
        let app = required(fields["app"], in: root, key: "app", path: "").flatMap { node in
            string(node.value, path: "app").flatMap { identifier in
                runtimeCheck(node.value, path: "app") { try ApplicationTarget(identifier: identifier) }
                    .map { _ in identifier }
            }
        }
        probeApplication = app
        var platform: DevicePlatform?
        if let node = fields["platform"], let raw = string(node.value, path: "platform") {
            platform = DevicePlatform(rawValue: raw)
            if platform == nil {
                fail(node.value, "platform", .invalidValue, "Unknown platform \"\(raw)\"; use ios or android.")
            }
        }

        var steps: [ScenarioStep] = []
        if let node = required(fields["steps"], in: root, key: "steps", path: "") {
            if let sequence = node.value.sequence {
                if sequence.isEmpty {
                    fail(node.value, "steps", .missingKey, "A scenario needs at least one step.")
                }
                for (index, stepNode) in sequence.enumerated() {
                    if let step = step(stepNode, path: "steps[\(index)]") {
                        steps.append(step)
                    }
                }
            } else {
                fail(node.value, "steps", .invalidValue, "`steps` is a list of steps.")
            }
        }
        guard let name, let app else { return nil }
        return Scenario(name: name, description: description, app: app, platform: platform, env: env, steps: steps)
    }

    mutating func environment(_ node: Node) -> [ScenarioEnvVariable] {
        guard let pairs = mapping(node, path: "env", what: "`env`") else { return [] }
        var variables: [ScenarioEnvVariable] = []
        for pair in pairs {
            let path = "env.\(pair.key)"
            guard ScenarioText.isVariableName(pair.key) else {
                fail(pair.keyNode, path, .invalidValue, "Variable names are UPPER_SNAKE_CASE: \"\(pair.key)\".")
                continue
            }
            var variable = ScenarioEnvVariable(name: pair.key)
            if isNull(pair.value) {
                variables.append(variable)
                continue
            }
            guard let fields = mapping(pair.value, path: path, what: "A variable") else { continue }
            rejectUnknown(fields, allowed: Self.variableKeys, path: path)
            for field in fields {
                switch field.key {
                case "default": variable.defaultValue = rawString(field.value, path: "\(path).default", allowEmpty: true)
                case "required": variable.required = bool(field.value, path: "\(path).required") ?? false
                case "secret": variable.secret = bool(field.value, path: "\(path).secret") ?? false
                default: break
                }
            }
            if variable.required, variable.defaultValue != nil {
                fail(pair.value, path, .invalidValue, "A required variable has no default.")
            }
            variables.append(variable)
        }
        return variables
    }

    // MARK: Steps

    mutating func step(_ node: Node, path: String) -> ScenarioStep? {
        let position = position(of: node)
        // `- back`: a verb alone.
        if let scalar = node.scalar {
            guard let verb = ScenarioVerb(rawValue: scalar.string) else {
                unknownVerb(scalar.string, at: node, path: path)
                return nil
            }
            guard verb.takesNoArguments else {
                fail(node, "\(path).\(verb.rawValue)", .missingKey, "`\(verb.rawValue)` needs arguments.")
                return nil
            }
            return action(verb, nil, site: node, path: "\(path).\(verb.rawValue)").map { ScenarioStep($0, position: position) }
        }
        guard let pairs = mapping(node, path: path, what: "A step") else { return nil }
        var verbs: [(ScenarioVerb, KeyedNode)] = []
        for pair in pairs {
            if let verb = ScenarioVerb(rawValue: pair.key) {
                verbs.append((verb, pair))
            } else if !ScenarioVerb.stepModifierKeys.contains(pair.key) {
                unknownVerb(pair.key, at: pair.keyNode, path: path)
            }
        }
        guard let firstVerb = verbs.first else {
            if !pairs.contains(where: { !ScenarioVerb.stepModifierKeys.contains($0.key) }) {
                fail(node, path, .missingVerb, "A step needs one verb (\(ScenarioVerb.allCases.map(\.rawValue).joined(separator: ", "))).")
            }
            return nil
        }
        if verbs.count > 1 {
            fail(
                verbs[1].1.keyNode,
                path,
                .multipleVerbs,
                "One verb per step; found \(verbs.map(\.0.rawValue).joined(separator: ", "))."
            )
            return nil
        }
        let (verb, verbPair) = firstVerb
        var step = ScenarioStep(.back, position: position)
        for pair in pairs {
            switch pair.key {
            case "id": step.id = string(pair.value, path: "\(path).id")
            case "title": step.title = string(pair.value, path: "\(path).title")
            case "timeout":
                step.timeout = milliseconds(pair.value, path: "\(path).timeout").flatMap { value in
                    runtimeCheck(pair.value, path: "\(path).timeout") { try ScenarioTimeout(milliseconds: value) }
                }
            default: break
            }
        }
        let verbValue: Node? = isNull(verbPair.value) ? nil : verbPair.value
        guard let action = action(verb, verbValue, site: verbPair.keyNode, path: "\(path).\(verb.rawValue)") else { return nil }
        step.action = action
        return step
    }

    mutating func unknownVerb(_ name: String, at node: Node, path: String) {
        let candidates = ScenarioVerb.allCases.map(\.rawValue) + ScenarioVerb.stepModifierKeys
        fail(node, path, .unknownVerb, "Unknown verb \"\(name)\"\(hint(name, candidates)).")
    }

    /// `node` nil: the verb was written alone. `site` places a diagnostic about the missing value.
    mutating func action(_ verb: ScenarioVerb, _ node: Node?, site: Node, path: String) -> ScenarioAction? {
        guard let node else {
            switch verb {
            case .launch: return .launch(app: nil, clearState: false, relaunch: false)
            case .terminate: return .terminate(app: nil)
            case .clearData: return .clearData(app: nil)
            case .back: return .back
            case .home: return .home
            case .scroll: return .scroll(until: nil, direction: .auto, within: nil, maxSwipes: nil)
            default:
                fail(site, path, .missingKey, "`\(verb.rawValue)` needs arguments.")
                return nil
            }
        }
        if node.scalar != nil {
            return shortAction(verb, node, path: path)
        }
        guard let pairs = mapping(node, path: path, what: "`\(verb.rawValue)`") else { return nil }
        let reported = diagnostics.count
        rejectUnknown(pairs, allowed: verb.allowedKeys, path: path)
        // A misspelled selector key already explains a missing selector.
        let hadUnknownKey = diagnostics.count > reported
        let fields = first(pairs)
        for key in verb.requiredFieldKeys where fields[key] == nil {
            fail(node, path, .missingKey, "`\(verb.rawValue)` needs \"\(key)\".")
        }
        let query = verb.usesSelector
            ? selector(pairs, in: node, path: path, required: verb.requiresSelector && !hadUnknownKey)
            : nil
        if verb.requiresSelector, query == nil { return nil }

        switch verb {
        case .launch:
            let app = fields["app"].flatMap { application($0.value, path: "\(path).app") }
            let clearState = fields["clearState"].flatMap { bool($0.value, path: "\(path).clearState") } ?? false
            let relaunch = fields["relaunch"].flatMap { bool($0.value, path: "\(path).relaunch") } ?? false
            return .launch(app: app, clearState: clearState, relaunch: relaunch)
        case .terminate:
            return .terminate(app: fields["app"].flatMap { application($0.value, path: "\(path).app") })
        case .clearData:
            return .clearData(app: fields["app"].flatMap { application($0.value, path: "\(path).app") })
        case .openUrl:
            return fields["url"].flatMap { url($0.value, path: "\(path).url") }.map { .openUrl($0) }
        case .tap, .doubleTap, .clear, .assertVisible, .assertNotVisible:
            guard let query else { return nil }
            let action: ScenarioAction = switch verb {
            case .tap: .tap(query)
            case .doubleTap: .doubleTap(query)
            case .clear: .clear(query)
            case .assertVisible: .assertVisible(query)
            default: .assertNotVisible(query)
            }
            return checkedInput(action, at: node, path: path)
        case .longPress:
            guard let query else { return nil }
            var duration: InputDuration?
            if let field = fields["duration"] {
                guard let value = inputDuration(field.value, path: "\(path).duration") else { return nil }
                duration = value
            }
            return checkedInput(.longPress(query, duration: duration), at: node, path: path)
        case .fill, .type, .assertText:
            guard let textNode = fields["text"],
                  let text = interpolated(textNode.value, path: "\(path).text", allowEmpty: verb == .fill)
            else { return nil }
            let action: ScenarioAction = switch verb {
            case .fill: .fill(query!, text: text)
            case .type: .type(query, text: text)
            default: .assertText(query!, text: text)
            }
            return checkedInput(action, at: node, path: path)
        case .pressKey:
            return fields["key"].flatMap { key($0.value, path: "\(path).key") }.map { .pressKey($0) }
        case .back:
            return .back
        case .home:
            return .home
        case .swipe:
            guard let fromNode = fields["from"], let toNode = fields["to"],
                  let from = point(fromNode.value, path: "\(path).from"),
                  let to = point(toNode.value, path: "\(path).to")
            else { return nil }
            var duration: InputDuration?
            if let field = fields["duration"] {
                guard let value = inputDuration(field.value, path: "\(path).duration") else { return nil }
                duration = value
            }
            return .swipe(from: from, to: to, duration: duration)
        case .scroll:
            return scroll(fields, query: query, at: node, path: path)
        case .waitFor:
            guard let query else { return nil }
            guard let wait = wait(query, fields, at: node, path: path, defaultUntil: .appears) else { return nil }
            return .waitFor(wait)
        }
    }

    mutating func shortAction(_ verb: ScenarioVerb, _ node: Node, path: String) -> ScenarioAction? {
        switch verb.shortForm {
        case .query:
            guard let value = interpolated(node, path: path, allowEmpty: false) else { return nil }
            let query = ScenarioQuery(value: value)
            let action: ScenarioAction = switch verb {
            case .tap: .tap(query)
            case .doubleTap: .doubleTap(query)
            case .longPress: .longPress(query, duration: nil)
            case .clear: .clear(query)
            case .waitFor: .waitFor(ScenarioWait(query: query))
            case .assertVisible: .assertVisible(query)
            default: .assertNotVisible(query)
            }
            return checkedInput(action, at: node, path: path)
        case .text:
            return interpolated(node, path: path, allowEmpty: false)
                .flatMap { checkedInput(.type(nil, text: $0), at: node, path: path) }
        case .url:
            return url(node, path: path).map { .openUrl($0) }
        case .app:
            let app = application(node, path: path)
            switch verb {
            case .launch: return app.map { .launch(app: $0, clearState: false, relaunch: false) }
            case .terminate: return app.map { .terminate(app: $0) }
            default: return app.map { .clearData(app: $0) }
            }
        case .key:
            return key(node, path: path).map { .pressKey($0) }
        case .direction:
            return direction(node, path: path).map { .scroll(until: nil, direction: $0, within: nil, maxSwipes: nil) }
        case nil:
            fail(node, path, .invalidValue, "`\(verb.rawValue)` is written as a mapping (\(verb.allowedKeys.filter { $0 != "accessibilityIdentifier" }.joined(separator: ", "))).")
            return nil
        }
    }

    mutating func scroll(_ fields: [String: KeyedNode], query: ScenarioQuery?, at node: Node, path: String) -> ScenarioAction? {
        var target: ScenarioWait?
        if let query {
            guard let wait = wait(query, fields, at: node, path: path, defaultUntil: .appears) else { return nil }
            target = wait
        } else {
            for key in ["until", "text"] where fields[key] != nil {
                fail(fields[key]!.keyNode, "\(path).\(key)", .invalidValue, "`\(key)` needs a selector to scroll to.")
            }
        }
        var direction = ScrollDirection.auto
        if let field = fields["direction"] {
            guard let value = self.direction(field.value, path: "\(path).direction") else { return nil }
            direction = value
        }
        var within: ScenarioQuery?
        if let field = fields["within"] {
            within = standaloneSelector(field.value, path: "\(path).within")
            if within == nil { return nil }
        }
        var maxSwipes: Int?
        if let field = fields["maxSwipes"] {
            guard let value = integer(field.value, path: "\(path).maxSwipes") else { return nil }
            maxSwipes = value
        }
        let action = ScenarioAction.scroll(until: target, direction: direction, within: within, maxSwipes: maxSwipes)
        // The runtime's own scroll rules (no `disappears`, swipe bounds).
        let values = probeValues
        let application = probeApplication
        _ = runtimeCheck(node, path: path) {
            try ScrollRequest(
                applicationID: application,
                until: target?.condition(values),
                direction: direction,
                within: within?.elementQuery(values),
                maxSwipes: maxSwipes ?? ScrollRequest.defaultMaxSwipes
            )
        }
        return action
    }

    mutating func wait(
        _ query: ScenarioQuery,
        _ fields: [String: KeyedNode],
        at node: Node,
        path: String,
        defaultUntil: ElementWaitUntil
    ) -> ScenarioWait? {
        var until = defaultUntil
        if let field = fields["until"] {
            guard let raw = string(field.value, path: "\(path).until") else { return nil }
            guard let value = ElementWaitUntil(rawValue: raw) else {
                let names = ElementWaitUntil.allCases.map(\.rawValue)
                fail(field.value, "\(path).until", .invalidValue, "Unknown condition \"\(raw)\"\(hint(raw, names)); use \(names.joined(separator: ", ")).")
                return nil
            }
            until = value
        }
        var text: ScenarioText?
        if let field = fields["text"] {
            guard until == .hasText else {
                fail(field.keyNode, "\(path).text", .invalidValue, "`text` only applies to `until: hasText`.")
                return nil
            }
            guard let value = interpolated(field.value, path: "\(path).text", allowEmpty: false) else { return nil }
            text = value
        } else if until == .hasText {
            fail(node, path, .missingKey, "`until: hasText` needs \"text\".")
            return nil
        }
        let wait = ScenarioWait(query: query, until: until, text: text)
        let values = probeValues
        guard runtimeCheck(node, path: path, { try wait.condition(values) }) != nil else { return nil }
        return wait
    }

    /// Builds the runtime's input request for an element action, so its text and query limits
    /// are the runtime's. Assertions check their query only.
    mutating func checkedInput(_ action: ScenarioAction, at node: Node, path: String) -> ScenarioAction? {
        let values = probeValues
        guard let app = probeApplication else { return action }
        let checked = runtimeCheck(node, path: path) { () throws -> Bool in
            let application = try ApplicationTarget(identifier: app)
            var input: InputAction?
            switch action {
            case let .tap(query):
                input = try .element(.tap(application: application, query: query.elementQuery(values)))
            case let .doubleTap(query):
                input = try .element(.doubleTap(application: application, query: query.elementQuery(values)))
            case let .longPress(query, duration):
                input = try .element(.longPress(
                    application: application,
                    query: query.elementQuery(values),
                    duration: duration ?? InputDuration(milliseconds: 1000)
                ))
            case let .fill(query, text):
                input = try .element(.fill(
                    application: application,
                    query: query.elementQuery(values),
                    text: text.resolved(values)
                ))
            case let .clear(query):
                input = try .element(.fill(application: application, query: query.elementQuery(values), text: ""))
            case let .type(query?, text):
                input = try .element(.type(
                    application: application,
                    query: query.elementQuery(values),
                    text: text.resolved(values)
                ))
            case let .type(nil, text):
                input = try .physical(.typeFocused(text: text.resolved(values)))
            case let .assertVisible(query), let .assertNotVisible(query):
                _ = try query.elementQuery(values)
            case let .assertText(query, text):
                _ = try ElementWaitCondition(query: query.elementQuery(values), until: .hasText, text: text.resolved(values))
            case let .waitFor(wait):
                _ = try wait.condition(values)
            default:
                break
            }
            if let input {
                _ = try InputActionRequest(actionID: UUID().uuidString.lowercased(), action: input)
            }
            return true
        }
        return checked == nil ? nil : action
    }

    // MARK: Selector

    /// The selector keys of a verb's mapping. `required`: at least one of value/label/id/role.
    mutating func selector(_ pairs: [KeyedNode], in node: Node, path: String, required: Bool) -> ScenarioQuery? {
        var query = ScenarioQuery()
        var present = false
        for pair in pairs {
            let key = ScenarioVerb.selectorAliases[pair.key] ?? pair.key
            guard ScenarioVerb.selectorKeys.contains(key) else { continue }
            present = true
            let fieldPath = "\(path).\(pair.key)"
            switch key {
            case "value": query.value = interpolated(pair.value, path: fieldPath, allowEmpty: false)
            case "label": query.label = interpolated(pair.value, path: fieldPath, allowEmpty: false)
            case "id": query.id = interpolated(pair.value, path: fieldPath, allowEmpty: false)
            case "role": query.role = role(pair.value, path: fieldPath)
            case "index":
                if let index = integer(pair.value, path: fieldPath) {
                    if index < 0 {
                        fail(pair.value, fieldPath, .invalidValue, "`index` is zero or greater.")
                    } else {
                        query.index = index
                    }
                }
            default: break
            }
        }
        if pairs.contains(where: { $0.key == "id" }), pairs.contains(where: { $0.key == "accessibilityIdentifier" }) {
            fail(node, path, .duplicateKey, "Use `id` or `accessibilityIdentifier`, not both.")
            return nil
        }
        guard present, query.value != nil || query.label != nil || query.id != nil || query.role != nil else {
            if required || present {
                fail(node, path, .missingKey, "A selector needs value, label, id or role.")
            }
            return nil
        }
        return query
    }

    /// A selector on its own (`within:`): a string is its `value`.
    mutating func standaloneSelector(_ node: Node, path: String) -> ScenarioQuery? {
        if node.scalar != nil {
            return interpolated(node, path: path, allowEmpty: false).map { ScenarioQuery(value: $0) }
        }
        guard let pairs = mapping(node, path: path, what: "A selector") else { return nil }
        rejectUnknown(pairs, allowed: ScenarioVerb.selectorKeys + Array(ScenarioVerb.selectorAliases.keys), path: path)
        return selector(pairs, in: node, path: path, required: true)
    }

    mutating func role(_ node: Node, path: String) -> PerceptionRole? {
        guard let raw = string(node, path: path) else { return nil }
        guard let role = PerceptionRole(rawValue: raw) else {
            let names = PerceptionRole.allCases.map(\.rawValue)
            fail(node, path, .invalidValue, "Unknown role \"\(raw)\"\(hint(raw, names)).")
            return nil
        }
        return role
    }

    // MARK: Values

    mutating func application(_ node: Node, path: String) -> String? {
        guard let identifier = string(node, path: path) else { return nil }
        return runtimeCheck(node, path: path) { try ApplicationTarget(identifier: identifier) }.map { _ in identifier }
    }

    mutating func url(_ node: Node, path: String) -> ScenarioText? {
        guard let text = interpolated(node, path: path, allowEmpty: false) else { return nil }
        if text.variables.isEmpty {
            guard let url = URL(string: text.description), url.scheme != nil else {
                fail(node, path, .invalidValue, "\"\(text)\" is not a URL with a scheme.")
                return nil
            }
        }
        return text
    }

    mutating func key(_ node: Node, path: String) -> InputKey? {
        guard let raw = string(node, path: path) else { return nil }
        guard let key = InputKey(rawValue: raw) else {
            let names = InputKey.allCases.map(\.rawValue)
            fail(node, path, .invalidValue, "Unknown key \"\(raw)\"\(hint(raw, names)); use \(names.joined(separator: ", ")).")
            return nil
        }
        return key
    }

    mutating func direction(_ node: Node, path: String) -> ScrollDirection? {
        guard let raw = string(node, path: path) else { return nil }
        guard let direction = ScrollDirection(rawValue: raw) else {
            let names = ScrollDirection.allCases.map(\.rawValue)
            fail(node, path, .invalidValue, "Unknown direction \"\(raw)\"; use \(names.joined(separator: ", ")).")
            return nil
        }
        return direction
    }

    /// `[x, y]` or `{ x: , y: }`, normalized 0…1.
    mutating func point(_ node: Node, path: String) -> NormalizedPoint? {
        var coordinates: [Node] = []
        if let sequence = node.sequence {
            coordinates = Array(sequence)
        } else if node.mapping != nil, let pairs = mapping(node, path: path, what: "A point") {
            rejectUnknown(pairs, allowed: ["x", "y"], path: path)
            let fields = first(pairs)
            coordinates = ["x", "y"].compactMap { fields[$0]?.value }
        }
        guard coordinates.count == 2 else {
            fail(node, path, .invalidValue, "A point is [x, y] or { x:, y: } with values in 0…1.")
            return nil
        }
        guard let x = number(coordinates[0], path: "\(path).x"), let y = number(coordinates[1], path: "\(path).y") else {
            return nil
        }
        return runtimeCheck(node, path: path) { try NormalizedPoint(x: x, y: y) }
    }

    mutating func inputDuration(_ node: Node, path: String) -> InputDuration? {
        milliseconds(node, path: path).flatMap { value in
            runtimeCheck(node, path: path) { try InputDuration(milliseconds: value) }
        }
    }

    /// `500ms` or `15s`.
    mutating func milliseconds(_ node: Node, path: String) -> UInt64? {
        guard let raw = string(node, path: path) else { return nil }
        let parsed: UInt64? = if raw.hasSuffix("ms") {
            UInt64(raw.dropLast(2))
        } else if raw.hasSuffix("s") {
            UInt64(raw.dropLast()).flatMap { $0.multipliedReportingOverflow(by: 1000).overflow ? nil : $0 * 1000 }
        } else {
            nil
        }
        guard let parsed, raw.first?.isNumber == true else {
            fail(node, path, .invalidValue, "Expected a duration such as 500ms or 15s, found \"\(raw)\".")
            return nil
        }
        return parsed
    }

    mutating func integer(_ node: Node, path: String) -> Int? {
        guard let raw = string(node, path: path) else { return nil }
        guard let value = Int(raw) else {
            fail(node, path, .invalidValue, "Expected an integer, found \"\(raw)\".")
            return nil
        }
        return value
    }

    mutating func number(_ node: Node, path: String) -> Double? {
        guard let raw = string(node, path: path) else { return nil }
        guard let value = Double(raw), value.isFinite else {
            fail(node, path, .invalidValue, "Expected a number, found \"\(raw)\".")
            return nil
        }
        return value
    }

    /// Only `true` and `false`: `yes`, `on`, `1` are refused instead of guessed.
    mutating func bool(_ node: Node, path: String) -> Bool? {
        switch node.scalar?.string {
        case "true": return true
        case "false": return false
        default:
            fail(node, path, .invalidValue, "Expected true or false.")
            return nil
        }
    }

    /// Raw scalar text, never YAML 1.1 type resolution: `no`, `on`, `1.0` stay text.
    mutating func string(_ node: Node, path: String) -> String? {
        rawString(node, path: path, allowEmpty: false)
    }

    mutating func rawString(_ node: Node, path: String, allowEmpty: Bool) -> String? {
        guard let scalar = node.scalar else {
            fail(node, path, .invalidValue, "Expected text, found a \(node.mapping != nil ? "mapping" : "list").")
            return nil
        }
        guard allowEmpty || !scalar.string.isEmpty else {
            fail(node, path, .invalidValue, "Must not be empty.")
            return nil
        }
        return scalar.string
    }

    /// Text that may name declared variables.
    mutating func interpolated(_ node: Node, path: String, allowEmpty: Bool) -> ScenarioText? {
        guard let raw = rawString(node, path: path, allowEmpty: allowEmpty) else { return nil }
        let text = ScenarioText(parsing: raw)
        for name in malformedVariables(in: raw) {
            fail(node, path, .invalidValue, "\"${\(name)}\" is not a variable name; variables are UPPER_SNAKE_CASE.")
        }
        for name in text.variables where !declared.contains(name) {
            fail(node, path, .undeclaredVariable, "Variable ${\(name)} is not declared in `env`.")
        }
        return text
    }

    func malformedVariables(in raw: String) -> [String] {
        var names: [String] = []
        var rest = raw[...]
        while let open = rest.range(of: "${") {
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else { break }
            let name = String(rest[open.upperBound ..< close])
            if !ScenarioText.isVariableName(name) { names.append(name) }
            rest = rest[rest.index(after: close)...]
        }
        return names
    }

    // MARK: Structure

    mutating func mapping(_ node: Node, path: String, what: String) -> [KeyedNode]? {
        guard let mapping = node.mapping else {
            fail(node, path, .invalidValue, "\(what) is a mapping.")
            return nil
        }
        var pairs: [KeyedNode] = []
        for (key, value) in mapping {
            guard let name = key.scalar?.string else {
                fail(key, path, .invalidValue, "Keys are text.")
                continue
            }
            pairs.append(KeyedNode(key: name, keyNode: key, value: value))
        }
        return pairs
    }

    func first(_ pairs: [KeyedNode]) -> [String: KeyedNode] {
        Dictionary(pairs.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    mutating func rejectUnknown(_ pairs: [KeyedNode], allowed: [String], path: String) {
        for pair in pairs where !allowed.contains(pair.key) {
            let at = path.isEmpty ? pair.key : "\(path).\(pair.key)"
            fail(pair.keyNode, at, .unknownKey, "Unknown key \"\(pair.key)\"\(hint(pair.key, allowed)).")
        }
    }

    mutating func required(_ pair: KeyedNode?, in parent: Node, key: String, path: String) -> KeyedNode? {
        if pair == nil {
            fail(parent, path.isEmpty ? key : "\(path).\(key)", .missingKey, "Missing required key \"\(key)\".")
        }
        return pair
    }

    func isNull(_ node: Node) -> Bool {
        guard let scalar = node.scalar, scalar.style == .plain else { return false }
        return ["", "~", "null"].contains(scalar.string)
    }

    // MARK: Diagnostics

    /// Runs a runtime constructor; its refusal becomes a diagnostic at `node`.
    mutating func runtimeCheck<T>(_ node: Node, path: String, _ body: () throws -> T) -> T? {
        do {
            return try body()
        } catch let error as TrailError {
            fail(node, path, .invalidValue, error.message)
        } catch {
            fail(node, path, .invalidValue, "\(error)")
        }
        return nil
    }

    func position(of node: Node) -> ScenarioSourcePosition? {
        node.mark.map { ScenarioSourcePosition(line: $0.line, column: $0.column) }
    }

    mutating func fail(_ node: Node, _ path: String, _ code: ScenarioDiagnostic.Code, _ message: String) {
        let position = position(of: node) ?? .init(line: 1, column: 1)
        diagnostics.append(.init(position: position, path: path, code: code, message: message))
    }
}

/// `(did you mean "label"?)` for a key within two edits of an allowed one.
func hint(_ key: String, _ allowed: [String]) -> String {
    guard let match = closest(key, allowed) else { return "" }
    return " (did you mean \"\(match)\"?)"
}

func closest(_ key: String, _ candidates: [String]) -> String? {
    let source = Array(key.lowercased())
    var best: (String, Int)?
    for candidate in candidates {
        let target = Array(candidate.lowercased())
        var previous = Array(0 ... target.count)
        for (i, a) in source.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: target.count)
            for (j, b) in target.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (a == b ? 0 : 1))
            }
            previous = current
        }
        let distance = previous[target.count]
        if distance <= 2, distance < (best?.1 ?? .max) { best = (candidate, distance) }
    }
    return best?.0
}
