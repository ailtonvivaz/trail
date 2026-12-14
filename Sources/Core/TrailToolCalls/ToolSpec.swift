import Foundation
import TrailAPITypes

/// The defaults a tool applies to an argument left out, the same numbers its single call uses.
package enum ToolCallDefaults {
    package static let longPressMilliseconds = 650
    package static let swipeMilliseconds = 300
    package static let buttonHoldMilliseconds = 100
    package static let synchronizationTimeoutMilliseconds = 10_000
    package static let pollIntervalMilliseconds = 100
    package static let quietWindowMilliseconds = 300
    package static let visualDifferenceThresholdPermille = 20
}

/// One tool a plan can call: its argument keys, how it reads in a line, and how its arguments become
/// the wire request of its own call.
/// The tools a batch or scenario step can call, in the order they are documented.
public enum ToolCallTools {
    public static var names: [String] { ToolSpec.all.map(\.name) }
}

struct ToolSpec: Sendable {
    let name: String
    let keys: Set<String>
    let summary: @Sendable ([String: ToolCallValue]) -> String
    let build: @Sendable (inout StepReader, [String: ToolCallValue]) throws(ToolCallError) -> ToolCall

    static func named(_ name: String) -> ToolSpec? { all.first { $0.name == name } }

    static let all: [ToolSpec] = [
        input("tap", kind: "tap", target: .either, keys: ["fingers"]),
        input("double_tap", kind: "doubleTap", target: .either),
        input("long_press", kind: "longPress", target: .either, keys: ["durationMilliseconds"]),
        input("swipe", kind: "swipe", target: .screen, keys: ["from", "to", "durationMilliseconds", "fingers"]),
        input("type_text", kind: "type", target: .focusedOrElement, keys: ["text"]),
        input("fill", kind: "fill", target: .element, keys: ["text"]),
        input("clear_text", kind: "fill", target: .element),
        input("press_key", kind: "pressKey", target: .screen, keys: ["key", "modifiers"]),
        input("press_button", kind: "pressButton", target: .screen, keys: ["button", "holdMilliseconds"]),
        input("go_back", kind: "back", target: .screen, keys: ["bestEffort"]),
        input("go_home", kind: "home", target: .screen),
        scroll,
        waitForElement,
        waitForSettled,
        assertElement,
        application("launch_app", operations: ["launch", "activate"], keys: ["applicationId", "relaunch", "arguments"]),
        application("open_url", operations: ["open_url"], keys: ["url"]),
        application("terminate_app", operations: ["terminate"], keys: ["applicationId"]),
        application("erase_app", operations: ["uninstall", "reset", "clear_data"], keys: ["applicationId"]),
    ]

    // MARK: Input

    enum Target {
        /// `point` or `query`, exactly one.
        case either
        /// Only the screen (`point`, `from`/`to` or nothing).
        case screen
        /// Only an element (`query`).
        case element
        /// The focused field, or an element with `query`.
        case focusedOrElement
    }

    static let inputKeys: Set<String> = ["completion", "expectScreenReader"]

    static func input(_ name: String, kind: String, target: Target, keys: Set<String> = []) -> ToolSpec {
        var all = keys.union(inputKeys)
        switch target {
        case .either: all.formUnion(["point", "query", "application", "scrollIntoView"])
        case .element, .focusedOrElement: all.formUnion(["query", "application", "scrollIntoView"])
        case .screen: break
        }
        return ToolSpec(
            name: name,
            keys: all,
            summary: { arguments in
                [name, describeTarget(arguments)].compactMap(\.self).joined(separator: " ")
            },
            build: { reader, arguments throws(ToolCallError) in
                try buildInput(&reader, arguments, name: name, kind: kind, target: target)
            }
        )
    }

