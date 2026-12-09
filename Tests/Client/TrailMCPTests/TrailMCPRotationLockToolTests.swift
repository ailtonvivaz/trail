import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP rotation lock tool")
struct TrailMCPRotationLockToolTests {
    @Test("status and set dispatch once and share one output shape that conforms to its schema")
    func dispatch() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.deviceRotationLock = { deviceID in
            DeviceRotationLockResult(
                deviceID: deviceID, sessionID: "session-rotation", generation: 2,
                state: DeviceRotationLockState(automatic: false, changedByTrail: true, lockedTurns: 1),
                metadata: rotationMetadata
            )
        }
        handlers.setDeviceRotationLock = { deviceID, automatic in
            DeviceRotationLockResult(
                deviceID: deviceID, sessionID: "session-rotation", generation: 2,
                state: DeviceRotationLockState(
                    automatic: automatic, changedByTrail: !automatic, lockedTurns: automatic ? nil : 0
                ),
                metadata: rotationMetadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            RotationLockTool.definitions(client: client, environmentDeviceID: rotationDeviceID).routed
        )
        let schema = try #require(definition.tool.outputSchema)

        let status = try await definition.handler(["operation": "status"])
        let auto = try await definition.handler(["operation": "set", "automatic": true])
        let lock = try await definition.handler(["operation": "set", "automatic": false])

        let statusState = try #require(status.structuredContent?.objectValue?["state"]?.objectValue)
        #expect(statusState["automatic"] == false)
        #expect(statusState["changedByTrail"] == true)
        #expect(statusState["lockedTurns"] == 1)
        let autoState = try #require(auto.structuredContent?.objectValue?["state"]?.objectValue)
        #expect(autoState["automatic"] == true)
        #expect(autoState["lockedTurns"] == nil)
        for result in [status, auto, lock] {
            let output = try #require(result.structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
        #expect(
            await client.invocations == [
                .deviceRotationLock(deviceID: rotationDeviceID),
                .setDeviceRotationLock(deviceID: rotationDeviceID, automatic: true),
                .setDeviceRotationLock(deviceID: rotationDeviceID, automatic: false),
            ])
    }

    @Test("set needs automatic and status takes none")
    func rejectsBadArguments() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            RotationLockTool.definitions(client: client, environmentDeviceID: rotationDeviceID).routed
        )
        for arguments: [String: Value] in [
            ["operation": "set"],
            ["operation": "set", "automatic": "yes"],
            ["operation": "status", "automatic": true],
            ["operation": "lock"],
        ] {
            await #expect(throws: (any Error).self) { _ = try await definition.handler(arguments) }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("is published as an honest read-only info tool and a mutating tool")
    func catalog() {
        let tools = RotationLockTool.definitions(
            client: FakeTrailMCPClient(), environmentDeviceID: nil
        ).map(\.tool)
        #expect(tools.map(\.name) == ["get_rotation_lock", "set_rotation_lock"])
        #expect(tools[0].annotations.readOnlyHint == true)
        #expect(tools[1].annotations.readOnlyHint == false)
        #expect(tools[1].annotations.destructiveHint == false)
        // The descriptions are English: no Android UI label in another language.
        for tool in tools {
            #expect(tool.description?.contains("Girar") != true, "\(tool.name)")
        }
    }
}

private let rotationDeviceID = "android-device:pixel"
private let rotationMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-rotation-test"
)
