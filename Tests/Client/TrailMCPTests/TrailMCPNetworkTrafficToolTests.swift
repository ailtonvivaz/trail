import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP network traffic tool")
struct TrailMCPNetworkTrafficToolTests {
    @Test(
        "dispatches every network traffic operation exactly once",
        arguments: TrafficOperationCase.allCases)
    fileprivate func dispatchesEveryOperation(_ testCase: TrafficOperationCase) async throws {
        let client = makeTrafficClient()
        let definition = try #require(makeTrafficDefinition(client: client))

        let result = try await definition.handler(testCase.arguments)

        #expect(result.isError == false)
        #expect(
            result.structuredContent?.objectValue?["lifecycle"]
                == .string(testCase.lifecycle.rawValue)
        )
        #expect(await client.invocations == [testCase.expectedInvocation])
    }

    @Test(
        "every output conforms to the closed output schema",
        arguments: TrafficOperationCase.allCases)
    fileprivate func outputConformsToSchema(_ testCase: TrafficOperationCase) async throws {
        let definition = try #require(makeTrafficDefinition(client: makeTrafficClient()))

        let output = try #require(try await definition.handler(testCase.arguments).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("start leaves traffic identity generation to the daemon and avoids preflight")
    func startDefaultsTrafficIdentity() async throws {
        let client = makeTrafficClient()
        let definition = try #require(makeTrafficDefinition(client: client))

        _ = try await definition.handler([
            "operation": "start",
            "applicationId": .string(trafficApplicationID),
        ])

        #expect(
            await client.invocations == [
                .startNetworkTraffic(
                    deviceID: "@started",
                    applicationID: trafficApplicationID,
                    trafficID: nil
                )
            ])
    }

    @Test("start forwards relaunch: true to the shared relaunch operation")
    func startForwardsRelaunch() async throws {
        let client = makeTrafficClient()
        let definition = try #require(makeTrafficDefinition(client: client))

        _ = try await definition.handler([
            "operation": "start",
            "applicationId": .string(trafficApplicationID),
            "relaunch": true,
        ])

        #expect(
            await client.invocations == [
                .startNetworkTraffic(
                    deviceID: "@started",
                    applicationID: trafficApplicationID,
                    trafficID: nil,
                    relaunch: true
                )
            ])
    }

    @Test("environment device is selected without a discovery call")
    func environmentSelectorAvoidsPreflight() async throws {
        let client = makeTrafficClient()
        let definition = try #require(
            NetworkTrafficTool.definitions(
                client: client,
                environmentDeviceID: trafficEnvironmentDeviceID
            ).routed)

        _ = try await definition.handler(["operation": "state"])

        #expect(
            await client.invocations == [
                .networkTrafficState(deviceID: trafficEnvironmentDeviceID)
            ])
    }

    @Test(
        "rejects unknown operations and fields before dispatch",
        arguments: InvalidTrafficCase.allCases)
    fileprivate func rejectsUnknownArguments(_ invalid: InvalidTrafficCase) async throws {
        let client = makeTrafficClient()
        let definition = try #require(makeTrafficDefinition(client: client))

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises closed lifecycle variants and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try #require(
            NetworkTrafficTool.unsplitDefinitions(client: makeTrafficClient(), environmentDeviceID: nil).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let inputBranches = try #require(input["oneOf"]?.arrayValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputProperties = try #require(output["properties"]?.objectValue)
        let lifecycleValues = try #require(
            outputProperties["lifecycle"]?.objectValue?["enum"]?.arrayValue
        )

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(inputBranches.count == 3)
        #expect(inputBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(output["additionalProperties"] == false)
        #expect(lifecycleValues == NetworkTrafficLifecycle.allCases.map { .string($0.rawValue) })
    }
}

private enum TrafficOperationCase: String, CaseIterable, Sendable {
    case start
    case state
    case stop

    var arguments: [String: Value] {
        switch self {
        case .start:
            [
                "operation": "start",
                "deviceId": .string(trafficDeviceID),
                "applicationId": .string(trafficApplicationID),
                "trafficId": .string(trafficID),
            ]
        case .state:
            ["operation": "state", "deviceId": .string(trafficDeviceID)]
        case .stop:
            ["operation": "stop", "deviceId": .string(trafficDeviceID)]
        }
    }

    var expectedInvocation: FakeTrailMCPClient.Invocation {
        switch self {
        case .start:
            .startNetworkTraffic(
                deviceID: trafficDeviceID,
                applicationID: trafficApplicationID,
                trafficID: trafficID
            )
        case .state:
            .networkTrafficState(deviceID: trafficDeviceID)
        case .stop:
            .stopNetworkTraffic(deviceID: trafficDeviceID)
        }
    }

    var lifecycle: NetworkTrafficLifecycle {
        switch self {
        case .start: .starting
        case .state: .intercepting
        case .stop: .off
        }
    }
}

private enum InvalidTrafficCase: String, CaseIterable, Sendable {
    case unknownOperation
    case unknownTopLevelField
    case fieldFromAnotherVariant

    var arguments: [String: Value] {
        switch self {
        case .unknownOperation:
            ["operation": "status"]
        case .unknownTopLevelField:
            ["operation": "stop", "token": "must-not-pass"]
        case .fieldFromAnotherVariant:
            [
                "operation": "state",
                "applicationId": .string(trafficApplicationID),
            ]
        }
    }
}

private func makeTrafficDefinition(
    client: any TrailMCPClient
) -> TrailMCPToolDefinition? {
    NetworkTrafficTool.definitions(client: client, environmentDeviceID: nil).routed
}

private func makeTrafficClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.startNetworkTraffic = { _, _, _, _ in trafficState(lifecycle: .starting) }
    handlers.networkTrafficState = { _ in trafficState(lifecycle: .intercepting) }
    handlers.stopNetworkTraffic = { _ in trafficState(lifecycle: .off) }
    return FakeTrailMCPClient(handlers: handlers)
}

private func trafficState(lifecycle: NetworkTrafficLifecycle) -> NetworkTrafficState {
    let isOff = lifecycle == .off
    return NetworkTrafficState(
        deviceID: trafficDeviceID,
        lifecycle: lifecycle,
        trafficID: isOff ? nil : trafficID,
        applicationID: isOff ? nil : trafficApplicationID,
        sessionID: isOff ? nil : "session-traffic",
        generation: isOff ? nil : 7,
        proxy: isOff ? nil : "127.0.0.1:19421",
        mechanism: isOff ? nil : "trail-hooks",
        caInstalled: isOff ? nil : true,
        requiresRelaunch: isOff ? nil : false,
        verified: isOff ? nil : true,
        openConnectionCount: isOff ? 0 : 2,
        reason: isOff ? "Traffic stopped." : "Proxy verified.",
        metadata: trafficMetadata
    )
}

private let trafficDeviceID = "ios-simulator:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
private let trafficEnvironmentDeviceID = "ios-simulator:environment"
private let trafficApplicationID = "com.example.Sample"
private let trafficID = "traffic-mcp-lifecycle"
private let trafficMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-mcp-traffic"
)
