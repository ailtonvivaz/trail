import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP device preferences tools")
struct TrailMCPDevicePreferencesToolTests {
    private func tool(_ name: String, client: FakeTrailMCPClient) throws -> TrailMCPToolDefinition {
        try #require(DevicePreferencesTool.definitions(client: client).first { $0.tool.name == name })
    }

    @Test("the read tool is read-only and the write tool changes, idempotently, without deleting")
    func annotations() throws {
        let client = FakeTrailMCPClient()
        let info = try tool("get_device_preferences", client: client).tool
        #expect(info.annotations.readOnlyHint == true)
        let write = try tool("set_device_preferences", client: client).tool
        #expect(write.annotations.readOnlyHint == false)
        #expect(write.annotations.destructiveHint == false)
        #expect(write.annotations.idempotentHint == true)
    }

    @Test("info reads the setting and set writes it and returns it as it is now")
    func readAndWrite() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.physicalDevicePreferences = { PhysicalDevicePreferences(turnOnWirelessWhenPlugged: false) }
        handlers.setPhysicalDevicePreferences = { $0 }
        let client = FakeTrailMCPClient(handlers: handlers)

        let info = try tool("get_device_preferences", client: client)
        let read = try await info.handler([:])
        #expect(read.structuredContent?.objectValue?["turnOnWirelessWhenPlugged"] == false)

        let write = try tool("set_device_preferences", client: client)
        let written = try await write.handler(["turnOnWirelessWhenPlugged": true])
        let output = try #require(written.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(write.tool.outputSchema)) == [])
        #expect(output.objectValue?["turnOnWirelessWhenPlugged"] == true)
        #expect(
            await client.invocations == [
                .physicalDevicePreferences,
                .setPhysicalDevicePreferences(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true)),
            ])
    }

    @Test("set needs the boolean and takes nothing else")
    func invalidArguments() async throws {
        let client = FakeTrailMCPClient()
        let write = try tool("set_device_preferences", client: client)
        await #expect(throws: (any Error).self) { try await write.handler([:]) }
        await #expect(throws: (any Error).self) {
            try await write.handler(["turnOnWirelessWhenPlugged": true, "deviceId": "x"])
        }
        #expect(await client.invocations.isEmpty)
    }
}
