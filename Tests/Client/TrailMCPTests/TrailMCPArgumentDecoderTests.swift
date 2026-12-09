import Foundation
import MCP
import Testing

@testable import TrailMCP

@Suite("TrailMCP strict argument decoder")
struct TrailMCPArgumentDecoderTests {
    private struct Arguments: Codable, Equatable {
        enum Mode: String, Codable {
            case fast
        }

        let name: String
        let mode: Mode
    }

    @Test("decodes a valid closed object")
    func decodesValidObject() throws {
        let decoded = try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: ["name": "sample", "mode": "fast"],
            allowedKeys: ["name", "mode"]
        )

        #expect(decoded == Arguments(name: "sample", mode: .fast))
    }

    @Test("rejects unknown keys before Codable")
    func rejectsUnknownKey() {
        #expect(throws: TrailMCPArgumentError(message: "Unknown argument: token.")) {
            try TrailMCPArgumentDecoder.decode(
                Arguments.self,
                from: ["name": "sample", "mode": "fast", "token": "secret"],
                allowedKeys: ["name", "mode"]
            )
        }
    }

    @Test("rejects missing and invalid enum values")
    func rejectsInvalidCodableShape() {
        #expect(throws: TrailMCPArgumentError(message: "Tool arguments are invalid.")) {
            try TrailMCPArgumentDecoder.decode(
                Arguments.self,
                from: ["name": "sample"],
                allowedKeys: ["name", "mode"]
            )
        }
        #expect(throws: TrailMCPArgumentError(message: "Tool arguments are invalid.")) {
            try TrailMCPArgumentDecoder.decode(
                Arguments.self,
                from: ["name": "sample", "mode": "slow"],
                allowedKeys: ["name", "mode"]
            )
        }
    }

    @Test("rejects unknown nested keys with a qualified path")
    func rejectsNestedUnknownKey() {
        #expect(throws: TrailMCPArgumentError(message: "Unknown argument: action.secret.")) {
            _ = try TrailMCPArgumentDecoder.object(
                .object(["kind": "tap", "secret": true]),
                field: "action",
                allowedKeys: ["kind"]
            )
        }
    }

    @Test("root schemas close additional properties")
    func createsClosedRootSchema() throws {
        let schema = TrailMCPSchema.rootObject(
            properties: ["name": TrailMCPSchema.string()],
            required: ["name"]
        )
        let object = try #require(schema.objectValue)

        #expect(object["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(object["additionalProperties"] == .bool(false))
        #expect(object["required"] == .array(["name"]))
    }
}