    static func buildInput(
        _ reader: inout StepReader,
        _ arguments: [String: ToolCallValue],
        name: String,
        kind: String,
        target: Target
    ) throws(ToolCallError) -> ToolCall {
        let query = try reader.query(arguments["query"], field: "query")
        let elementScope: Bool
        switch target {
        case .either:
            guard (arguments["point"] != nil) != (query != nil) else {
                throw reader.error(field: nil, "\(name) takes either point or query.")
            }
            elementScope = query != nil
        case .screen:
            elementScope = false
        case .element:
            guard query != nil else { throw reader.error(field: "query", "Missing argument query.") }
            elementScope = true
        case .focusedOrElement:
            elementScope = query != nil
        }
        if !elementScope {
            for key in ["application", "scrollIntoView"] where arguments[key] != nil {
                throw reader.error(field: key, "\(key) goes with query.")
            }
        }
        var action: [String: ToolCallValue] = [
            "scope": .string(elementScope ? "element" : "physical"),
            "kind": .string(kind),
        ]
        if elementScope {
            action["query"] = query
            action["application"] = arguments["application"] ?? .object(["kind": .string("foreground")])
        }
        for key in ["point", "from", "to", "text", "key", "modifiers", "button", "fingers"] {
            if let value = arguments[key] { action[key] = value }
        }
        if case .integer(1)? = action["fingers"] { action["fingers"] = nil }
        switch name {
        case "long_press":
            action["durationMilliseconds"] = arguments["durationMilliseconds"] ?? .integer(ToolCallDefaults.longPressMilliseconds)
        case "swipe":
            action["durationMilliseconds"] = arguments["durationMilliseconds"] ?? .integer(ToolCallDefaults.swipeMilliseconds)
        case "press_button":
            action["holdMilliseconds"] = arguments["holdMilliseconds"] ?? .integer(ToolCallDefaults.buttonHoldMilliseconds)
        case "go_back":
            action["bestEffort"] = arguments["bestEffort"] ?? .bool(false)
        case "fill":
            action["text"] = arguments["text"] ?? .string("")
        case "clear_text":
            action["text"] = .string("")
        default:
            break
        }
        let wireAction = try reader.wire(Components.Schemas.InputAction.self, .object(action), field: nil)
        let completion = try arguments["completion"].map { value throws(ToolCallError) in
            try reader.wire(Components.Schemas.InputCompletionPolicy.self, policy(value, mode: nil), field: "completion")
        }
        let expectation = try arguments["expectScreenReader"].map { value throws(ToolCallError) in
            try reader.wire(Components.Schemas.ScreenReaderExpectation.self, value, field: "expectScreenReader")
        }
        return .input(ToolCallInput(
            action: wireAction,
            completion: completion,
            scrollIntoView: try reader.bool(arguments["scrollIntoView"], field: "scrollIntoView") ?? false,
            expectScreenReader: expectation,
            targetsElement: elementScope
        ))
    }

    /// A completion or wait policy object with the knobs it leaves out filled, as the single call does.
    static func policy(_ value: ToolCallValue, mode: String?) -> ToolCallValue {
        guard case var .object(object) = value else { return value }
        if let mode { object["mode"] = .string(mode) }
        object["signal"] = object["signal"] ?? .string("semantic")
        object["timeoutMilliseconds"] = object["timeoutMilliseconds"] ?? .integer(ToolCallDefaults.synchronizationTimeoutMilliseconds)
        // Left-out knobs never exceed a short timeout the step gave.
        var timeout = Int.max
        if case let .integer(value)? = object["timeoutMilliseconds"] { timeout = value }
        object["pollIntervalMilliseconds"] = object["pollIntervalMilliseconds"]
            ?? .integer(min(ToolCallDefaults.pollIntervalMilliseconds, timeout))
        object["quietWindowMilliseconds"] = object["quietWindowMilliseconds"]
            ?? .integer(min(ToolCallDefaults.quietWindowMilliseconds, timeout))
        object["visualDifferenceThresholdPermille"] = object["visualDifferenceThresholdPermille"]
            ?? .integer(ToolCallDefaults.visualDifferenceThresholdPermille)
        return .object(object)
    }

    // MARK: Waits

    static let waitPolicyKeys: Set<String> = [
        "signal", "timeoutMilliseconds", "pollIntervalMilliseconds", "quietWindowMilliseconds",
        "visualDifferenceThresholdPermille",
    ]

    static let waitForSettled = ToolSpec(
        name: "wait_for_settled",
        keys: waitPolicyKeys.union(["applicationId"]),
        summary: { _ in "wait_for_settled" },
        build: { reader, arguments throws(ToolCallError) in
            var knobs: [String: ToolCallValue] = [:]
            for key in waitPolicyKeys { knobs[key] = arguments[key] }
            knobs["timeoutMilliseconds"] = knobs["timeoutMilliseconds"] ?? reader.stepTimeout.map(ToolCallValue.integer)
            let applicationID = try reader.text(arguments["applicationId"], field: "applicationId")
            if let applicationID { knobs["applicationId"] = .string(applicationID) }
            return .wait(ToolCallWait(
                applicationID: applicationID,
                policy: try reader.wire(
                    Components.Schemas.InputCompletionPolicy.self,
                    policy(.object(knobs), mode: "settled"),
                    field: nil
                ),
                element: nil
            ))
        }
    )

