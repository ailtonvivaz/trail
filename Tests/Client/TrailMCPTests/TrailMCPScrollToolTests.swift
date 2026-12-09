import MCP
import Testing
import TrailClient

@testable import TrailMCP

/// J3 through MCP: `scroll` takes the input tools' query and reaches the client's scroll;
/// the input tools take `scrollIntoView`.
@Suite("TrailMCP scroll tool")
struct TrailMCPScrollToolTests {
    private static let deviceID = "ios:simulator-1"
    private static let applicationID = "com.example.Sample"

    @Test("until, within, direction and the limits reach one agent scroll")
    func dispatchesScroll() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in Self.result(for: scroll) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(Self.definition(client: client))

        let result = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "applicationId": .string(Self.applicationID),
            "until": ["query": ["label": "Pagar", "role": "button"], "until": "appears"],
            "direction": "down",
            "within": ["accessibilityIdentifier": "feed"],
            "maxSwipes": 6,
            "timeoutMs": 8_000,
        ])

        #expect(result.isError == false)
        let structured = try #require(result.structuredContent?.objectValue)
        #expect(structured["swipes"] == 3)
        #expect(structured["direction"] == "down")
        #expect(structured["reachedEnd"] == false)
        #expect(structured["element"]?.objectValue == ["state": "present"])
        #expect(Set(structured.keys) == ["swipes", "direction", "reachedEnd", "element"])
        let schema = try #require(definition.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: .object(structured), against: schema) == [])
        #expect(await client.invocations.isEmpty)

        let scrolls = await client.scrolls
        let scroll = try #require(scrolls.first)
        #expect(scrolls.count == 1)
        #expect(scroll.deviceID == Self.deviceID)
        #expect(scroll.request.applicationID == Self.applicationID)
        #expect(scroll.request.until?.until == .appears)
        #expect(scroll.request.until?.query.label == "Pagar")
        #expect(scroll.request.until?.query.role == .button)
        #expect(scroll.request.direction == .down)
        #expect(scroll.request.within?.accessibilityIdentifier == "feed")
        #expect(scroll.request.maxSwipes == 6)
        #expect(scroll.request.timeoutMilliseconds == 8_000)
    }

    @Test("brief carries the screen as lines; format full carries its elements")
    func briefScreen() async throws {
        let client = FakeTrailMCPClient(handlers: Self.budgetHandlers())
        let definition = try #require(Self.definition(client: client))
        let schema = try #require(definition.tool.outputSchema)

        let compact = try await definition.handler(["deviceId": .string(Self.deviceID)])
        let compactOutput = try #require(compact.structuredContent)
        let compactScreen = try #require(compactOutput.objectValue?["screen"]?.objectValue)
        #expect(compactScreen["lines"]?.arrayValue?.isEmpty == false)
        #expect(compactScreen["elements"] == nil)
        #expect(TrailMCPSchemaConformance.violations(of: compactOutput, against: schema) == [])

        let full = try await definition.handler(["deviceId": .string(Self.deviceID), "format": "full"])
        let fullOutput = try #require(full.structuredContent)
        let fullScreen = try #require(fullOutput.objectValue?["screen"]?.objectValue)
        #expect(fullScreen["lines"] == nil)
        #expect(fullScreen["elements"]?.arrayValue?.isEmpty == false)
        #expect(TrailMCPSchemaConformance.violations(of: fullOutput, against: schema) == [])
    }

    @Test("without a target the brief has no element")
    func briefWithoutTarget() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in
            ScrollResult(
                deviceID: scroll.deviceID,
                applicationID: Self.applicationID,
                scroll: ScrollOutcome(swipes: 1, direction: .down, containerID: "node-4", reachedEnd: true),
                metadata: ResponseMetadata(protocolVersion: .current, correlationID: "correlation-scroll")
            )
        }
        let definition = try #require(Self.definition(client: FakeTrailMCPClient(handlers: handlers)))

        let output = try #require(
            await definition.handler(["deviceId": .string(Self.deviceID)]).structuredContent
        )

        #expect(Set(try #require(output.objectValue).keys) == ["swipes", "direction", "reachedEnd"])
        #expect(output.objectValue?["reachedEnd"] == true)
    }

    @Test("detail is not an accepted argument")
    func detailIsRejected() async throws {
        let definition = try #require(Self.definition(client: FakeTrailMCPClient()))
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(["deviceId": .string(Self.deviceID), "detail": "full"])
        }
    }

    private static func budgetHandlers() -> FakeTrailMCPClient.Handlers {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in
            TrailMCPBudgetFixtures.scrollResult(deviceID: scroll.deviceID, applicationID: applicationID)
        }
        return handlers
    }

    @Test("no arguments scroll one page with the defaults")
    func defaults() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in Self.result(for: scroll) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(Self.definition(client: client))

        _ = try await definition.handler(["deviceId": .string(Self.deviceID)])

        let scroll = try #require(await client.scrolls.first)
        #expect(scroll.request.until == nil)
        #expect(scroll.request.within == nil)
        #expect(scroll.request.direction == .auto)
        #expect(scroll.request.maxSwipes == ScrollLimits.defaultMaxSwipes)
        #expect(scroll.request.timeoutMilliseconds == ScrollLimits.defaultTimeoutMilliseconds)
    }

    @Test("a target text with no until means hasText; a target alone means actionable")
    func untilDefaults() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in Self.result(for: scroll) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(Self.definition(client: client))

        _ = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "until": ["query": ["value": "Total"]],
        ])
        _ = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "until": ["query": ["value": "Total"], "text": "R$ 10"],
        ])

        let scrolls = await client.scrolls
        #expect(scrolls.map { $0.request.until?.until } == [.actionable, .hasText])
    }

    @Test("unknown keys, a disappears condition and out-of-range limits are refused")
    func refusesBadArguments() async throws {
        let definition = try #require(Self.definition(client: FakeTrailMCPClient()))
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(["deviceId": .string(Self.deviceID), "swipes": 3])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "deviceId": .string(Self.deviceID),
                "until": ["query": ["value": "Go", "nope": true]],
            ])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler([
                "deviceId": .string(Self.deviceID),
                "within": ["value": "Feed", "nope": true],
            ])
        }
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler([
                "deviceId": .string(Self.deviceID),
                "until": ["query": ["value": "Go"], "until": "disappears"],
            ])
        }
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(["deviceId": .string(Self.deviceID), "maxSwipes": 0])
        }
    }

    @Test("the tool is registered in the basic toolset and offers the documented arguments")
    func registrationAndSchema() throws {
        let definition = try #require(Self.definition(client: FakeTrailMCPClient()))
        #expect(definition.tool.name == "scroll")
        #expect(TrailToolset.basic.toolNames.contains("scroll"))
        #expect(TrailSkill.cliCommands["scroll"] == "trail scroll")

        let properties = try #require(definition.tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(Set(properties.keys) == [
            "deviceId", "applicationId", "until", "direction", "within", "maxSwipes", "timeoutMs", "format",
            "expectScreenReader",
        ])
        let direction = try #require(properties["direction"]?.objectValue?["enum"]?.arrayValue)
        #expect(direction == ["auto", "up", "down", "left", "right"])
        let until = try #require(
            properties["until"]?.objectValue?["properties"]?.objectValue?["until"]?.objectValue?["enum"]?.arrayValue
        )
        #expect(until == ["appears", "actionable", "hasText"])
    }

    @Test("the input tools take scrollIntoView and forwards it; absent means false")
    func inputScrollIntoView() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in Self.receipt() }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(legacyInputDefinitions(client: client, environmentDeviceID: nil).first)
        let action: Value = .object([
            "scope": "element",
            "kind": "tap",
            "application": ["kind": "identifier", "identifier": .string(Self.applicationID)],
            "query": ["value": "Pagar"],
        ])

        _ = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "action": action,
            "scrollIntoView": true,
        ])
        _ = try await definition.handler([
            "deviceId": .string(Self.deviceID),
            "action": action,
        ])

        let flags = await client.invocations.compactMap { invocation -> Bool? in
            if case let .performInput(_, _, _, _, scrollIntoView) = invocation { scrollIntoView } else { nil }
        }
        #expect(flags == [true, false])
        let properties = try #require(definition.tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(properties["scrollIntoView"]?.objectValue?["type"] == "boolean")
    }

    private static func definition(client: any TrailMCPClient) -> TrailMCPToolDefinition? {
        ScrollTool.definitions(client: client, environmentDeviceID: nil).first
    }

    private static func result(for scroll: FakeScroll) -> ScrollResult {
        ScrollResult(
            deviceID: scroll.deviceID,
            applicationID: scroll.request.applicationID ?? applicationID,
            scroll: ScrollOutcome(swipes: 3, direction: .down, containerID: "node-4", reachedEnd: false),
            element: ElementWaitOutcome(
                until: scroll.request.until?.until ?? .actionable,
                satisfied: true,
                state: .present,
                matchedBy: .exact,
                candidateCount: 1
            ),
            screenReader: ScreenReaderState(enabled: true, reader: .voiceOver),
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "correlation-scroll")
        )
    }

    private static func receipt() -> ActionReceipt {
        ActionReceipt(
            actionID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            deviceID: deviceID,
            sessionID: "session-scroll",
            generation: 1,
            sequence: 1,
            kind: .tap,
            scope: .element,
            outcome: .performed,
            action: .init(kind: .tap, scope: .element),
            resolution: nil,
            timing: .init(
                queueNanoseconds: 1,
                resolutionNanoseconds: 1,
                dispatchNanoseconds: 1,
                totalNanoseconds: 3
            ),
            scroll: ScrollOutcome(swipes: 2, direction: .down, containerID: "node-2", reachedEnd: false),
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "correlation-input")
        )
    }
}
