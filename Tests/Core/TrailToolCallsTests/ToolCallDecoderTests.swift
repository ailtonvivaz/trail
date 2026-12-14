import Foundation
import Testing
@testable import TrailToolCalls
import TrailAPITypes

@Suite("ToolCallDecoder")
struct ToolCallDecoderTests {
    // MARK: Helpers

    /// A step read from JSON, as a batch carries it.
    func step(_ json: String, index: Int = 0, values: [String: String] = [:]) throws -> ToolCallStep {
        let object = try JSONDecoder().decode([String: ToolCallValue].self, from: Data(json.utf8))
        return try ToolCallDecoder.decode(object, index: index, values: values)
    }

    func refusal(_ json: String, values: [String: String] = [:]) throws -> ToolCallError {
        let object = try JSONDecoder().decode([String: ToolCallValue].self, from: Data(json.utf8))
        do {
            _ = try ToolCallDecoder.decode(object, index: 2, values: values)
        } catch {
            return error
        }
        Issue.record("The step was accepted")
        throw CancellationError()
    }

    /// The wire value as JSON, to compare with what the single call sends.
    func json<Value: Encodable>(_ value: Value) throws -> ToolCallValue {
        try JSONDecoder().decode(ToolCallValue.self, from: JSONEncoder().encode(value))
    }

    func input(_ step: ToolCallStep) throws -> ToolCallInput {
        guard case let .input(input) = step.call else { throw CancellationError() }
        return input
    }

    static let foreground: ToolCallValue = .object(["kind": .string("foreground")])

    // MARK: Input

