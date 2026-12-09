import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP clipboard tool")
struct TrailMCPClipboardToolTests {
    @Test("dispatches each clipboard operation exactly once", arguments: ClipboardCase.allCases)
    fileprivate func dispatchesEachOperation(_ operation: ClipboardCase) async throws {
        let client = makeClipboardClient()
        let definition = try #require(
            ClipboardTool.definitions(
                client: client,
                environmentDeviceID: "ios-simulator:environment"
            ).routed
        )

        let result = try await definition.handler(operation.arguments)

        let expectedOutput = try operation.expectedOutput()

        #expect(result.isError == false)
        #expect(result.structuredContent == expectedOutput)
        #expect(await client.invocations == [operation.invocation])
    }

    @Test("every output conforms to the closed output schema", arguments: ClipboardCase.allCases)
    fileprivate func outputConformsToSchema(_ operation: ClipboardCase) async throws {
        let definition = try #require(
            ClipboardTool.definitions(
                client: makeClipboardClient(),
                environmentDeviceID: clipboardDeviceID
            ).routed
        )

        let output = try #require(try await definition.handler(operation.arguments).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test(
        "rejects invalid clipboard shapes before dispatch",
        arguments: InvalidClipboardCase.allCases
    )
    fileprivate func rejectsInvalidShapes(_ invalid: InvalidClipboardCase) async throws {
        let client = makeClipboardClient()
        let definition = try #require(
            ClipboardTool.definitions(
                client: client,
                environmentDeviceID: clipboardDeviceID
            ).routed
        )

        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await definition.handler(invalid.arguments)
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("advertises closed variants, exact outputs, and conservative annotations")
    func schemaAndAnnotations() throws {
        let definition = try #require(
            ClipboardTool.unsplitDefinitions(
                client: makeClipboardClient(),
                environmentDeviceID: nil
            ).first
        )
        let input = try #require(definition.tool.inputSchema.objectValue)
        let inputBranches = try #require(input["oneOf"]?.arrayValue)
        let output = try #require(definition.tool.outputSchema?.objectValue)
        let outputBranches = try #require(output["anyOf"]?.arrayValue)
        let outputPropertySets = Set(
            outputBranches.compactMap { branch in
                branch.objectValue?["properties"]?.objectValue.map { Set($0.keys) }
            })

        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(inputBranches.count == 2)
        #expect(
            inputBranches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(operationConstants(in: inputBranches) == ["read", "write"])
        #expect(output["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(outputBranches.count == 2)
        #expect(
            outputBranches.allSatisfy {
                $0.objectValue?["additionalProperties"] == false
            })
        #expect(
            outputPropertySets == [
                ["deviceID", "sessionID", "generation", "metadata", "text"],
                ["deviceID", "sessionID", "generation", "metadata", "byteCount"],
            ])
    }
}

private enum ClipboardCase: CaseIterable, Sendable {
    case read
    case write

    var arguments: [String: Value] {
        switch self {
        case .read:
            [
                "operation": "read",
                "deviceId": .string(clipboardDeviceID),
            ]
        case .write:
            [
                "operation": "write",
                "deviceId": .string(clipboardDeviceID),
                "text": .string(clipboardText),
            ]
        }
    }

    var invocation: FakeTrailMCPClient.Invocation {
        switch self {
        case .read:
            .readClipboard(deviceID: clipboardDeviceID)
        case .write:
            .writeClipboard(deviceID: clipboardDeviceID, text: clipboardText)
        }
    }

    func expectedOutput() throws -> Value {
        switch self {
        case .read:
            try Value(clipboardReadResult)
        case .write:
            try Value(clipboardWriteResult)
        }
    }
}

private enum InvalidClipboardCase: CaseIterable, Sendable {
    case unknownOperation
    case extraField
    case crossVariantField
    case missingText
    case wrongTextType

    var arguments: [String: Value] {
        switch self {
        case .unknownOperation:
            return ["operation": .string("clear")]
        case .extraField:
            return [
                "operation": .string("read"),
                "authToken": .string("must-not-pass"),
            ]
        case .crossVariantField:
            return [
                "operation": .string("read"),
                "text": .string("must-not-pass"),
            ]
        case .missingText:
            return ["operation": .string("write")]
        case .wrongTextType:
            return [
                "operation": .string("write"),
                "text": .int(42),
            ]
        }
    }
}

private func makeClipboardClient() -> FakeTrailMCPClient {
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.readClipboard = { _ in clipboardReadResult }
    handlers.writeClipboard = { _, _ in clipboardWriteResult }
    return FakeTrailMCPClient(handlers: handlers)
}

private func operationConstants(in branches: [Value]) -> Set<String> {
    Set(
        branches.compactMap { branch in
            branch.objectValue?["properties"]?.objectValue?["operation"]?
                .objectValue?["const"]?.stringValue
        })
}

private let clipboardDeviceID = "ios-simulator:clipboard"
private let clipboardText = "Trail clipboard 👣"
private let clipboardMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "clipboard-correlation"
)
private let clipboardReadResult = ClipboardReadResult(
    deviceID: clipboardDeviceID,
    sessionID: "session-clipboard",
    generation: 5,
    text: clipboardText,
    metadata: clipboardMetadata
)
private let clipboardWriteResult = ClipboardWriteResult(
    deviceID: clipboardDeviceID,
    sessionID: "session-clipboard",
    generation: 5,
    byteCount: clipboardText.utf8.count,
    metadata: clipboardMetadata
)
