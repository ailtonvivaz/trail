import Foundation
import MCP
import Testing
import TrailClient
@testable import TrailMCP

@Suite("export_diagnostics")
struct TrailMCPDiagnosticsToolTests {
    @Test("writes where it is told, or to Trail's data folder, and answers inside its schema")
    func exports() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let tool = try #require(DiagnosticsTool.definitions(client: client).first)
        #expect(tool.tool.name == "export_diagnostics")
        #expect(tool.tool.annotations.readOnlyHint == false)
        #expect(tool.tool.annotations.destructiveHint == false)
        let schema = try #require(tool.tool.outputSchema)

        let named = try await tool.handler(["path": .string("/Users/me/Desktop/for-support.zip")])
        let output = try #require(named.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        #expect(output.objectValue?["path"]?.stringValue == "/Users/me/Desktop/for-support.zip")

        let defaulted = try await tool.handler(["note": .string("Mirror freezes after a minute.")])
        #expect(TrailMCPSchemaConformance.violations(of: try #require(defaulted.structuredContent), against: schema) == [])

        #expect(await client.invocations == [
            .exportDiagnostics("/Users/me/Desktop/for-support.zip", nil),
            .exportDiagnostics(nil, "Mirror freezes after a minute."),
        ])
    }

    @Test("a relative path or an unknown argument is refused before anything is written")
    func refusesBadArguments() async throws {
        let client = FakeTrailMCPClient(handlers: .init())
        let tool = try #require(DiagnosticsTool.definitions(client: client).first)
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["path": .string("diagnostics.zip")])
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await tool.handler(["overwrite": true])
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("the summary names the archive and the sections that failed")
    func summary() {
        let export = DiagnosticsExport(
            path: "/tmp/x.zip",
            sizeBytes: 10,
            sections: [
                .init(name: "logs", status: .collected),
                .init(name: "oslog", status: .failed, detail: "exited 1"),
            ]
        )
        #expect(DiagnosticsTool.summary(export) == "Wrote /tmp/x.zip (10 bytes). Failed sections: oslog.")
    }
}
