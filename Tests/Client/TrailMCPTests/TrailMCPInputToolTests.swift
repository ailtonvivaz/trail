import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP input tool")
struct TrailMCPInputToolTests {
    @Test("maps every public input variant", arguments: InputVariant.allCases)
    func mapsEveryInputVariant(_ variant: InputVariant) async throws {
        let client = makeClient()
        let definition = try #require(
            legacyInputDefinitions(client: client, environmentDeviceID: inputEnvironmentDeviceID).first
        )

        let result = try await definition.handler([
            "deviceId": .string(inputDeviceID),
            "action": .object(variant.arguments),
        ])

        #expect(result.isError == false)
        // The default is the brief: the verdict only, with no ids.
        #expect(result.structuredContent == .object(["outcome": .string("performed")]))
        #expect(await client.invocations == [
            .performInput(
                deviceID: inputDeviceID,
                action: try variant.action(),
                actionID: nil,
                completion: .dispatch
            ),
        ])
    }

    @Test("press_key carries modifiers into the action; the schema declares them as a shift/control/option/command enum")
    func pressKeyModifiers() async throws {
        let client = makeClient()
        let pressKey = try #require(InputTool.definitions(client: client, environmentDeviceID: inputDeviceID)
            .first { $0.tool.name == "press_key" })
        _ = try await pressKey.handler([
            "key": "return",
            "modifiers": .array(["shift", "command"]),
        ])
        #expect(await client.invocations == [
            .performInput(
                deviceID: inputDeviceID,
                action: .physical(.pressKey(.return, modifiers: [.shift, .command])),
                actionID: nil,
                completion: .dispatch
            ),
        ])

        guard case let .object(schema) = pressKey.tool.inputSchema,
              case let .object(properties)? = schema["properties"],
              case let .object(modifiers)? = properties["modifiers"],
              case let .object(items)? = modifiers["items"]
        else {
            Issue.record("press_key has no modifiers property")
            return
        }
        #expect(items["enum"] == .array(["shift", "control", "option", "command"]))
        #expect(modifiers["maxItems"] == .int(4))
        let size = try JSONEncoder().encode(pressKey.tool.inputSchema).count
        #expect(size <= 5 * 1_024)

        await #expect(throws: (any Error).self) {
            _ = try await pressKey.handler(["key": "return", "modifiers": .array(["meta"])])
        }
    }

    @Test("a gesture without durations takes the CLI's defaults")
    func gestureDefaults() async throws {
        let point: Value = .object(["x": 0.5, "y": 0.8])
        let end: Value = .object(["x": 0.5, "y": 0.4])
        let cases: [([String: Value], InputAction)] = [
            (
                ["scope": "physical", "kind": "swipe", "from": point, "to": end],
                .physical(.swipe(
                    from: try NormalizedPoint(x: 0.5, y: 0.8),
                    to: try NormalizedPoint(x: 0.5, y: 0.4),
                    duration: try InputDuration(milliseconds: InputDefaults.swipeMilliseconds)
                ))
            ),
            (
                ["scope": "physical", "kind": "longPress", "point": point],
                .physical(.longPress(
                    point: try NormalizedPoint(x: 0.5, y: 0.8),
                    duration: try InputDuration(milliseconds: InputDefaults.longPressMilliseconds)
                ))
            ),
            (
                ["scope": "physical", "kind": "drag", "from": point, "to": end],
                .physical(.drag(
                    from: try NormalizedPoint(x: 0.5, y: 0.8),
                    to: try NormalizedPoint(x: 0.5, y: 0.4),
                    holdDuration: try InputDuration(milliseconds: InputDefaults.dragHoldMilliseconds),
                    moveDuration: try InputDuration(milliseconds: InputDefaults.dragMoveMilliseconds)
                ))
            ),
        ]
        for (arguments, expected) in cases {
            let client = makeClient()
            let definition = try #require(
                legacyInputDefinitions(client: client, environmentDeviceID: inputEnvironmentDeviceID).first
            )
            let result = try await definition.handler([
                "deviceId": .string(inputDeviceID),
                "action": .object(arguments),
            ])
            #expect(result.isError == false)
            #expect(await client.invocations == [
                .performInput(
                    deviceID: inputDeviceID,
                    action: expected,
                    actionID: nil,
                    completion: .dispatch
                ),
            ])
        }
    }

    @Test(
        "every receipt conforms to the closed output schema",
        arguments: InputVariant.allCases
    )
    func outputConformsToSchema(_ variant: InputVariant) async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in try fullInputReceipt() }
        let definition = try #require(
            legacyInputDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: inputDeviceID
            ).first
        )

        let output = try #require(
            try await definition.handler(["action": .object(variant.arguments)]).structuredContent
        )

        let schema = try #require(definition.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
    }

    @Test("both formats conform to the closed brief schema")
    func bothFormatsConformToSchema() async throws {
        let definition = try inputDefinition(receipt: try fullInputReceipt())
        for format in ["compact", "full"] {
            let output = try #require(
                try await definition.handler([
                    "action": .object(InputVariant.home.arguments), "format": .string(format),
                ]).structuredContent
            )
            let schema = try #require(definition.tool.outputSchema)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [], "\(format)")
        }
    }

    @Test("a brief with a wait carries the verdict and the screen as lines")
    func briefWithWaitCarriesScreen() async throws {
        let receipt = try fullInputReceipt()
        let definition = try inputDefinition(receipt: receipt)

        let output = try #require(
            try await definition.handler(["action": .object(InputVariant.home.arguments)]).structuredContent
        ).objectValue
        let object = try #require(output)

        #expect(object["outcome"] == "performed")
        #expect(object["changed"] == true)
        #expect(object["terminal"] == "timedOut")
        #expect(object["fill"]?.objectValue?["outcome"] == "transformed")
        #expect(object["fill"]?.objectValue?["observedValue"] == nil)
        let screen = try #require(object["screen"]?.objectValue)
        #expect(screen["lines"]?.arrayValue?.isEmpty == false)
        #expect(screen["elements"] == nil)
        for dropped in ["actionId", "deviceId", "sessionId", "generation", "sequence", "timing", "metadata",
                        "synchronization", "baseline"] {
            #expect(object[dropped] == nil, "\(dropped)")
        }
    }

    @Test("the summary carries the VoiceOver notice only when a touch bypasses the reader (physical iOS 26)")
    func summaryCarriesTouchBypassNotice() async throws {
        func text(_ state: ScreenReaderState?) async throws -> String {
            let base = inputReceipt
            let receipt = ActionReceipt(
                actionID: base.actionID, deviceID: base.deviceID, sessionID: base.sessionID,
                generation: base.generation, sequence: base.sequence, kind: base.kind, scope: base.scope,
                outcome: base.outcome, action: base.action, resolution: base.resolution, timing: base.timing,
                screenReader: state, metadata: base.metadata
            )
            let result = try await inputDefinition(receipt: receipt)
                .handler(["action": .object(InputVariant.home.arguments)])
            return result.content.compactMap { if case let .text(text, _, _) = $0 { text } else { nil } }.joined()
        }
        let notice = "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the app "
            + "directly. To drive VoiceOver use perform_screen_reader_action."
        let bypassed = try await text(ScreenReaderState(enabled: true, reader: .voiceOver, touchReachesReader: false))
        #expect(bypassed.contains(notice))
        #expect(!(try await text(ScreenReaderState(enabled: true, reader: .voiceOver))).contains("VoiceOver is on"))
        #expect(!(try await text(ScreenReaderState(enabled: false, reader: .voiceOver, touchReachesReader: false)))
            .contains("VoiceOver is on"))
        #expect(!(try await text(nil)).contains("VoiceOver is on"))
    }

    @Test("format full swaps the screen lines for elements in a brief")
    func briefFullFormatCarriesElements() async throws {
        let definition = try inputDefinition(receipt: try fullInputReceipt())

        let output = try #require(
            try await definition.handler([
                "action": .object(InputVariant.home.arguments), "format": "full",
            ]).structuredContent
        )
        let screen = try #require(output.objectValue?["screen"]?.objectValue)

        #expect(screen["lines"] == nil)
        #expect(screen["elements"]?.arrayValue?.isEmpty == false)
    }

    @Test("detail is not an accepted argument")
    func detailIsRejected() async throws {
        let definition = try inputDefinition(receipt: inputReceipt)

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler([
                "action": .object(InputVariant.home.arguments), "detail": "full",
            ])
        }
    }

    @Test("passes action identity and a complete synchronization policy unchanged")
    func passesIdentityAndCompletion() async throws {
        let client = makeClient()
        let definition = try #require(legacyInputDefinitions(
            client: client,
            environmentDeviceID: "ios-simulator:environment"
        ).first)
        let policy = try InputCompletionPolicy(
            mode: .settled,
            signal: .visual,
            applicationID: nil,
            timeoutMilliseconds: 2_000,
            pollIntervalMilliseconds: 50,
            quietWindowMilliseconds: 250,
            visualDifferenceThresholdPermille: 42
        )

        _ = try await definition.handler([
            "deviceId": .string(inputDeviceID),
            "actionId": .string(inputActionID),
            "action": .object(InputVariant.home.arguments),
            "completion": .object([
                "mode": "settled",
                "signal": "visual",
                "timeoutMilliseconds": 2_000,
                "pollIntervalMilliseconds": 50,
                "quietWindowMilliseconds": 250,
                "visualDifferenceThresholdPermille": 42,
            ]),
        ])

        #expect(await client.invocations == [
            .performInput(
                deviceID: inputDeviceID,
                action: .physical(.home),
                actionID: inputActionID,
                completion: policy
            ),
        ])
    }

    @Test("uses dispatch when completion is absent")
    func defaultsToDispatch() async throws {
        let client = makeClient()
        let definition = try #require(legacyInputDefinitions(
            client: client,
            environmentDeviceID: inputDeviceID
        ).first)

        _ = try await definition.handler([
            "action": .object(InputVariant.home.arguments)
        ])

        #expect(await client.invocations == [
            .performInput(
                deviceID: inputDeviceID,
                action: .physical(.home),
                actionID: nil,
                completion: .dispatch
            ),
        ])
    }

    @Test("uses the daemon automatic selector without a device preflight")
    func automaticSelectorAvoidsPreflight() async throws {
        let client = makeClient()
        let definition = try #require(legacyInputDefinitions(
            client: client,
            environmentDeviceID: nil
        ).first)

        _ = try await definition.handler([
            "action": .object(InputVariant.home.arguments)
        ])

        #expect(await client.invocations == [
            .performInput(
                deviceID: "@started",
                action: .physical(.home),
                actionID: nil,
                completion: .dispatch
            ),
        ])
    }

    @Test(
        "rejects invalid action shapes before dispatch",
        arguments: InvalidInputCase.allCases
    )
    func rejectsInvalidShapes(_ invalid: InvalidInputCase) async throws {
        let client = makeClient()
        let definition = try #require(legacyInputDefinitions(
            client: client,
            environmentDeviceID: inputDeviceID
        ).first)

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.allSatisfy { invocation in
            if case .performInput = invocation { false } else { true }
        })
    }

    @Test(
        "clear is a fill with no text, and a fill without text clears",
        arguments: [
            ["scope": "element", "kind": "clear", "query": .object(["accessibilityIdentifier": "city"])],
            ["scope": "element", "kind": "fill", "query": .object(["accessibilityIdentifier": "city"])],
            [
                "scope": "element", "kind": "fill", "text": "",
                "query": .object(["accessibilityIdentifier": "city"]),
            ],
        ] as [[String: Value]]
    )
    func clearIsAnEmptyFill(_ arguments: [String: Value]) async throws {
        let client = makeClient()
        let definition = try #require(
            legacyInputDefinitions(client: client, environmentDeviceID: inputEnvironmentDeviceID).first
        )
        _ = try await definition.handler([
            "deviceId": .string(inputDeviceID),
            "action": .object(arguments),
        ])
        #expect(await client.invocations == [
            .performInput(
                deviceID: inputDeviceID,
                action: .element(.fill(
                    application: .foreground,
                    query: try ElementQuery(accessibilityIdentifier: "city"),
                    text: ""
                )),
                actionID: nil,
                completion: .dispatch
            ),
        ])
    }

    @Test("clear refuses a text, so a value never hides behind it")
    func clearRefusesText() async throws {
        let client = makeClient()
        let definition = try #require(
            legacyInputDefinitions(client: client, environmentDeviceID: inputEnvironmentDeviceID).first
        )
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler([
                "deviceId": .string(inputDeviceID),
                "action": .object([
                    "scope": "element", "kind": "clear", "text": "GRU",
                    "query": .object(["accessibilityIdentifier": "city"]),
                ]),
            ])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("seventeen verb tools, each with a closed schema, no scope or kind, and mutating annotations")
    func schemaAndAnnotations() throws {
        let definitions = InputTool.definitions(client: makeClient(), environmentDeviceID: nil)

        #expect(definitions.map(\.tool.name) == [
            "tap", "double_tap", "long_press", "swipe", "drag", "pinch", "type_text", "fill", "clear_text",
            "press_key", "press_button", "go_home", "go_back", "open_app_switcher", "shake",
        ])
        for definition in definitions {
            let root = try #require(definition.tool.inputSchema.objectValue)
            let properties = try #require(root["properties"]?.objectValue)
            let name = definition.tool.name

            #expect(root["$schema"] == .string(TrailMCPSchema.dialect), "\(name)")
            #expect(root["additionalProperties"] == false, "\(name)")
            // The tool name already says the verb: nothing for the agent to discriminate.
            #expect(properties["action"] == nil, "\(name)")
            #expect(properties["kind"] == nil, "\(name)")
            #expect(properties["scope"] == nil, "\(name)")
            #expect(!String(describing: definition.tool.inputSchema).contains("stableId"), "\(name)")
            #expect(!String(describing: definition.tool.inputSchema).contains("target"), "\(name)")
            // One closed shape: the brief (no detail).
            let output = try #require(definition.tool.outputSchema?.objectValue)
            #expect(output["anyOf"] == nil, "\(name)")
            #expect(output["additionalProperties"] == false, "\(name)")
            #expect(definition.tool.annotations.readOnlyHint == false, "\(name)")
            #expect(definition.tool.annotations.destructiveHint == false, "\(name)")
            #expect(definition.tool.annotations.idempotentHint == false, "\(name)")
            #expect(definition.tool.annotations.openWorldHint == false, "\(name)")
        }

        func properties(_ name: String) throws -> [String: Value] {
            let tool = try #require(definitions.first { $0.tool.name == name })
            return try #require(tool.tool.inputSchema.objectValue?["properties"]?.objectValue)
        }
        // A point or an element where the verb had both; only an element for fill and clear.
        #expect(try properties("tap")["point"] != nil && properties("tap")["query"] != nil)
        #expect(try properties("fill")["point"] == nil && properties("fill")["query"] != nil)
        #expect(try properties("clear_text")["text"] == nil)
        #expect(try properties("swipe")["query"] == nil && properties("swipe")["scrollIntoView"] == nil)
        #expect(try properties("tap")["scrollIntoView"] != nil)
    }

    @Test("a verb takes a point or a query, never both, never neither")
    func pointXorQuery() async throws {
        let client = makeClient()
        let tap = try #require(InputTool.definitions(client: client, environmentDeviceID: inputDeviceID)
            .first { $0.tool.name == "tap" })
        let point: Value = .object(["x": 0.5, "y": 0.5])
        let query: Value = .object(["accessibilityIdentifier": "continue"])

        await #expect(throws: (any Error).self) { _ = try await tap.handler([:]) }
        await #expect(throws: (any Error).self) {
            _ = try await tap.handler(["point": point, "query": query])
        }
        await #expect(throws: (any Error).self) {
            _ = try await tap.handler(["point": point, "kind": "tap"])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("a verb rejects a client-supplied action instead of overwriting it")
    func rejectsClientAction() async throws {
        let client = makeClient()
        let tap = try #require(InputTool.definitions(client: client, environmentDeviceID: inputDeviceID)
            .first { $0.tool.name == "tap" })
        let point: Value = .object(["x": 0.5, "y": 0.5])

        await #expect(throws: (any Error).self) {
            _ = try await tap.handler(["point": point, "action": .object(["kind": "home"])])
        }
        #expect(await client.invocations.isEmpty)
    }
}

