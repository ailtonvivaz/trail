import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("TrailMCP sound output")
struct TrailMCPSoundOutputToolTests {
    @Test("An agent reads its device and changes one thing at a time")
    func dispatch() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.soundOutput = {
            SoundOutputState(
                deviceID: $0, silence: "agent", agentUsing: true, played: true, outputs: [.init(id: "hdmi", name: "Screen")]
            )
        }
        handlers.changeSoundOutput = { deviceID, _ in SoundOutputState(deviceID: deviceID, agentUsing: true, played: true) }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tools = SoundOutputTool.definitions(client: client, environmentDeviceID: "ios:default")
        let get = try #require(tools.first { $0.tool.name == "get_sound_output" })
        let set = try #require(tools.first { $0.tool.name == "set_sound_output" })

        let read = try #require(try await get.handler([:]).structuredContent)
        let changed = try #require(try await set.handler(["deviceId": "ios:one", "muted": false]).structuredContent)

        let schema = try #require(get.tool.outputSchema)
        #expect(read == [
            "deviceId": "ios:default", "heard": false, "silence": "agent", "played": true, "needsDriver": false,
            "output": "system", "outputAvailable": true, "muteForAgents": true, "outputs": [["id": "hdmi", "name": "Screen"]],
        ])
        #expect(changed.objectValue?["heard"] == true)
        #expect(TrailMCPSchemaConformance.violations(of: read, against: schema) == [])
        #expect(TrailMCPSchemaConformance.violations(of: changed, against: schema) == [])
        _ = try await set.handler(["output": "hdmi"])
        _ = try await set.handler(["muteForAgents": false])
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await set.handler(["output": "hdmi", "muted": true]) }
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await set.handler([:]) }
        #expect(await client.invocations == [
            .soundOutput(deviceID: "ios:default"),
            .changeSoundOutput(deviceID: "ios:one", change: .muted(false)),
            .changeSoundOutput(deviceID: "ios:default", change: .output("hdmi")),
            .changeSoundOutput(deviceID: "ios:default", change: .muteForAgents(false)),
        ])
    }

    @Test("Both tools belong with the microphone and name their command")
    func registration() {
        for definition in SoundOutputTool.definitions(client: FakeTrailMCPClient(), environmentDeviceID: nil) {
            #expect(TrailMCPToolsets.toolset(containing: definition.tool.name) == .locationCamera)
            #expect(TrailSkill.cliCommands[definition.tool.name]?.hasPrefix("trail sound") == true)
        }
    }
}
