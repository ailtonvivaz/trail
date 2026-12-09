import Foundation
import MCP
import Synchronization
import Testing
import TrailInstallation

@testable import TrailMCP

@Suite("command link tools", .timeLimit(.minutes(1)))
struct TrailMCPCommandLinkToolTests {
    private static func definitions(_ handlers: FakeTrailMCPClient.Handlers) -> [String: TrailMCPToolDefinition] {
        Dictionary(
            uniqueKeysWithValues: CommandLinkTool.definitions(client: FakeTrailMCPClient(handlers: handlers))
                .map { ($0.tool.name, $0) }
        )
    }

    private static func report(_ state: String) throws -> TrailCommandLinkReport {
        let data = Data(#"{"state":"\#(state)","directoryOnPath":true,"channel":"app"}"#.utf8)
        return try JSONDecoder().decode(TrailCommandLinkReport.self, from: data)
    }

    @Test("the read tool is read-only and answers the report; the change tool needs the user's yes")
    func readAndChange() async throws {
        let performed = Mutex<[TrailCommandLinkAction]>([])
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.commandLinkReport = { try Self.report("absent") }
        handlers.changeCommandLink = { action in
            performed.withLock { $0.append(action) }
            return try Self.report(action == .remove ? "absent" : "points_here")
        }
        let tools = Self.definitions(handlers)

        let info = try #require(tools["get_command_link"])
        #expect(info.tool.annotations.readOnlyHint == true)
        let read = try await info.handler([:])
        #expect(read.structuredContent?.objectValue?["state"] == "absent")
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await info.handler(["operation": "install"]) }

        let change = try #require(tools["set_command_link"])
        #expect(change.tool.annotations.readOnlyHint == false)
        #expect(TrailMCPHumanInput.confirmedTools.contains("set_command_link"))
        for operation in ["install", "replace", "remove"] {
            let result = try await change.handler(["operation": .string(operation)])
            #expect(result.isError != true)
        }
        #expect(performed.withLock { $0 } == [.install, .replace, .remove])
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await change.handler(["operation": "unlink"]) }
        await #expect(throws: TrailMCPArgumentError.self) { _ = try await change.handler([:]) }
    }

    @Test("the question the user sees says what changes and does not claim it cannot be undone")
    func question() {
        let tool = Tool(name: "set_command_link", description: "", inputSchema: TrailMCPSchema.rootObject())
        #expect(TrailMCPHumanInput.summary(tool: tool, arguments: ["operation": "install"])
            == "Link this Trail as the terminal `trail` command")
        #expect(TrailMCPHumanInput.summary(tool: tool, arguments: ["operation": "remove"])
            == "Remove the `trail` command link from the terminal folder")
        #expect(TrailMCPHumanInput.summary(tool: tool, arguments: ["operation": "replace"])
            .hasPrefix("Point the terminal `trail` command to this Trail"))
        #expect(TrailMCPHumanInput.reversibleConfirmedTools.contains("set_command_link"))
    }
}