enum InputVariant: String, CaseIterable, Sendable {
    case physicalTap
    case physicalDoubleTap
    case physicalLongPress
    case swipe
    case drag
    case focusedType
    case pressKey
    case home
    case elementTap
    case elementDoubleTap
    case elementLongPress
    case elementType
    case elementFill
    case back
    case appSwitcher
    case shake
    case pressButton

    var arguments: [String: Value] {
        let point: Value = .object(["x": 0.25, "y": 0.75])
        let end: Value = .object(["x": 0.75, "y": 0.25])
        let valueQuery: Value = .object(["value": "Continue"])
        let identifierQuery: Value = .object(["accessibilityIdentifier": "continue"])
        let explicitApplication: Value = .object([
            "kind": "identifier",
            "identifier": .string(inputApplicationID),
        ])

        return switch self {
        case .physicalTap:
            ["scope": "physical", "kind": "tap", "point": point]
        case .physicalDoubleTap:
            ["scope": "physical", "kind": "doubleTap", "point": point]
        case .physicalLongPress:
            [
                "scope": "physical", "kind": "longPress", "point": point,
                "durationMilliseconds": 650,
            ]
        case .swipe:
            [
                "scope": "physical", "kind": "swipe", "from": point, "to": end,
                "durationMilliseconds": 300,
            ]
        case .drag:
            [
                "scope": "physical", "kind": "drag", "from": point, "to": end,
                "holdDurationMilliseconds": 300, "moveDurationMilliseconds": 400,
            ]
        case .focusedType:
            ["scope": "physical", "kind": "type", "text": "Trail 👣"]
        case .pressKey:
            ["scope": "physical", "kind": "pressKey", "key": "return"]
        case .home:
            ["scope": "physical", "kind": "home"]
        case .back:
            ["scope": "physical", "kind": "back", "bestEffort": true]
        case .appSwitcher:
            ["scope": "physical", "kind": "appSwitcher"]
        case .shake:
            ["scope": "physical", "kind": "shake"]
        case .pressButton:
            ["scope": "physical", "kind": "pressButton", "button": "volumeUp", "holdMilliseconds": 650]
        case .elementTap:
            [
                "scope": "element", "kind": "tap", "query": valueQuery,
            ]
        case .elementDoubleTap:
            [
                "scope": "element", "kind": "doubleTap", "application": explicitApplication,
                "query": identifierQuery,
            ]
        case .elementLongPress:
            [
                "scope": "element", "kind": "longPress",
                "application": .object(["kind": "foreground"]),
                "query": .object(["role": "button", "index": 1]),
                "durationMilliseconds": 650,
            ]
        case .elementType:
            [
                "scope": "element", "kind": "type", "application": explicitApplication,
                "query": valueQuery, "text": "Trail 👣",
            ]
        case .elementFill:
            [
                "scope": "element", "kind": "fill", "application": explicitApplication,
                "query": identifierQuery, "text": "123.456.789-09",
            ]
        }
    }

