import Foundation
import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("capture settings")
struct TrailMCPCaptureSettingsToolTests {
    @Test("get reads; set changes only what it names; answers inside its schema")
    func readsAndChanges() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let definitions = CaptureSettingsTool.definitions(client: client)
        let getter = try #require(definitions.first { $0.tool.name == "get_capture_settings" })
        let tool = try #require(definitions.first { $0.tool.name == "set_capture_settings" })
        #expect(getter.tool.annotations.readOnlyHint == true)
        #expect(tool.tool.annotations.destructiveHint == false)
        let schema = try #require(tool.tool.outputSchema)

        let read = try await getter.handler([:])
        let readOutput = try #require(read.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: readOutput, against: schema) == [])
        #expect(readOutput.objectValue?["deviceSound"]?.boolValue == false)

        let changed = try await tool.handler(["deviceSound": true])
        let changedOutput = try #require(changed.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: changedOutput, against: schema) == [])
        #expect(changedOutput.objectValue?["deviceSound"]?.boolValue == true)

        #expect(await client.invocations == [
            .captureSettings,
            .changeCaptureSettings(recordsDeviceSound: true, soundReminderSuppressed: nil),
        ])
    }

    @Test("an unknown argument or an empty change is refused before anything changes")
    func refusesBadArguments() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let tool = try #require(
            CaptureSettingsTool.definitions(client: client).first { $0.tool.name == "set_capture_settings" }
        )
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["sound": true])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler([:])
        }
        #expect(await client.invocations.isEmpty)
    }
}
