import Foundation
import SwiftUI
import TrailClient
import TrailToolCalls

/// A Scenario step in the person's language: one sentence for what it does, and the arguments the
/// sentence leaves out as label and value. Text of the app on screen is quoted; an identifier, a
/// variable or anything without words of its own shows as the file has it, in monospaced type.
/// The keys live in each app's catalog; `ScenarioStepWordingTests` fails when a tool or an argument
/// has neither words nor a place in `rawArguments`.
public struct ScenarioStepWording {
    public struct Parameter: Identifiable {
        public let id: String
        public let label: Text
        public let value: Text
        /// The value as the file writes it, when it holds a `${NAME}`: the window shows each variable
        /// as itself, never as its value. `value` says the same in words.
        public var template: String? = nil
    }

    public let sentence: Text
    public let parameters: [Parameter]

    public init(tool: String, arguments: [String: ToolCallValue]) {
        var reader = Reader(rest: arguments)
        sentence = reader.sentence(tool: tool)
        parameters = reader.parameters()
    }

    public init(_ call: TrailScenarioStepCall) {
        self.init(tool: call.tool, arguments: call.arguments)
    }

    /// A Run an older daemon kept has no arguments: its English summary stands.
    public init(_ step: TrailScenarioRun.Step) {
        if let arguments = step.arguments {
            self.init(tool: step.tool, arguments: arguments)
        } else {
            self.init(sentence: Text(verbatim: step.summary), parameters: [])
        }
    }

    private init(sentence: Text, parameters: [Parameter]) {
        self.sentence = sentence
        self.parameters = parameters
    }

    // MARK: Coverage

    /// The tools with a sentence. Any other shows its name and every argument.
    static let tools: Set<String> = [
        "tap", "double_tap", "long_press", "swipe", "type_text", "fill", "clear_text", "press_key", "press_button",
        "go_back", "go_home", "scroll", "wait_for_element", "wait_for_settled", "assert_element", "launch_app",
        "open_url", "terminate_app", "erase_app",
    ]

    /// The words of each argument, in the order they show.
    static let labels: [(argument: String, label: LocalizedStringResource)] = [
        ("text", "scenario.argument.text"),
        ("url", "scenario.argument.url"),
        ("role", "scenario.argument.role"),
        ("label", "scenario.argument.label"),
        ("value", "scenario.argument.value"),
        ("accessibilityIdentifier", "scenario.argument.identifier"),
        ("index", "scenario.argument.index"),
        ("query", "scenario.argument.element"),
        ("point", "scenario.argument.point"),
        ("from", "scenario.argument.from"),
        ("to", "scenario.argument.to"),
        ("direction", "scenario.argument.direction"),
        ("until", "scenario.argument.until"),
        ("within", "scenario.argument.within"),
        ("key", "scenario.argument.key"),
        ("modifiers", "scenario.argument.modifiers"),
        ("button", "scenario.argument.button"),
        ("fingers", "scenario.argument.fingers"),
        ("durationMilliseconds", "scenario.argument.duration"),
        ("holdMilliseconds", "scenario.argument.duration"),
        ("maxSwipes", "scenario.argument.max_swipes"),
        ("scrollIntoView", "scenario.argument.scroll_into_view"),
        ("applicationId", "scenario.argument.app"),
        ("application", "scenario.argument.app"),
        ("operation", "scenario.argument.operation"),
        ("relaunch", "scenario.argument.relaunch"),
        ("arguments", "scenario.argument.launch_arguments"),
        ("timeout", "scenario.argument.timeout"),
        ("timeoutMilliseconds", "scenario.argument.timeout"),
        ("timeoutMs", "scenario.argument.timeout"),
    ]

    /// Arguments for tuning how Trail reads the screen: rare in a file, and their names are what the
    /// documentation explains, so they show as written.
    static let rawArguments: Set<String> = [
        "bestEffort", "completion", "expectScreenReader", "pollIntervalMilliseconds", "quietWindowMilliseconds",
        "signal", "visualDifferenceThresholdPermille",
    ]

    // MARK: Reading

    private struct Reader {
        /// What nothing has said yet.
        var rest: [String: ToolCallValue]

        // MARK: Sentences