    func action() throws -> InputAction {
        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let end = try NormalizedPoint(x: 0.75, y: 0.25)
        let short = try InputDuration(milliseconds: 300)
        let long = try InputDuration(milliseconds: 650)
        let valueQuery = try ElementQuery(value: "Continue")
        let identifierQuery = try ElementQuery(accessibilityIdentifier: "continue")
        let explicitApplication = try ApplicationTarget(identifier: inputApplicationID)

        return switch self {
        case .physicalTap: .physical(.tap(point: point))
        case .physicalDoubleTap: .physical(.doubleTap(point: point))
        case .physicalLongPress: .physical(.longPress(point: point, duration: long))
        case .swipe: .physical(.swipe(from: point, to: end, duration: short))
        case .drag:
            .physical(.drag(
                from: point,
                to: end,
                holdDuration: short,
                moveDuration: try InputDuration(milliseconds: 400)
            ))
        case .focusedType: .physical(.typeFocused(text: "Trail 👣"))
        case .pressKey: .physical(.pressKey(.return))
        case .home: .physical(.home)
        case .back: .physical(.back(bestEffort: true))
        case .appSwitcher: .physical(.appSwitcher)
        case .shake: .physical(.shake)
        case .pressButton: .physical(.pressButton(.volumeUp, hold: long))
        case .elementTap:
            .element(.tap(application: .foreground, query: valueQuery))
        case .elementDoubleTap:
            .element(.doubleTap(application: explicitApplication, query: identifierQuery))
        case .elementLongPress:
            .element(.longPress(
                application: .foreground,
                query: try ElementQuery(role: .button, index: 1),
                duration: long
            ))
        case .elementType:
            .element(.type(
                application: explicitApplication,
                query: valueQuery,
                text: "Trail 👣"
            ))
        case .elementFill:
            .element(.fill(
                application: explicitApplication,
                query: identifierQuery,
                text: "123.456.789-09"
            ))
        }
    }
}

