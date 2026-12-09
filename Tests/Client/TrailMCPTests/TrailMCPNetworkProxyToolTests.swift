import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP network proxy tool")
struct TrailMCPNetworkProxyToolTests {
    @Test(
        "dispatches every network proxy operation exactly once",
        arguments: ProxyOperationCase.allCases)
    fileprivate func dispatchesEveryOperation(_ testCase: ProxyOperationCase) async throws {
        let client = makeProxyClient()
        let definition = try #require(makeProxyDefinition(client: client))
        let expectedInvocation = try testCase.expectedInvocation

        let result = try await definition.handler(testCase.arguments)

        #expect(result.isError == false)
        #expect(result.structuredContent?.objectValue?[testCase.resultKey] == testCase.resultValue)
        #expect(await client.invocations == [expectedInvocation])
    }

    @Test(
        "every output conforms to the closed output schema",
        arguments: ProxyOperationCase.allCases)
    fileprivate func outputConformsToSchema(_ testCase: ProxyOperationCase) async throws {
        let definition = try #require(makeProxyDefinition(client: makeProxyClient()))

        let output = try #require(try await definition.handler(testCase.arguments).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("configure defaults the host and preserves the domain certificate path")
    func configureDefaultsHost() async throws {
        let client = makeProxyClient()
        let definition = try #require(
            NetworkProxyTool.definitions(
                client: client,
                environmentDeviceID: proxyEnvironmentDeviceID
            ).routed)
        let expectedConfiguration = try NetworkProxyConfiguration(
            port: 19_421,
            caCertificatePath: proxyCertificatePath,
            trafficID: proxyTrafficID,
            applicationID: proxyApplicationID
        )

        _ = try await definition.handler([
            "operation": "configure",
            "configuration": .object([
                "port": 19_421,
                "caCertificatePath": .string(proxyCertificatePath),
                "trafficId": .string(proxyTrafficID),
                "applicationId": .string(proxyApplicationID),
            ]),
        ])

        #expect(
            await client.invocations == [
                .configureNetworkProxy(
                    deviceID: proxyEnvironmentDeviceID,
                    configuration: expectedConfiguration
                )
            ])
    }

    @Test("omitted device uses the daemon automatic selector without preflight")
    func automaticSelectorAvoidsPreflight() async throws {
        let client = makeProxyClient()
        let definition = try #require(makeProxyDefinition(client: client))

        _ = try await definition.handler(["operation": "clear"])

        #expect(
            await client.invocations == [
                .clearNetworkProxy(deviceID: "@started")
            ])
    }

    @Test(
        "rejects unknown operations and fields before dispatch",
        arguments: InvalidProxyCase.allCases)
    fileprivate func rejectsUnknownArguments(_ invalid: InvalidProxyCase) async throws {
        let client = makeProxyClient()
        let definition = try #require(makeProxyDefinition(client: client))

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises closed variants, an exact result union, and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try #require(
            NetworkProxyTool.unsplitDefinitions(client: makeProxyClient(), environmentDeviceID: nil).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let inputBranches = try #require(input["oneOf"]?.arrayValue)
        let configureBranch = try #require(inputBranches.first?.objectValue)
        let configureProperties = try #require(configureBranch["properties"]?.objectValue)
        let configuration = try #require(configureProperties["configuration"]?.objectValue)
        let configurationProperties = try #require(configuration["properties"]?.objectValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(inputBranches.count == 3)
        #expect(inputBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
        #expect(configuration["additionalProperties"] == false)
        #expect(configurationProperties["caCertificatePath"] != nil)
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 3)
        #expect(outputBranches.allSatisfy { $0.objectValue?["additionalProperties"] == false })
    }
}

private enum ProxyOperationCase: String, CaseIterable, Sendable {
    case configure
    case clear
    case probe

    var arguments: [String: Value] {
        switch self {
        case .configure:
            [
                "operation": "configure",
                "deviceId": .string(proxyDeviceID),
                "configuration": .object([
                    "host": "10.0.2.2",
                    "port": 19_421,
                    "caCertificatePath": .string(proxyCertificatePath),
                    "trafficId": .string(proxyTrafficID),
                    "applicationId": .string(proxyApplicationID),
                ]),
            ]
        case .clear:
            ["operation": "clear", "deviceId": .string(proxyDeviceID)]
        case .probe:
            [
                "operation": "probe",
                "deviceId": .string(proxyDeviceID),
                "trafficId": .string(proxyTrafficID),
                "applicationId": .string(proxyApplicationID),
            ]
        }
    }