    @Test("A query in text that starts with @e names a snapshot element")
    func referenceQuery() throws {
        let decoded = try step(#"{"fill": {"query": "@e3", "text": "Ada"}}"#)
        #expect(decoded.tool == "fill")
        #expect(decoded.summary == "fill @e3")
        let input = try input(decoded)
        #expect(try json(input.action) == .object([
            "scope": .string("element"), "kind": .string("fill"), "application": Self.foreground,
            "query": .object(["elementId": .string("@e3")]), "text": .string("Ada"),
        ]))
        #expect(input.completion == nil)
        #expect(input.targetsElement)
    }

    @Test("Other query text is the element's value, as the CLI argument reads it")
    func valueQuery() throws {
        let input = try input(step(#"{"tap": {"query": "Save"}}"#))
        #expect(try json(input.action) == .object([
            "scope": .string("element"), "kind": .string("tap"), "application": Self.foreground,
            "query": .object(["value": .string("Save")]),
        ]))
    }

    @Test("A point taps the screen")
    func pointTap() throws {
        let decoded = try step(#"{"tap": {"point": {"x": 0.5, "y": 0.25}}}"#)
        #expect(decoded.summary == "tap 0.5,0.25")
        #expect(try json(input(decoded).action) == .object([
            "scope": .string("physical"), "kind": .string("tap"),
            "point": .object(["x": .number(0.5), "y": .number(0.25)]),
        ]))
    }

    @Test("Left-out durations take the single call's defaults")
    func defaults() throws {
        #expect(try json(input(step(#"{"long_press": {"query": {"label": "Row"}}}"#)).action) == .object([
            "scope": .string("element"), "kind": .string("longPress"), "application": Self.foreground,
            "query": .object(["label": .string("Row")]), "durationMilliseconds": .integer(650),
        ]))
        #expect(try json(input(step(#"{"go_back": {}}"#)).action) == .object([
            "scope": .string("physical"), "kind": .string("back"), "bestEffort": .bool(false),
        ]))
    }

    @Test("clear_text is a fill with no text")
    func clearText() throws {
        #expect(try json(input(step(#"{"clear_text": {"query": "@e9"}}"#)).action) == .object([
            "scope": .string("element"), "kind": .string("fill"), "application": Self.foreground,
            "query": .object(["elementId": .string("@e9")]), "text": .string(""),
        ]))
    }

    @Test("A completion keeps what the step said and fills the rest")
    func completion() throws {
        let input = try input(step(#"{"tap": {"query": "Go", "completion": {"mode": "change", "timeoutMilliseconds": 2000}}}"#))
        #expect(try json(input.completion) == .object([
            "mode": .string("change"), "signal": .string("semantic"), "timeoutMilliseconds": .integer(2000),
            "pollIntervalMilliseconds": .integer(100), "quietWindowMilliseconds": .integer(300),
            "visualDifferenceThresholdPermille": .integer(20),
        ]))
    }

    @Test("Step keys sit beside the tool")
    func stepKeys() throws {
        let decoded = try step(#"{"tap": {"query": "Go"}, "title": "Go on", "timeout": "1.5s"}"#)
        #expect(decoded.title == "Go on")
        #expect(decoded.timeoutMilliseconds == 1500)
        // An element is named inside the query; a step has no id of its own.
        #expect(throws: ToolCallError.self) { try step(#"{"tap": {"query": "Go"}, "id": "go"}"#) }
    }

    @Test("A tool with no arguments may be written with null")
    func noArguments() throws {
        #expect(try step(#"{"go_home": null}"#).summary == "go_home")
    }

    // MARK: Variables

    @Test("${NAME} takes its value and the step remembers the name, not the value")
    func variables() throws {
        let decoded = try step(#"{"fill": {"query": "@e4", "text": "${PASSWORD}"}}"#, values: ["PASSWORD": "s3cret"])
        #expect(decoded.variables == ["PASSWORD"])
        #expect(!decoded.summary.contains("s3cret"))
        guard case let .ElementFillAction(fill) = try input(decoded).action else {
            Issue.record("Not a fill")
            return
        }
        #expect(fill.text == "s3cret")
    }

    @Test("A $ that is not a ${NAME} stays as written")
    func literalDollar() throws {
        guard case let .ElementFillAction(fill) = try input(step(#"{"fill": {"query": "@e4", "text": "$5 ${lower}"}}"#)).action else {
            Issue.record("Not a fill")
            return
        }
        #expect(fill.text == "$5 ${lower}")
    }

    @Test("A ${NAME} without a value is refused")
    func missingVariable() throws {
        #expect(try refusal(#"{"fill": {"query": "@e4", "text": "${PASSWORD}"}}"#)
            == ToolCallError(step: 2, tool: "fill", message: "No value for ${PASSWORD}."))
    }

    // MARK: Other tools

    @Test("wait_for_element is an element wait with the single call's policy")
    func waitForElement() throws {
        let decoded = try step(#"{"wait_for_element": {"query": "Done", "until": "appears", "timeoutMilliseconds": 3000}}"#)
        #expect(decoded.summary == "wait_for_element \"Done\" appears")
        guard case let .wait(wait) = decoded.call else {
            Issue.record("Not a wait")
            return
        }
        #expect(try json(wait.policy) == .object([
            "mode": .string("element"), "signal": .string("semantic"), "timeoutMilliseconds": .integer(3000),
            "pollIntervalMilliseconds": .integer(100), "quietWindowMilliseconds": .integer(300),
            "visualDifferenceThresholdPermille": .integer(20),
        ]))
        #expect(try json(wait.element) == .object(["query": .object(["value": .string("Done")]), "until": .string("appears")]))
    }

    @Test("assert_element reads the element wait's arguments")
    func assertElement() throws {
        let decoded = try step(#"{"assert_element": {"query": {"label": "Total"}, "until": "hasText", "text": "$5"}}"#)
        guard case let .assertElement(assertion) = decoded.call else {
            Issue.record("Not an assertion")
            return
        }
        #expect(try json(assertion.element) == .object([
            "query": .object(["label": .string("Total")]), "until": .string("hasText"), "text": .string("$5"),
        ]))
        #expect(assertion.timeoutMilliseconds == nil)
    }

    @Test("A scroll target without until is actionable")
    func scrollTarget() throws {
        let decoded = try step(#"{"scroll": {"until": {"query": "Footer"}, "direction": "down"}}"#)
        #expect(decoded.summary == "scroll down to \"Footer\"")
        guard case let .scroll(scroll) = decoded.call else {
            Issue.record("Not a scroll")
            return
        }
        #expect(try json(scroll.until) == .object(["query": .object(["value": .string("Footer")]), "until": .string("actionable")]))
        #expect(scroll.direction == .down)
    }

    @Test("Application tools carry their operation")
    func applications() throws {
        guard case let .application(launch) = try step(#"{"launch_app": {"applicationId": "com.example.app", "relaunch": true}}"#).call,
              case let .application(erase) = try step(#"{"erase_app": {"operation": "clear_data"}}"#).call,
              case let .application(url) = try step(#"{"open_url": {"url": "example://home"}}"#).call
        else {
            Issue.record("Not application steps")
            return
        }
        #expect(launch == ToolCallApplication(operation: .launch, applicationID: "com.example.app", url: nil, relaunch: true, arguments: nil))
        #expect(erase.operation == .clearData)
        #expect(url == ToolCallApplication(operation: .openUrl, applicationID: nil, url: "example://home", relaunch: nil, arguments: nil))
    }

    // MARK: Refusals

    @Test("Refusals name the step, the tool and the argument", arguments: [
        (#"{"snapshot": {}}"#, nil as String?, "snapshot"),
        (#"{"tap": {"query": "a"}, "fill": {}}"#, nil, nil),
        (#"{"tap": {"query": "a", "deviceId": "x"}}"#, "deviceId", "tap"),
        (#"{"tap": {"query": "a", "point": {"x": 0, "y": 0}}}"#, nil, "tap"),
        (#"{"fill": {"text": "a"}}"#, "query", "fill"),
        (#"{"tap": {"query": {"name": "a"}}}"#, "query.name", "tap"),
        (#"{"press_key": {}}"#, nil, "press_key"),
        (#"{"erase_app": {}}"#, "operation", "erase_app"),
        (#"{"open_url": {"url": "not a url"}}"#, "url", "open_url"),
        (#"{"tap": {"query": "a"}, "timeout": "2m"}"#, "timeout", "tap"),
    ])
    func refusals(json: String, field: String?, tool: String?) throws {
        let error = try refusal(json)
        #expect(error.step == 2)
        #expect(error.field == field)
        #expect(error.tool == tool)
    }

    @Test("A tool outside the plan's vocabulary lists the ones it has")
    func unknownTool() throws {
        let error = try refusal(#"{"snapshot": {}}"#)
        #expect(error.description.hasPrefix("Step 3 (snapshot): snapshot cannot run in a batch. Tools: tap, double_tap,"))
    }
}

@Suite("ToolCallDecoder variables in a batch")
struct ToolCallDecoderBatchVariableTests {
    @Test("A batch refuses ${NAME} outside text and query", arguments: [
        (#"{"open_url": {"url": "https://example.com/?p=${PASSWORD}"}}"#, "url"),
        (#"{"launch_app": {"applicationId": "com.example.app", "arguments": ["${PASSWORD}"]}}"#, "arguments"),
    ])
    func refused(step: String, field: String) throws {
        let object = try JSONDecoder().decode([String: ToolCallValue].self, from: Data(step.utf8))
        #expect(throws: ToolCallError.self) {
            try ToolCallDecoder.decode(
                object, index: 0, values: ["PASSWORD": "hunter2"],
                variableArguments: ToolCallDecoder.batchVariableArguments
            )
        }
        do {
            _ = try ToolCallDecoder.decode(
                object, index: 0, values: ["PASSWORD": "hunter2"],
                variableArguments: ToolCallDecoder.batchVariableArguments
            )
        } catch {
            #expect(error.field == field)
        }
    }

    @Test("A batch fills ${NAME} in text")
    func allowed() throws {
        let object = try JSONDecoder().decode(
            [String: ToolCallValue].self,
            from: Data(#"{"type_text": {"text": "${PASSWORD}"}}"#.utf8)
        )
        let step = try ToolCallDecoder.decode(
            object, index: 0, values: ["PASSWORD": "hunter2"],
            variableArguments: ToolCallDecoder.batchVariableArguments
        )
        #expect(step.variables == ["PASSWORD"])
    }
}

@Suite("Element references")
struct ToolCallElementReferenceTests {
    @Test("Only @e and ASCII digits name an element", arguments: [
        ("@e3", true), ("@e23", true), ("@e", false), ("@elena", false), ("@e²", false), ("@e٣", false), ("e3", false),
    ])
    func reference(text: String, isReference: Bool) {
        #expect(ToolCallVariables.isElementReference(text) == isReference)
    }
}