enum InvalidInputCase: String, CaseIterable, Sendable {
    case unsupportedCombination
    case fieldFromAnotherVariant
    case nestedUnknownField
    case coordinateOutOfRange
    case durationOverLimit
    case missingRequiredField
    case completionUnknownField
    case legacyTargetField
    case rawStableID
    // value and accessibilityIdentifier combine since 1.57; an empty label is still refused.
    case emptyQueryLabel

    var arguments: [String: Value] {
        let base: [String: Value] = ["deviceId": .string(inputDeviceID)]
        let action: [String: Value]
        switch self {
        case .unsupportedCombination:
            action = ["scope": "element", "kind": "home"]
        case .fieldFromAnotherVariant:
            action = ["scope": "physical", "kind": "home", "text": "unexpected"]
        case .nestedUnknownField:
            action = [
                "scope": "physical", "kind": "tap",
                "point": .object(["x": 0.5, "y": 0.5, "z": 1]),
            ]
        case .coordinateOutOfRange:
            action = [
                "scope": "physical", "kind": "tap",
                "point": .object(["x": 1.1, "y": 0.5]),
            ]
        case .durationOverLimit:
            action = [
                "scope": "physical", "kind": "longPress",
                "point": .object(["x": 0.5, "y": 0.5]),
                "durationMilliseconds": 10_001,
            ]
        case .missingRequiredField:
            action = ["scope": "physical", "kind": "tap"]
        case .completionUnknownField:
            return base.merging([
                "action": .object(InputVariant.home.arguments),
                "completion": .object(["mode": "dispatch", "token": "secret"]),
            ], uniquingKeysWith: { _, replacement in replacement })
        case .legacyTargetField:
            action = [
                "scope": "element", "kind": "tap",
                "target": .object(["accessibilityIdentifier": "continue"]),
            ]
        case .rawStableID:
            action = [
                "scope": "element", "kind": "tap",
                "query": .object(["stableId": "stable-secret"]),
            ]
        case .emptyQueryLabel:
            action = [
                "scope": "element", "kind": "tap",
                "query": .object([
                    "label": "",
                    "accessibilityIdentifier": "continue",
                ]),
            ]
        }
        return base.merging(
            ["action": .object(action)],
            uniquingKeysWith: { _, replacement in replacement }
        )
    }
}

