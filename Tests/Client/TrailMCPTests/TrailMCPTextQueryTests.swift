import MCP
import Testing
import TrailClient

@testable import TrailMCP

/// A query written as text, as the CLI's argument and a batch step take it: `@e3` names an element of
/// the last screen read, any other text is the element's value.
@Suite("TrailMCP text query")
struct TrailMCPTextQueryTests {
    @Test("Text becomes the query object at query, within and until.query; an object stays as sent")
    func rewrites() {
        let arguments: [String: Value] = [
            "query": "@e3",
            "within": "Results",
            "until": ["query": "@elena", "until": "appears"],
            "text": "@e9",
        ]
        #expect(TrailMCPToolSupport.textQueries(arguments) == [
            "query": ["elementId": "e3"],
            "within": ["value": "Results"],
            "until": ["query": ["value": "@elena"], "until": "appears"],
            "text": "@e9",
        ])
        let object: [String: Value] = ["query": ["label": "Save", "role": "button"]]
        #expect(TrailMCPToolSupport.textQueries(object) == object)
    }

    @Test("Every tool that takes a query publishes text or the query object")
    func schemas() throws {
        let client = FakeTrailMCPClient()
        let tools = InputTool.definitions(client: client, environmentDeviceID: nil)
            + SynchronizationTool.definitions(client: client, environmentDeviceID: nil)
            + ScrollTool.definitions(client: client, environmentDeviceID: nil)
        var checked: [String] = []
        for definition in tools {
            let properties = try #require(definition.tool.inputSchema.objectValue?["properties"]?.objectValue)
            for key in ["query", "within"] {
                guard let schema = properties[key] else { continue }
                let branches = try #require(schema.objectValue?["anyOf"]?.arrayValue, "\(definition.tool.name).\(key)")
                #expect(branches.first?.objectValue?["type"] == "string")
                checked.append("\(definition.tool.name).\(key)")
            }
        }
        #expect(checked.contains("tap.query"))
        #expect(checked.contains("wait_for_element.query"))
        #expect(checked.contains("scroll.within"))
    }

    @Test("tap with a text query sends the element's value")
    func tapText() async throws {
        let client = FakeTrailMCPClient()
        let tap = try #require(InputTool.definitions(client: client, environmentDeviceID: nil).first { $0.tool.name == "tap" })
        do {
            _ = try await tap.handler(["deviceId": "ios:simulator-1", "query": "Save"])
        } catch FakeTrailMCPClientError.unimplemented {
            // The fake has no answer for input; the request it recorded is what counts.
        }
        guard case let .performInput(_, action, _, _, _)? = await client.invocations.first,
              case let .element(.tap(_, query)) = action
        else {
            Issue.record("expected one element tap, got \(await client.invocations)")
            return
        }
        #expect(query == (try ElementQuery(value: "Save")))
    }
}