    var expectedInvocation: FakeTrailMCPClient.Invocation {
        get throws {
            switch self {
            case .configure:
                .configureNetworkProxy(
                    deviceID: proxyDeviceID,
                    configuration: try NetworkProxyConfiguration(
                        host: "10.0.2.2",
                        port: 19_421,
                        caCertificatePath: proxyCertificatePath,
                        trafficID: proxyTrafficID,
                        applicationID: proxyApplicationID
                    )
                )
            case .clear:
                .clearNetworkProxy(deviceID: proxyDeviceID)
            case .probe:
                .probeNetworkProxy(
                    deviceID: proxyDeviceID,
                    trafficID: proxyTrafficID,
                    applicationID: proxyApplicationID
                )
            }
        }
    }

    var resultKey: String {
        switch self {
        case .configure: "proxy"
        case .clear: "cleared"
        case .probe: "verified"
        }
    }

    var resultValue: Value {
        switch self {
        case .configure: "127.0.0.1:19421"
        case .clear, .probe: true
        }
    }
}

private enum InvalidProxyCase: String, CaseIterable, Sendable {
    case unknownOperation
    case unknownTopLevelField
    case unknownNestedField
    case fieldFromAnotherVariant

    var arguments: [String: Value] {
        switch self {
        case .unknownOperation:
            ["operation": "inspect"]
        case .unknownTopLevelField:
            ["operation": "clear", "token": "must-not-pass"]
        case .unknownNestedField:
            [
                "operation": "configure",
                "configuration": .object([
                    "port": 19_421,
                    "trafficId": .string(proxyTrafficID),
                    "applicationId": .string(proxyApplicationID),
                    "token": "must-not-pass",
                ]),
            ]
        case .fieldFromAnotherVariant:
            [
                "operation": "clear",
                "trafficId": .string(proxyTrafficID),
            ]
        }
    }
}

private func makeProxyDefinition(
    client: any TrailMCPClient
) -> TrailMCPToolDefinition? {
    NetworkProxyTool.definitions(client: client, environmentDeviceID: nil).routed
}

private func makeProxyClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.configureNetworkProxy = { _, _ in try proxyConfigurationResult() }
    handlers.clearNetworkProxy = { _ in try proxyClearResult() }
    handlers.probeNetworkProxy = { _, _, _ in try proxyProbeResult() }
    return FakeTrailMCPClient(handlers: handlers)
}

private func proxyConfigurationResult() throws -> NetworkProxyConfigurationResult {
    try decodeProxyResult(
        [
            "deviceId": .string(proxyDeviceID),
            "sessionId": "session-proxy",
            "generation": 3,
            "proxy": "127.0.0.1:19421",
            "mechanism": "trail-hooks",
            "caInstalled": true,
            "requiresRelaunch": false,
        ],
        as: NetworkProxyConfigurationResult.self
    )
}

private func proxyClearResult() throws -> NetworkProxyClearResult {
    try decodeProxyResult(
        [
            "deviceId": .string(proxyDeviceID),
            "sessionId": "session-proxy",
            "generation": 4,
            "cleared": true,
        ],
        as: NetworkProxyClearResult.self
    )
}

private func proxyProbeResult() throws -> NetworkProxyProbeResult {
    try decodeProxyResult(
        [
            "deviceId": .string(proxyDeviceID),
            "sessionId": "session-proxy",
            "generation": 3,
            "verified": true,
            "trafficId": .string(proxyTrafficID),
            "processId": 42,
            "reason": "Proxy traffic observed.",
        ],
        as: NetworkProxyProbeResult.self
    )
}

private func decodeProxyResult<Result: Decodable>(
    _ fields: [String: Value],
    as type: Result.Type
) throws -> Result {
    var fields = fields
    fields["metadata"] = try Value(proxyMetadata)
    let encoded = try JSONEncoder().encode(Value.object(fields))
    return try JSONDecoder().decode(type, from: encoded)
}

private let proxyDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let proxyEnvironmentDeviceID = "ios-simulator:environment"
private let proxyApplicationID = "com.example.Sample"
private let proxyTrafficID = "traffic-mcp-proxy"
private let proxyCertificatePath = "/private/tmp/trail-ca.pem"
private let proxyMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "correlation-mcp-proxy"
)