private func inputDefinition(receipt: ActionReceipt) throws -> TrailMCPToolDefinition {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.performInput = { _, _, _, _ in receipt }
    return try #require(
        legacyInputDefinitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: inputDeviceID
        ).first
    )
}

private func makeClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.performInput = { _, _, _, _ in inputReceipt }
    return FakeTrailMCPClient(handlers: handlers)
}

private let inputDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let inputEnvironmentDeviceID = "ios-simulator:environment"
private let inputApplicationID = "com.example.Sample"
private let inputActionID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
private let inputMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-input-test"
)
private let inputReceipt = ActionReceipt(
    actionID: inputActionID,
    deviceID: inputDeviceID,
    sessionID: "session-input",
    generation: 1,
    sequence: 2,
    kind: .home,
    scope: .physical,
    outcome: .performed,
    action: InputActionSummary(kind: .home, scope: .physical),
    resolution: nil,
    timing: ActionTiming(
        queueNanoseconds: 1,
        resolutionNanoseconds: 2,
        dispatchNanoseconds: 3,
        totalNanoseconds: 6
    ),
    metadata: inputMetadata
)

/// A receipt with every optional populated, so the schema must accept each field the model encodes.
private func fullInputReceipt() throws -> ActionReceipt {
    ActionReceipt(
        actionID: inputActionID,
        deviceID: inputDeviceID,
        sessionID: "session-input",
        generation: 1,
        sequence: 2,
        kind: .drag,
        scope: .element,
        outcome: .performed,
        action: InputActionSummary(
            kind: .drag,
            scope: .element,
            application: .identifier(inputApplicationID),
            query: try ElementQuery(role: .button, index: 1),
            point: try NormalizedPoint(x: 0.25, y: 0.75),
            endPoint: try NormalizedPoint(x: 0.5, y: 0.5),
            durationMilliseconds: 300,
            holdDurationMilliseconds: 250,
            key: .return,
            textUTF8ByteCount: 5
        ),
        resolution: InputResolution(
            method: .nativeElement,
            point: try NormalizedPoint(x: 0.25, y: 0.75),
            endPoint: try NormalizedPoint(x: 0.5, y: 0.5),
            frameInScreenPoints: .init(x: 10, y: 20, width: 100, height: 44),
            geometry: TrailMCPConformanceFixtures.fullGeometry
        ),
        timing: ActionTiming(
            queueNanoseconds: 1,
            resolutionNanoseconds: 2,
            dispatchNanoseconds: 3,
            totalNanoseconds: 6
        ),
        synchronization: TrailMCPConformanceFixtures.fullSynchronizationResult(
            deviceID: inputDeviceID,
            applicationID: inputApplicationID
        ),
        fillVerification: FillVerification(outcome: .transformed, observedValue: "123.456.789-09"),
        screenReader: ScreenReaderState(enabled: true, reader: .talkBack, variant: .samsung, installedVariants: [.samsung, .google]),
        metadata: inputMetadata
    )
}