        mutating func sentence(tool: String) -> Text {
            switch tool {
            case "tap":
                if let target = target() { return Text("scenario.action.tap \(target)") }
                return Text("scenario.action.tap_point")
            case "double_tap":
                if let target = target() { return Text("scenario.action.double_tap \(target)") }
                return Text("scenario.action.double_tap_point")
            case "long_press":
                if let target = target() { return Text("scenario.action.long_press \(target)") }
                return Text("scenario.action.long_press_point")
            case "swipe": return swipe()
            case "type_text":
                if let target = target() { return Text("scenario.action.type_in \(target)") }
                if let text = plainText() { return Text("scenario.action.type \(text)") }
                return Text("scenario.action.type_focused")
            case "fill":
                return Text("scenario.action.fill \(target() ?? Self.raw("query"))")
            case "clear_text":
                return Text("scenario.action.clear \(target() ?? Self.raw("query"))")
            case "press_key":
                return Text("scenario.action.press_key \(take("key").map(Self.key) ?? Self.raw("key"))")
            case "press_button":
                return Text("scenario.action.press_button \(take("button").map(Self.button) ?? Self.raw("button"))")
            case "go_back": return Text("scenario.action.back")
            case "go_home": return Text("scenario.action.home")
            case "scroll": return scroll()
            case "wait_for_settled": return Text("scenario.action.wait_settled")
            case "wait_for_element": return waitForElement()
            case "assert_element": return assertElement()
            case "launch_app", "terminate_app", "erase_app": return application(tool)
            case "open_url": return Text("scenario.action.open_url")
            default: return Text(verbatim: tool).monospaced()
            }
        }

        private mutating func swipe() -> Text {
            guard let from = Self.point(rest["from"]), let to = Self.point(rest["to"]) else {
                return Text("scenario.action.swipe")
            }
            let (x, y) = (to.x - from.x, to.y - from.y)
            if abs(y) >= abs(x) {
                return y < 0 ? Text("scenario.action.swipe_up") : Text("scenario.action.swipe_down")
            }
            return x < 0 ? Text("scenario.action.swipe_left") : Text("scenario.action.swipe_right")
        }

        private mutating func scroll() -> Text {
            var target: Text?
            if case let .object(until)? = rest["until"] {
                var inner = Reader(rest: until)
                target = inner.target()
                // Scrolling ends when the element can be used, unless the step asks for its text.
                if inner.rest["until"] == .string("actionable") { inner.rest["until"] = nil }
                rest["until"] = nil
                for (key, value) in inner.rest where rest[key] == nil { rest[key] = value }
            }
            let direction = rest["direction"]
            switch direction {
            case .string("up")?, .string("down")?, .string("left")?, .string("right")?, .string("auto")?:
                rest["direction"] = nil
            default: break
            }
            switch (direction, target) {
            case let (.string("up")?, target?): return Text("scenario.action.scroll_up_to \(target)")
            case let (.string("down")?, target?): return Text("scenario.action.scroll_down_to \(target)")
            case let (.string("left")?, target?): return Text("scenario.action.scroll_left_to \(target)")
            case let (.string("right")?, target?): return Text("scenario.action.scroll_right_to \(target)")
            case let (_, target?): return Text("scenario.action.scroll_to \(target)")
            case (.string("up")?, nil): return Text("scenario.action.scroll_up")
            case (.string("left")?, nil): return Text("scenario.action.scroll_left")
            case (.string("right")?, nil): return Text("scenario.action.scroll_right")
            case (.string("down")?, nil): return Text("scenario.action.scroll_down")
            case (_, nil): return Text("scenario.action.scroll")
            }
        }

        private mutating func waitForElement() -> Text {
            let target = target() ?? Self.raw("query")
            switch take("until") {
            case .string("disappears")?: return Text("scenario.action.wait_disappears \(target)")
            case .string("actionable")?: return Text("scenario.action.wait_actionable \(target)")
            case .string("hasText")?:
                return Text("scenario.action.wait_text \(target) \(take("text").map(Self.quoted) ?? Self.raw("text"))")
            case .string("appears")?, nil: return Text("scenario.action.wait_appears \(target)")
            case let other?:
                rest["until"] = other
                return Text("scenario.action.wait_appears \(target)")
            }
        }

