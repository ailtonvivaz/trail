import MCP
import Testing
import TrailClient

@testable import TrailMCP

private let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-mcp-rn")

private func connectedStatus(deviceID: String, applicationID: String) -> ReactNativeStatus {
    ReactNativeStatus(
        deviceID: deviceID,
        applicationID: applicationID,
        state: .connected,
        metro: "127.0.0.1:8081",
        target: ReactNativeStatusTarget(
            id: "4a97-1", deviceName: "iPhone 17 Pro",
            capabilities: ReactNativeTargetCapabilities(supportsMultipleDebuggers: true, nativePageReloads: true),
            reactNativeVersion: "0.86.0"
        ),
        metadata: metadata
    )
}

@Suite("TrailMCP React Native tool")
struct TrailMCPReactNativeToolTests {
    @Test("connect reconnects once and answers the status, in the closed schema")
    func connectConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.reconnectReactNative = { deviceID, applicationID in
            connectedStatus(deviceID: deviceID, applicationID: applicationID)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(ReactNativeTool.definitions(client: client, environmentDeviceID: nil).routed)
        let result = try await definition.handler([
            "operation": "connect", "deviceId": "ios:sample", "applicationId": "com.trail.sample",
        ])
        #expect(result.isError == false)
        #expect(await client.invocations == [.reconnectReactNative(deviceID: "ios:sample", applicationID: "com.trail.sample")])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }

    @Test("status dispatches once and its output, optional fields included, fits the closed schema")
    func statusConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.reactNativeStatus = { deviceID, applicationID in
            connectedStatus(deviceID: deviceID, applicationID: applicationID)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            ReactNativeTool.definitions(client: client, environmentDeviceID: nil).routed
        )
        let result = try await definition.handler([
            "operation": "status", "deviceId": "ios:sample", "applicationId": "com.trail.sample",
        ])
        #expect(result.isError == false)
        #expect(await client.invocations == [.reactNativeStatus(deviceID: "ios:sample", applicationID: "com.trail.sample")])
        let output = try #require(result.structuredContent)
        #expect(output.objectValue?["state"] == .string("connected"))
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }

    @Test("rejects unknown fields before dispatch")
    func rejectsUnknownFields() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(ReactNativeTool.definitions(client: client, environmentDeviceID: nil).routed)
        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(["operation": "status", "applicationId": "a", "eval": "1"])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("a JavaScript traffic reports its source and inspector inside the closed traffic schema")
    func javascriptTrafficConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.networkTrafficState = { deviceID in
            NetworkTrafficState(
                deviceID: deviceID, lifecycle: .intercepting, trafficID: "t", applicationID: "com.trail.sample",
                sessionID: "s", generation: 1, mechanism: "react-native-inspector", requiresRelaunch: false,
                verified: true, reason: "react-native-inspector-reconnecting", source: .javascript,
                inspector: NetworkTrafficInspector(endpoint: "127.0.0.1:8081", targetID: "4a97-1", reactNativeVersion: "0.86.0"),
                metadata: metadata
            )
        }
        let definition = try #require(
            NetworkTrafficTool.definitions(client: FakeTrailMCPClient(handlers: handlers), environmentDeviceID: nil).routed
        )
        let output = try #require(try await definition.handler(["operation": "state", "deviceId": "ios:sample"]).structuredContent)
        #expect(output.objectValue?["source"] == .string("javascript"))
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }
}
