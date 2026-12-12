import Foundation
import MCP
import Synchronization
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

@Suite("TrailMCP device control tools", .timeLimit(.minutes(1)))
struct TrailMCPDeviceControlToolTests {
    private static let metadata = TrailMCPConformanceFixtures.metadata

    private static func definitions(_ handlers: FakeTrailMCPClient.Handlers) -> [String: TrailMCPToolDefinition] {
        Dictionary(
            uniqueKeysWithValues: DeviceControlTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios-simulator:SIM-1"
            ).map { ($0.tool.name, $0) }
        )
    }

    @Test("get_device_control is read-only and reports free or controlled state")
    func readDeviceControl() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.deviceControl = { deviceID in
            DeviceControlState(
                deviceID: deviceID,
                controller: DeviceDriver(
                    client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-claude", name: "Claude Code"),
                    active: true,
                    sinceMonotonicNanoseconds: 9
                ),
                metadata: Self.metadata
            )
        }
        let tools = Self.definitions(handlers)
        let getTool = try #require(tools["get_device_control"])
        #expect(getTool.tool.annotations.readOnlyHint == true)
        #expect(getTool.tool.annotations.destructiveHint == false)

        let result = try await getTool.handler([:])
        #expect(result.isError != true)
        #expect(result.structuredContent?.objectValue?["deviceId"] == "ios-simulator:SIM-1")
        let controller = try #require(result.structuredContent?.objectValue?["controller"]?.objectValue)
        #expect(controller["active"] == .bool(true))
    }

    @Test("release_device_control is interrupting, reversible-confirmed, and clears control")
    func releaseDeviceControl() async throws {
        let released = Mutex<[String]>([])
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.releaseDeviceControl = { deviceID in
            released.withLock { $0.append(deviceID) }
            return DeviceControlReleaseReceipt(
                deviceID: deviceID,
                released: true,
                previousController: DeviceDriver(
                    client: TrailClientAuthor(kind: .cli, instanceID: "cli-codex", name: "Codex"),
                    active: false,
                    sinceMonotonicNanoseconds: 4
                ),
                metadata: Self.metadata
            )
        }
        let tools = Self.definitions(handlers)
        let releaseTool = try #require(tools["release_device_control"])
        #expect(releaseTool.tool.annotations.readOnlyHint == false)
        #expect(releaseTool.tool.annotations.destructiveHint == true)
        #expect(releaseTool.tool.annotations.idempotentHint == true)
        #expect(TrailMCPHumanInput.confirmedTools.contains("release_device_control"))
        #expect(TrailMCPHumanInput.reversibleConfirmedTools.contains("release_device_control"))

        let summary = TrailMCPHumanInput.summary(
            tool: releaseTool.tool,
            arguments: ["deviceId": "ios-simulator:SIM-1"]
        )
        #expect(summary.contains("ios-simulator:SIM-1"))
        #expect(!summary.contains("cannot be undone"))

        let result = try await releaseTool.handler(["deviceId": "ios-simulator:SIM-2"])
        #expect(result.isError != true)
        #expect(released.withLock { $0 } == ["ios-simulator:SIM-2"])
        #expect(result.structuredContent?.objectValue?["released"] == .bool(true))
    }

    @Test("device control tools live in the device toolset and stay out of basic/alwaysLoad")
    func toolsetPlacement() {
        #expect(TrailToolset.device.toolNames.contains("get_device_control"))
        #expect(TrailToolset.device.toolNames.contains("release_device_control"))
        #expect(!TrailToolset.basic.toolNames.contains("get_device_control"))
        #expect(!TrailToolset.basic.toolNames.contains("release_device_control"))
        #expect(!TrailMCPToolCatalog.alwaysLoadToolNames.contains("get_device_control"))
        #expect(!TrailMCPToolCatalog.alwaysLoadToolNames.contains("release_device_control"))
    }
}