        private mutating func assertElement() -> Text {
            let target = target() ?? Self.raw("query")
            switch take("until") {
            case .string("disappears")?: return Text("scenario.action.check_absent \(target)")
            case .string("actionable")?: return Text("scenario.action.check_actionable \(target)")
            case .string("hasText")?:
                return Text("scenario.action.check_text \(target) \(take("text").map(Self.quoted) ?? Self.raw("text"))")
            case .string("appears")?, nil: return Text("scenario.action.check_present \(target)")
            case let other?:
                rest["until"] = other
                return Text("scenario.action.check_present \(target)")
            }
        }

        /// Without an app the step acts on the Scenario's own, which the window already names.
        private mutating func application(_ tool: String) -> Text {
            let app = take("applicationId").map { Self.raw(Self.written($0)) }
            let operation = take("operation")
            switch (tool, operation) {
            case ("launch_app", .string("activate")?):
                return app.map { Text("scenario.action.activate_app \($0)") } ?? Text("scenario.action.activate")
            case ("launch_app", .string("launch")?), ("launch_app", nil):
                return app.map { Text("scenario.action.launch_app \($0)") } ?? Text("scenario.action.launch")
            case ("terminate_app", nil):
                return app.map { Text("scenario.action.quit_app \($0)") } ?? Text("scenario.action.quit")
            case ("erase_app", .string("uninstall")?):
                return app.map { Text("scenario.action.uninstall_app \($0)") } ?? Text("scenario.action.uninstall")
            case ("erase_app", .string("reset")?):
                return app.map { Text("scenario.action.reset_app \($0)") } ?? Text("scenario.action.reset")
            case ("erase_app", .string("clear_data")?):
                return app.map { Text("scenario.action.clear_data_app \($0)") } ?? Text("scenario.action.clear_data")
            default:
                rest["operation"] = operation
                if let app { return Text("\(Text(verbatim: tool).monospaced()) \(app)") }
                return Text(verbatim: tool).monospaced()
            }
        }

        // MARK: Parts

        private mutating func take(_ argument: String) -> ToolCallValue? {
            rest.removeValue(forKey: argument)
        }

        /// Text short enough to say in the sentence; a variable is told as a parameter.
        private mutating func plainText() -> Text? {
            guard case let .string(text)? = rest["text"], !text.contains("${") else { return nil }
            rest["text"] = nil
            return Self.quoted(.string(text))
        }

        /// The element by what a person sees of it; what else the query asks for stays in `rest`.
        mutating func target() -> Text? {
            switch take("query") {
            case let .string(text)?: return Self.spoken(.string(text))
            case var .object(query)?:
                var name: Text?
                if let text = query.removeValue(forKey: "label") ?? query.removeValue(forKey: "value") {
                    name = Self.spoken(text)
                } else if let identifier = query.removeValue(forKey: "accessibilityIdentifier") {
                    // A lone `${NAME}` is the variable, by its name, as in `spoken`.
                    name = Self.variable(identifier).map(Self.variableName) ?? Self.raw(Self.written(identifier))
                } else if let role = query.removeValue(forKey: "role") {
                    name = Self.role(role)
                }
                if let current = name, case let .integer(index)? = query["index"] {
                    query["index"] = nil
                    name = Text("scenario.target.ordinal \(Self.ordinal(index + 1)) \(current)")
                }
                for (key, value) in query where rest[key] == nil { rest[key] = value }
                return name
            case let other?:
                rest["query"] = other
                return nil
            case nil: return nil
            }
        }

        // MARK: Parameters

        mutating func parameters() -> [Parameter] {
            var result: [Parameter] = []
            for (argument, label) in ScenarioStepWording.labels {
                guard let value = rest.removeValue(forKey: argument), !Self.isDefault(value, of: argument) else { continue }
                result.append(Parameter(id: argument, label: Text(label), value: Self.value(value, of: argument), template: Self.template(value)))
            }
            for (argument, value) in rest.sorted(by: { $0.key < $1.key }) {
                result.append(Parameter(id: argument, label: Self.raw(argument), value: Self.raw(Self.written(value)), template: Self.template(value)))
            }
            return result
        }

        /// Written, but saying nothing: the app in front is where every action goes.
        private static func isDefault(_ value: ToolCallValue, of argument: String) -> Bool {
            switch (argument, value) {
            case ("application", .object(["kind": .string("foreground")])), ("fingers", .integer(1)),
                 ("relaunch", .bool(false)), ("scrollIntoView", .bool(false)):
                true
            default: false
            }
        }