    static let elementWaitKeys: Set<String> = ["applicationId", "query", "until", "text", "timeoutMilliseconds", "pollIntervalMilliseconds"]

    static func condition(_ reader: inout StepReader, _ arguments: [String: ToolCallValue]) throws(ToolCallError) -> Components.Schemas.ElementWaitCondition {
        guard let query = try reader.query(arguments["query"], field: "query") else {
            throw reader.error(field: "query", "Missing argument query.")
        }
        var condition: [String: ToolCallValue] = ["query": query]
        condition["until"] = arguments["until"]
        condition["text"] = arguments["text"]
        return try reader.wire(Components.Schemas.ElementWaitCondition.self, .object(condition), field: nil)
    }

    static let waitForElement = ToolSpec(
        name: "wait_for_element",
        keys: elementWaitKeys,
        summary: { arguments in
            ["wait_for_element", describeTarget(arguments), describe(arguments["until"])].compactMap(\.self).joined(separator: " ")
        },
        build: { reader, arguments throws(ToolCallError) in
            let element = try condition(&reader, arguments)
            var knobs: [String: ToolCallValue] = [:]
            knobs["timeoutMilliseconds"] = arguments["timeoutMilliseconds"] ?? reader.stepTimeout.map(ToolCallValue.integer)
            knobs["pollIntervalMilliseconds"] = arguments["pollIntervalMilliseconds"]
            let applicationID = try reader.text(arguments["applicationId"], field: "applicationId")
            if let applicationID { knobs["applicationId"] = .string(applicationID) }
            return .wait(ToolCallWait(
                applicationID: applicationID,
                policy: try reader.wire(
                    Components.Schemas.InputCompletionPolicy.self,
                    policy(.object(knobs), mode: "element"),
                    field: nil
                ),
                element: element
            ))
        }
    )

    static let assertElement = ToolSpec(
        name: "assert_element",
        keys: elementWaitKeys,
        summary: { arguments in
            ["assert_element", describeTarget(arguments), describe(arguments["until"])].compactMap(\.self).joined(separator: " ")
        },
        build: { reader, arguments throws(ToolCallError) in
            .assertElement(ToolCallAssertion(
                applicationID: try reader.text(arguments["applicationId"], field: "applicationId"),
                element: try condition(&reader, arguments),
                timeoutMilliseconds: try reader.integer(arguments["timeoutMilliseconds"], field: "timeoutMilliseconds") ?? reader.stepTimeout,
                pollIntervalMilliseconds: try reader.integer(arguments["pollIntervalMilliseconds"], field: "pollIntervalMilliseconds")
            ))
        }
    )

    // MARK: Scroll

    static let scroll = ToolSpec(
        name: "scroll",
        keys: ["applicationId", "until", "direction", "within", "maxSwipes", "timeoutMs", "expectScreenReader"],
        summary: { arguments in
            var parts = ["scroll"]
            if let direction = describe(arguments["direction"]) { parts.append(direction) }
            if case let .object(until)? = arguments["until"], let target = describeTarget(until) {
                parts.append("to \(target)")
            }
            return parts.joined(separator: " ")
        },
        build: { reader, arguments throws(ToolCallError) in
            var until: Components.Schemas.ElementWaitCondition?
            if let value = arguments["until"] {
                guard case var .object(object) = value else {
                    throw reader.error(field: "until", "until is an object with query, until and text.")
                }
                if let unknown = Set(object.keys).subtracting(["query", "until", "text"]).sorted().first {
                    throw reader.error(field: "until.\(unknown)", "Unknown argument until.\(unknown).")
                }
                // A target to scroll to is actionable unless said otherwise, as the single call reads it.
                if object["until"] == nil {
                    object["until"] = .string(object["text"] == nil ? "actionable" : "hasText")
                }
                until = try condition(&reader, object)
            }
            let within = try reader.query(arguments["within"], field: "within").map { value throws(ToolCallError) in
                try reader.wire(Components.Schemas.ElementQuery.self, value, field: "within")
            }
            let direction = try arguments["direction"].map { value throws(ToolCallError) in
                try reader.wire(Components.Schemas.ScrollDirection.self, value, field: "direction")
            }
            let expectation = try arguments["expectScreenReader"].map { value throws(ToolCallError) in
                try reader.wire(Components.Schemas.ScreenReaderExpectation.self, value, field: "expectScreenReader")
            }
            return .scroll(ToolCallScroll(
                applicationID: try reader.text(arguments["applicationId"], field: "applicationId"),
                until: until,
                direction: direction,
                within: within,
                maxSwipes: try reader.integer(arguments["maxSwipes"], field: "maxSwipes"),
                timeoutMilliseconds: try reader.integer(arguments["timeoutMs"], field: "timeoutMs"),
                expectScreenReader: expectation
            ))
        }
    )

