import Foundation
import Testing
import TrailAPITypes
import TrailCoreAPI
@testable import TrailClient

@Suite("TrailClient device control mapping and guidance")
struct DeviceControlClientTests {
    @Test("DeviceDrivers decodes optional controller alongside drivers")
    func deviceDriversDecodesController() throws {
        let controllerWire = TrailCoreAPI.Components.Schemas.DeviceDriver(
            client: .init(kind: .mcp, instanceId: "mcp-claude", name: "Claude Code"),
            active: true,
            sinceMonotonicNanoseconds: 42
        )
        let response = TrailCoreAPI.Components.Schemas.DeviceDriversResponse(
            deviceId: "ios-simulator:CTRL-1",
            drivers: [controllerWire],
            controller: controllerWire
        )
        let mapped = try GeneratedModelMapper.deviceDrivers(response)
        #expect(mapped == DeviceDrivers(
            deviceID: "ios-simulator:CTRL-1",
            drivers: [
                DeviceDriver(
                    client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-claude", name: "Claude Code"),
                    active: true,
                    sinceMonotonicNanoseconds: 42
                ),
            ],
            controller: DeviceDriver(
                client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-claude", name: "Claude Code"),
                active: true,
                sinceMonotonicNanoseconds: 42
            )
        ))
    }

    @Test("DeviceControlState and DeviceControlReleaseReceipt preserve controller and metadata")
    func deviceControlAndReleaseMapping() throws {
        let metadata = TrailCoreAPI.Components.Schemas.ResponseMetadata(
            protocolVersion: .init(major: 0, minor: 1),
            correlationId: "corr-ctrl"
        )
        let controllerWire = TrailCoreAPI.Components.Schemas.DeviceDriver(
            client: .init(kind: .cli, instanceId: "cli-codex", name: "Codex"),
            active: false,
            sinceMonotonicNanoseconds: 100
        )

        let control = try GeneratedModelMapper.deviceControl(
            .init(deviceId: "ios-simulator:CTRL-1", controller: controllerWire, metadata: metadata)
        )
        #expect(control.deviceID == "ios-simulator:CTRL-1")
        #expect(control.controller?.client == TrailClientAuthor(kind: .cli, instanceID: "cli-codex", name: "Codex"))
        #expect(control.controller?.active == false)
        #expect(control.metadata.correlationID == "corr-ctrl")

        let release = try GeneratedModelMapper.deviceControlRelease(
            .init(
                deviceId: "ios-simulator:CTRL-1",
                released: true,
                previousController: controllerWire,
                metadata: metadata
            )
        )
        #expect(release.deviceID == "ios-simulator:CTRL-1")
        #expect(release.released == true)
        #expect(release.previousController?.client.name == "Codex")
    }

    @Test("deviceControlConflict guidance names the holder and suggests CLI/MCP release commands")
    func deviceControlConflictGuidance() {
        let error = TrailClientError(
            code: .deviceControlConflict,
            message: "Device is controlled by Claude Code.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: "ios-simulator:CTRL-1"),
                .init(key: "holderName", value: "Claude Code"),
                .init(key: "holderInstanceId", value: "mcp-claude"),
            ]
        )
        let cliGuidance = TrailClientErrorGuidance.text(for: error, surface: .cli)
        #expect(cliGuidance?.contains("Claude Code") == true)
        #expect(cliGuidance?.contains("trail devices control release") == true)

        let mcpGuidance = TrailClientErrorGuidance.text(for: error, surface: .mcp)
        #expect(mcpGuidance?.contains("Claude Code") == true)
        #expect(mcpGuidance?.contains("release_device_control") == true)
    }
}