        private static func value(_ value: ToolCallValue, of argument: String) -> Text {
            switch argument {
            case "text", "label", "value": return quoted(value)
            case "role": return role(value)
            case "key": return key(value)
            case "button": return button(value)
            case "url", "applicationId", "accessibilityIdentifier": return raw(written(value))
            case "application":
                if case let .object(target) = value, let identifier = target["identifier"] ?? target["applicationId"] {
                    return raw(written(identifier))
                }
                return raw(written(value))
            case "query", "within":
                var reader = Reader(rest: ["query": value])
                guard let target = reader.target() else { return raw(written(value)) }
                return target
            case "point", "from", "to":
                guard let point = point(value) else { return raw(written(value)) }
                let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0 ... 1))
                return Text("scenario.value.point \(point.x.formatted(percent)) \(point.y.formatted(percent))")
            case "durationMilliseconds", "holdMilliseconds":
                guard let duration = duration(value) else { return raw(written(value)) }
                return Text(verbatim: duration)
            case "timeout", "timeoutMilliseconds", "timeoutMs":
                guard let duration = duration(value) else { return raw(written(value)) }
                return Text("scenario.value.up_to \(duration)")
            case "relaunch", "scrollIntoView":
                guard case let .bool(on) = value else { return raw(written(value)) }
                return on ? Text("scenario.value.yes") : Text("scenario.value.no")
            case "modifiers":
                guard case let .array(modifiers) = value else { return raw(written(value)) }
                return raw(modifiers.map(modifier).joined(separator: " "))
            case "arguments":
                guard case let .array(list) = value else { return raw(written(value)) }
                return raw(list.map(written).joined(separator: " "))
            default:
                return raw(written(value))
            }
        }

        // MARK: Values

        static func raw(_ text: String) -> Text { Text(verbatim: text).monospaced() }

        /// A variable in a sentence: its name, drawn as a chip by `ScenarioVariableChips`, so it never
        /// reads as an identifier written in the file.
        static func variableName(_ name: String) -> Text {
            Text(verbatim: name).fontWeight(.medium).customAttribute(ScenarioVariableMark())
        }

        /// Text of the app: in quotes; a lone `${NAME}` is the variable's value, which never shows.
        static func quoted(_ value: ToolCallValue) -> Text {
            if let name = variable(value) { return Text("scenario.value.variable \(raw(name))") }
            return Text("scenario.value.quoted \(written(value))")
        }

        /// The same inside a sentence, where a variable is only its name.
        static func spoken(_ value: ToolCallValue) -> Text {
            variable(value).map(variableName) ?? quoted(value)
        }

        /// A text value that names a variable, as written.
        static func template(_ value: ToolCallValue) -> String? {
            guard case let .string(text) = value, text.contains(ScenarioVariableText.pattern) else { return nil }
            return text
        }

        private static func variable(_ value: ToolCallValue) -> String? {
            written(value).wholeMatch(of: ScenarioVariableText.pattern).map { String($0.1) }
        }

        /// A value as a person writes it in the file, on one line.
        static func written(_ value: ToolCallValue) -> String {
            switch value {
            case .null: "null"
            case let .bool(value): String(value)
            case let .integer(value): String(value)
            case let .number(value): String(value)
            case let .string(value): value
            case let .array(values): "[" + values.map(written).joined(separator: ", ") + "]"
            case let .object(values):
                "{ " + values.sorted { $0.key < $1.key }.map { "\($0.key): \(written($0.value))" }.joined(separator: ", ") + " }"
            }
        }

        static func point(_ value: ToolCallValue?) -> (x: Double, y: Double)? {
            guard case let .object(point)? = value, let x = number(point["x"]), let y = number(point["y"]) else { return nil }
            return (x, y)
        }

        static func number(_ value: ToolCallValue?) -> Double? {
            switch value {
            case let .integer(number)?: Double(number)
            case let .number(number)?: number
            default: nil
            }
        }

        /// `250` (milliseconds), `1500ms` or `10s`, in seconds as the person's region writes them.
        static func duration(_ value: ToolCallValue) -> String? {
            let milliseconds: Double
            switch value {
            case let .integer(number): milliseconds = Double(number)
            case let .number(number): milliseconds = number
            case let .string(text):
                if text.hasSuffix("ms"), let number = Double(text.dropLast(2)) {
                    milliseconds = number
                } else if text.hasSuffix("s"), let number = Double(text.dropLast()) {
                    milliseconds = number * 1000
                } else {
                    return nil
                }
            default: return nil
            }
            return Measurement(value: milliseconds / 1000, unit: UnitDuration.seconds)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0 ... 2))))
        }

        static func ordinal(_ number: Int) -> String {
            let formatter = NumberFormatter()
            formatter.numberStyle = .ordinal
            return formatter.string(from: number as NSNumber) ?? String(number)
        }

        static func role(_ value: ToolCallValue) -> Text {
            switch value {
            case .string("button"): Text("scenario.role.button")
            case .string("text"): Text("scenario.role.text")
            case .string("textField"), .string("textArea"): Text("scenario.role.text_field")
            case .string("secureTextField"): Text("scenario.role.password_field")
            case .string("searchField"): Text("scenario.role.search_field")
            case .string("switch"): Text("scenario.role.switch")
            case .string("slider"): Text("scenario.role.slider")
            case .string("link"): Text("scenario.role.link")
            case .string("image"): Text("scenario.role.image")
            case .string("list"): Text("scenario.role.list")
            case .string("listItem"): Text("scenario.role.list_item")
            case .string("tab"): Text("scenario.role.tab")
            default: raw(written(value))
            }
        }

        static func key(_ value: ToolCallValue) -> Text {
            switch value {
            case .string("return"): Text("scenario.key.return")
            case .string("deleteBackward"): Text("scenario.key.delete")
            case .string("tab"): Text("scenario.key.tab")
            case .string("escape"): Text("scenario.key.escape")
            case .string("space"): Text("scenario.key.space")
            case .string("arrowUp"): Text(verbatim: "↑")
            case .string("arrowDown"): Text(verbatim: "↓")
            case .string("arrowLeft"): Text(verbatim: "←")
            case .string("arrowRight"): Text(verbatim: "→")
            default: raw(written(value))
            }
        }

        static func modifier(_ value: ToolCallValue) -> String {
            switch value {
            case .string("shift"): "⇧"
            case .string("control"): "⌃"
            case .string("option"): "⌥"
            case .string("command"): "⌘"
            default: written(value)
            }
        }

        static func button(_ value: ToolCallValue) -> Text {
            switch value {
            case .string("volumeUp"): Text("scenario.button.volume_up")
            case .string("volumeDown"): Text("scenario.button.volume_down")
            case .string("power"): Text("scenario.button.power")
            case .string("action"): Text("scenario.button.action")
            case .string("cameraControl"): Text("scenario.button.camera_control")
            default: raw(written(value))
            }
        }
    }
}

