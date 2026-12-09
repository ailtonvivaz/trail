import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP deep links tool")
struct TrailMCPDeepLinksToolTests {
    @Test("list, save, and delete dispatch once with closed, ISO-dated outputs")
    func dispatchAndConformance() async throws {
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "links")
        let collection = SavedDeepLinkCollection(
            applicationID: "com.example.Sample",
            links: [
                SavedDeepLink(
                    id: "link-1",
                    applicationID: "com.example.Sample",
                    name: "Checkout",
                    url: URL(string: "sample://checkout")!,
                    createdAt: Date(timeIntervalSince1970: 1_793_188_800)
                )
            ],
            metadata: metadata
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.savedDeepLinks = { _ in collection }
        handlers.deleteSavedDeepLink = { applicationID, linkID in
            SavedDeepLinkDeletion(
                applicationID: applicationID,
                linkID: linkID,
                deleted: true,
                metadata: metadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let tool = try #require(DeepLinksTool.definitions(client: client).routed)
        let schema = try #require(tool.tool.outputSchema)

        var outputs: [Value] = []
        for arguments: [String: Value] in [
            ["operation": "list", "applicationId": "com.example.Sample"],
            [
                "operation": "save", "applicationId": "com.example.Sample", "name": "Checkout",
                "url": "sample://checkout",
            ],
            ["operation": "delete", "applicationId": "com.example.Sample", "linkId": "link-1"],
        ] {
            #expect(
                TrailMCPSchemaConformance.violations(
                    of: .object(arguments),
                    against: tool.tool.inputSchema
                ) == []
            )
            let output = try #require(try await tool.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
            outputs.append(output)
        }

        let link = outputs[0].objectValue?["links"]?.arrayValue?.first?.objectValue
        #expect(link?["createdAt"] == "2026-10-28T12:00:00Z")
        #expect(
            await client.invocations == [
                .savedDeepLinks(applicationID: "com.example.Sample"),
                .saveDeepLink(
                    applicationID: "com.example.Sample",
                    name: "Checkout",
                    url: URL(string: "sample://checkout")!
                ),
                .deleteSavedDeepLink(applicationID: "com.example.Sample", linkID: "link-1"),
            ])
    }

    @Test("rejects a missing application, a relative URL, and cross-operation fields")
    func rejectsInvalidShapes() async throws {
        let client = FakeTrailMCPClient()
        let tool = try #require(DeepLinksTool.definitions(client: client).routed)

        for arguments: [String: Value] in [
            ["operation": "list"],
            ["operation": "save", "applicationId": "a", "name": "n", "url": "checkout"],
            ["operation": "save", "applicationId": "a", "name": "n"],
            ["operation": "list", "applicationId": "a", "linkId": "link-1"],
        ] {
            await #expect(throws: (any Error).self) {
                _ = try await tool.handler(arguments)
            }
        }
        #expect(await client.invocations.isEmpty)
    }
}
