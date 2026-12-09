import Foundation
import TrailRuntime
import Yams

/// Prints a Scenario in its one canonical YAML form: envelope in a fixed order, the verb first in
/// each step, the short form whenever the value fits it, selectors as flow mappings. The recorder
/// and the agent print through here, so the same Scenario always diffs to nothing.
public enum ScenarioWriter {
    public static func yaml(_ scenario: Scenario) throws -> String {
        try Yams.serialize(node: node(scenario), width: -1, allowUnicode: true)
    }

    static func node(_ scenario: Scenario) -> Node {
        var pairs: [(Node, Node)] = [(key("name"), text(scenario.name))]
        if let description = scenario.description { pairs.append((key("description"), text(description))) }
        pairs.append((key("app"), text(scenario.app)))
        if let platform = scenario.platform { pairs.append((key("platform"), text(platform.rawValue))) }
        if !scenario.env.isEmpty {
            pairs.append((key("env"), block(scenario.env.map { (key($0.name), variable($0)) })))
        }
        pairs.append((key("steps"), .sequence(.init(scenario.steps.map(step), Tag(.seq), .block))))
        return block(pairs)
    }

    static func variable(_ variable: ScenarioEnvVariable) -> Node {
        var pairs: [(Node, Node)] = []
        if let value = variable.defaultValue { pairs.append((key("default"), text(value))) }
        if variable.required { pairs.append((key("required"), plain("true"))) }
        if variable.secret { pairs.append((key("secret"), plain("true"))) }
        return flow(pairs)
    }

    static func step(_ step: ScenarioStep) -> Node {
        let verb = step.action.verb.rawValue
        let value = arguments(step.action)
        let modifiers: [(Node, Node)] = [
            step.id.map { (key("id"), text($0)) },
            step.title.map { (key("title"), text($0)) },
            step.timeout.map { (key("timeout"), plain($0.description)) },
        ].compactMap(\.self)
        if value == nil, modifiers.isEmpty {
            return plain(verb)
        }
        return block([(key(verb), value ?? flow([]))] + modifiers)
    }

    /// `nil`: the verb stands alone.
    static func arguments(_ action: ScenarioAction) -> Node? {
        switch action {
        case let .launch(app, clearState, relaunch):
            if !clearState, !relaunch { return app.map(text) }
            var pairs: [(Node, Node)] = []
            if let app { pairs.append((key("app"), text(app))) }
            if clearState { pairs.append((key("clearState"), plain("true"))) }
            if relaunch { pairs.append((key("relaunch"), plain("true"))) }
            return flow(pairs)
        case let .terminate(app), let .clearData(app):
            return app.map(text)
        case let .openUrl(url):
            return text(url.description)
        case let .tap(query), let .doubleTap(query), let .clear(query), let .assertVisible(query),
             let .assertNotVisible(query):
            return selector(query)
        case let .longPress(query, duration):
            guard let duration else { return selector(query) }
            return flow(selectorPairs(query) + [(key("duration"), plain(durationText(duration)))])
        case let .fill(query, text: value), let .assertText(query, text: value):
            return flow(selectorPairs(query) + [(key("text"), text(value.description))])
        case let .type(query, text: value):
            guard let query else { return text(value.description) }
            return flow(selectorPairs(query) + [(key("text"), text(value.description))])
        case let .pressKey(key):
            return plain(key.rawValue)
        case .back, .home:
            return nil
        case let .swipe(from, to, duration):
            var pairs = [(key("from"), point(from)), (key("to"), point(to))]
            if let duration { pairs.append((key("duration"), plain(durationText(duration)))) }
            return flow(pairs)
        case let .scroll(until, direction, within, maxSwipes):
            guard until != nil || within != nil || maxSwipes != nil else {
                return direction == .auto ? nil : plain(direction.rawValue)
            }
            var pairs: [(Node, Node)] = []
            if let until { pairs += selectorPairs(until.query) + waitPairs(until, defaultUntil: .appears) }
            if direction != .auto { pairs.append((key("direction"), plain(direction.rawValue))) }
            if let within { pairs.append((key("within"), selector(within))) }
            if let maxSwipes { pairs.append((key("maxSwipes"), plain(String(maxSwipes)))) }
            return flow(pairs)
        case let .waitFor(wait):
            if wait.until == .appears, wait.query.isShortForm, let value = wait.query.value {
                return text(value.description)
            }
            return flow(selectorPairs(wait.query) + waitPairs(wait, defaultUntil: .appears))
        }
    }

    static func waitPairs(_ wait: ScenarioWait, defaultUntil: ElementWaitUntil) -> [(Node, Node)] {
        var pairs: [(Node, Node)] = []
        if wait.until != defaultUntil { pairs.append((key("until"), plain(wait.until.rawValue))) }
        if let value = wait.text { pairs.append((key("text"), text(value.description))) }
        return pairs
    }

    static func selector(_ query: ScenarioQuery) -> Node {
        if query.isShortForm, let value = query.value { return text(value.description) }
        return flow(selectorPairs(query))
    }

    static func selectorPairs(_ query: ScenarioQuery) -> [(Node, Node)] {
        [
            query.value.map { (key("value"), text($0.description)) },
            query.label.map { (key("label"), text($0.description)) },
            query.id.map { (key("id"), text($0.description)) },
            query.role.map { (key("role"), plain($0.rawValue)) },
            query.index.map { (key("index"), plain(String($0))) },
        ].compactMap(\.self)
    }

    static func point(_ point: NormalizedPoint) -> Node {
        .sequence(.init([plain(number(point.x)), plain(number(point.y))], Tag(.seq), .flow))
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.1f", value) : String(value)
    }

    static func durationText(_ duration: InputDuration) -> String {
        duration.milliseconds % 1000 == 0 ? "\(duration.milliseconds / 1000)s" : "\(duration.milliseconds)ms"
    }

    // MARK: Nodes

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
        return Double(value) != nil || value.range(of: #"^[-+]?(0x|0o|\.)"#, options: .regularExpression) != nil
    }

    static func block(_ pairs: [(Node, Node)]) -> Node {
        .mapping(.init(pairs, Tag(.map), .block))
    }

    static func flow(_ pairs: [(Node, Node)]) -> Node {
        .mapping(.init(pairs, Tag(.map), .flow))
    }
}