/// A value of a Scenario that names its variables (`${NAME}`), split into text and names.
public enum ScenarioVariableText {
    public enum Part: Hashable, Sendable {
        case text(String)
        case variable(String)
    }

    public static var pattern: Regex<(Substring, Substring)> { /\$\{([A-Z][A-Z0-9_]*)\}/ }

    public static func parts(_ value: String) -> [Part] {
        var parts: [Part] = []
        var rest = Substring(value)
        while let match = rest.firstMatch(of: pattern) {
            if match.range.lowerBound > rest.startIndex { parts.append(.text(String(rest[..<match.range.lowerBound]))) }
            parts.append(.variable(String(match.1)))
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { parts.append(.text(String(rest))) }
        return parts
    }
}

/// Marks the text of a variable in a step's sentence.
struct ScenarioVariableMark: TextAttribute {}

/// Draws each variable of a step's sentence on a chip, as the step's details show it. Apply it to
/// a view that shows `ScenarioStepWording.sentence`.
public struct ScenarioVariableChips: TextRenderer {
    public init() {}

    public func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        // Every capsule first, then the text: a capsule never covers the words beside it.
        for line in layout {
            for run in line where run[ScenarioVariableMark.self] != nil {
                // Narrower than a space, so it stays between the words around it.
                let bounds = run.typographicBounds.rect.insetBy(dx: -3, dy: -1)
                // The name keeps the color of the text around it: only the capsule is tinted, so it
                // reads on the window and on the pill's glass alike.
                context.fill(Capsule().path(in: bounds), with: .style(.tint.opacity(0.3)))
            }
        }
        for line in layout {
            for run in line { context.draw(run) }
        }
    }
}
