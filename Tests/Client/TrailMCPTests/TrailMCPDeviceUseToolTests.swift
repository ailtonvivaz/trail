import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP device use tool")
struct TrailMCPDeviceUseToolTests {
    private static let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "mcp-use-test")

    private func tool(client: FakeTrailMCPClient) throws -> TrailMCPToolDefinition {
        try #require(DeviceUseTool.definitions(client: client).routed)
    }

    @Test("release_device and take_over_device are destructive; use_device is not")
    func annotations() throws {
        let definitions = DeviceUseTool.definitions(client: FakeTrailMCPClient())
        #expect(definitions.map(\.tool.name) == ["use_device", "release_device", "take_over_device"])
        let use = try #require(definitions.named("use_device")).tool
        #expect(use.annotations.readOnlyHint == false)
        #expect(use.annotations.destructiveHint == false)
        let release = try #require(definitions.named("release_device")).tool
        #expect(release.annotations.destructiveHint == true)
        #expect(release.annotations.idempotentHint == true)
        #expect(release.description?.contains("interrupts") == true)
        let takeOver = try #require(definitions.named("take_over_device")).tool
        #expect(takeOver.annotations.destructiveHint == true)
        #expect(takeOver.annotations.idempotentHint == false)
    }

    @Test("take_over asks the other Trail to let the device go and names who had it")
    func takeOver() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.takeOverDevice = { deviceID in
            DeviceTakeOverReceipt(
                deviceID: deviceID,
                previousHolder: TrailDeviceHolder(
                    processID: 42,
                    dataHome: "/tmp/other-trail",
                    executable: nil,
                    buildIdentity: nil,
                    sinceMilliseconds: 1
                ),
                metadata: Self.metadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try tool(client: client)

        let result = try await definition.handler(["operation": "take_over", "deviceId": "ios-device:0001"])

        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        #expect(output.objectValue?["previousHolder"]?.objectValue?["dataHome"] == "/tmp/other-trail")
        #expect(await client.invocations == [.takeOverDevice(deviceID: "ios-device:0001")])
    }

    @Test("use asks the client to use the device and returns its usage")
    func use() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.useDevice = { deviceID in
            DeviceUseReceipt(
                deviceID: deviceID,
                usage: DeviceUsage(state: .inUse, requested: true),
                metadata: Self.metadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try tool(client: client)

        let result = try await definition.handler(["operation": "use", "deviceId": "ios-device:0001"])

        #expect(result.isError != true)
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        #expect(output.objectValue?["usage"]?.objectValue?["state"] == "inUse")
        #expect(await client.invocations == [.useDevice(deviceID: "ios-device:0001")])
    }

    @Test("release stops using the device and says whether anything was released")
    func release() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.releaseDevice = { deviceID in
            DeviceUseReleaseReceipt(deviceID: deviceID, released: true, metadata: Self.metadata)
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try tool(client: client)

        let result = try await definition.handler(["operation": "release", "deviceId": "ios-device:0001"])

        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        #expect(output.objectValue?["released"] == true)
        #expect(await client.invocations == [.releaseDevice(deviceID: "ios-device:0001")])
    }

    @Test("a missing device or an unknown operation is refused before any client call")
    func invalidArguments() async throws {
        let client = FakeTrailMCPClient()
        let definition = try tool(client: client)

        await #expect(throws: (any Error).self) { try await definition.handler(["operation": "use"]) }
        await #expect(throws: (any Error).self) {
            try await definition.handler(["operation": "toggle", "deviceId": "ios-device:0001"])
        }
        #expect(await client.invocations.isEmpty)
    }
}