    // MARK: Applications

    static func application(_ name: String, operations: [String], keys: Set<String>) -> ToolSpec {
        let withOperation = operations.count > 1
        return ToolSpec(
            name: name,
            keys: withOperation ? keys.union(["operation"]) : keys,
            summary: { arguments in
                [name, describe(arguments["operation"]), describe(arguments["applicationId"]), describe(arguments["url"])]
                    .compactMap(\.self).joined(separator: " ")
            },
            build: { reader, arguments throws(ToolCallError) in
                var operation = operations[0]
                if withOperation, let value = arguments["operation"] {
                    guard case let .string(text) = value, operations.contains(text) else {
                        throw reader.error(field: "operation", "operation is one of \(operations.joined(separator: ", ")).")
                    }
                    operation = text
                } else if name == "erase_app" {
                    throw reader.error(field: "operation", "Missing argument operation: \(operations.joined(separator: ", ")).")
                }
                let url = try reader.text(arguments["url"], field: "url")
                if name == "open_url" {
                    guard let url, let parsed = URL(string: url), parsed.scheme != nil else {
                        throw reader.error(field: "url", "url is an absolute URL.")
                    }
                }
                let wireOperation = try reader.wire(Components.Schemas.ApplicationOperation.self, .string(operation), field: "operation")
                var list: [String]?
                if let value = arguments["arguments"] {
                    guard case let .array(items) = value else {
                        throw reader.error(field: "arguments", "arguments is a list of text.")
                    }
                    list = []
                    for item in items {
                        guard case let .string(text) = item else {
                            throw reader.error(field: "arguments", "arguments is a list of text.")
                        }
                        list?.append(text)
                    }
                }
                return .application(ToolCallApplication(
                    operation: wireOperation,
                    applicationID: try reader.text(arguments["applicationId"], field: "applicationId"),
                    url: url,
                    relaunch: try reader.bool(arguments["relaunch"], field: "relaunch"),
                    arguments: list
                ))
            }
        )
    }

    // MARK: Summaries

    /// The target as a person reads it: `@e3`, `"Save"`, `id login.email`, `0.5,0.8`.
    static func describeTarget(_ arguments: [String: ToolCallValue]) -> String? {
        if let point = describePoint(arguments["point"]) { return point }
        if let from = describePoint(arguments["from"]), let to = describePoint(arguments["to"]) {
            return "\(from) → \(to)"
        }
        switch arguments["query"] {
        case let .string(text)?:
            return ToolCallVariables.isElementReference(text) ? text : "\"\(text)\""
        case let .object(query)?:
            var parts: [String] = []
            if case let .string(reference)? = query["elementId"] { parts.append(reference.hasPrefix("@") ? reference : "@\(reference)") }
            if case let .string(id)? = query["accessibilityIdentifier"] { parts.append("id \(id)") }
            if case let .string(label)? = query["label"] { parts.append("label \"\(label)\"") }
            if case let .string(value)? = query["value"] { parts.append("\"\(value)\"") }
            if case let .string(role)? = query["role"] { parts.append(role) }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        default:
            return describe(arguments["key"]) ?? describe(arguments["button"])
        }
    }

    static func describePoint(_ value: ToolCallValue?) -> String? {
        guard case let .object(point)? = value, let x = number(point["x"]), let y = number(point["y"]) else { return nil }
        return "\(x),\(y)"
    }

    static func number(_ value: ToolCallValue?) -> String? {
        switch value {
        case let .integer(number)?: String(number)
        case let .number(number)?: String(number)
        default: nil
        }
    }

    static func describe(_ value: ToolCallValue?) -> String? {
        guard case let .string(text)? = value else { return nil }
        return text
    }
}
