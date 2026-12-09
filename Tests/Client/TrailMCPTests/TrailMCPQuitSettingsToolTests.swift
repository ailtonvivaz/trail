import Foundation
import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("quit settings")
struct TrailMCPQuitSettingsToolTests {
    @Test("get reads; set changes only what they name; answers inside its schema")
    func readsAndChanges() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let getter = try #require(QuitSettingsTool.definitions(client: client).first { $0.tool.name == "get_quit_settings" })
        let tool = try #require(QuitSettingsTool.definitions(client: client).first { $0.tool.name == "set_quit_settings" })
        #expect(getter.tool.annotations.readOnlyHint == true)
        #expect(tool.tool.annotations.destructiveHint == false)
        let schema = try #require(tool.tool.outputSchema)

        let read = try await getter.handler([:])
        let readOutput = try #require(read.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: readOutput, against: schema) == [])
        #expect(readOutput.objectValue?["keepInMenuBar"]?.boolValue == true)

        let changed = try await tool.handler([
            "keepInMenuBar": false,
            "devicesOnQuit": .string("shutDown"),
        ])
        let changedOutput = try #require(changed.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: changedOutput, against: schema) == [])
        #expect(changedOutput.objectValue?["devicesOnQuit"]?.stringValue == "shutDown")

        #expect(await client.invocations == [
            .quitSettings,
            .changeQuitSettings(keepInMenuBar: false, devicesOnQuit: .shutDown),
        ])
    }

    @Test("an unknown argument or policy is refused before anything changes")
    func refusesBadArguments() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let tool = try #require(QuitSettingsTool.definitions(client: client).first { $0.tool.name == "set_quit_settings" })
        await #expect(throws: (any Error).self) {
            _ = try await tool.handler(["devicesOnQuit": .string("never")])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["quitNow": true])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler([:])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("the summary says what ⌘Q does and the devices policy")
    func summary() {
        #expect(
            QuitSettingsTool.summary(TrailQuitSettings(keepInMenuBar: false, devicesOnQuit: .keepRunning))
                == "⌘Q quits Trail completely; devices on quit: keepRunning."
        )
    }
}
