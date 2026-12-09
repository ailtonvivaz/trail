import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP stream probe")
struct TrailMCPStreamToolTests {
    @Test("publishes a finite closed-world stream probe schema")
    func schema() throws {
        let definition = try #require(
            StreamTool.definitions(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil
            ).first
        )

        #expect(definition.tool.name == "probe_stream")
        #expect(definition.tool.annotations.readOnlyHint == true)
        #expect(definition.tool.annotations.destructiveHint == false)
        #expect(definition.tool.annotations.idempotentHint == true)
        #expect(definition.tool.annotations.openWorldHint == false)

        let input = try #require(definition.tool.inputSchema.objectValue)
        #expect(input["$schema"] == .string(TrailMCPSchema.dialect))
        #expect(input["additionalProperties"] == false)

        let output = try #require(definition.tool.outputSchema?.objectValue)
        #expect(output["additionalProperties"] == false)
        #expect(output["required"] == [
            "streamId",
            "deviceId",
            "sessionId",
            "generation",
            "reconnected",
        ])
    }

    @Test("opens, copies public identity, and closes exactly once")
    func successfulProbe() async throws {
        let handle = FakeScreenStreamHandle()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.openScreenStreamProbe = { deviceID in
            #expect(deviceID == "@started")
            return handle
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            StreamTool.definitions(client: client, environmentDeviceID: nil).first
        )

        let result = try await definition.handler([:])

        #expect(result.isError == false)
        #expect(result.structuredContent == [
            "streamId": "stream-safe",
            "deviceId": .string(sampleDeviceID),
            "sessionId": "session-safe",
            "generation": 7,
            "reconnected": false,
        ])
        #expect(await handle.closeCount == 1)
        #expect(await client.invocations == [
            .openScreenStreamProbe(deviceID: "@started"),
        ])

        let wire = try JSONEncoder().encode(result)
        let text = try #require(String(data: wire, encoding: .utf8))
        #expect(!text.localizedCaseInsensitiveContains("h264"))
        #expect(!text.localizedCaseInsensitiveContains("keyframe"))
        #expect(!text.localizedCaseInsensitiveContains("chunk"))
        #expect(!text.localizedCaseInsensitiveContains("payload"))
    }

    @Test("output conforms to the closed output schema")
    func outputConformsToSchema() async throws {
        let definition = try streamDefinition(handle: FakeScreenStreamHandle())

        let output = try #require(try await definition.handler([:]).structuredContent)

        #expect(
            TrailMCPSchemaConformance.violations(
                of: output,
                against: try #require(definition.tool.outputSchema)
            ) == []
        )
    }

    @Test("an explicit device overrides the environment")
    func explicitDevicePrecedence() async throws {
        let handle = FakeScreenStreamHandle(deviceID: "ios:explicit")
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.openScreenStreamProbe = { deviceID in
            #expect(deviceID == "ios:explicit")
            return handle
        }
        let definition = try #require(
            StreamTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:environment"
            ).first
        )

        _ = try await definition.handler(["deviceId": "ios:explicit"])

        #expect(await handle.closeCount == 1)
    }

    @Test("a close failure is attempted once and becomes the operation error")
    func closeFailure() async throws {
        let handle = FakeScreenStreamHandle(closeError: .closeFailed)
        let definition = try streamDefinition(handle: handle)

        await #expect(throws: SyntheticStreamError.closeFailed) {
            _ = try await definition.handler([:])
        }
        #expect(await handle.closeCount == 1)
    }

    @Test("cancellation after open closes exactly once")
    func cancellationCloses() async throws {
        let handle = FakeScreenStreamHandle()
        let definition = try streamDefinition(handle: handle, cancelAfterOpen: true)
        let task = Task {
            try await definition.handler([:])
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await handle.closeCount == 1)
    }

    @Test("close failure never masks a primary cancellation")
    func closeFailureDoesNotMaskPrimaryError() async throws {
        let handle = FakeScreenStreamHandle(closeError: .closeFailed)
        let definition = try streamDefinition(handle: handle, cancelAfterOpen: true)
        let task = Task {
            try await definition.handler([:])
        }

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await handle.closeCount == 1)
    }

    @Test("rejects unknown arguments before opening a stream")
    func rejectsUnknownArguments() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            StreamTool.definitions(client: client, environmentDeviceID: nil).first
        )

        await #expect(
            throws: TrailMCPArgumentError(message: "Unknown argument: token.")
        ) {
            _ = try await definition.handler(["token": "secret"])
        }
        #expect(await client.invocations.isEmpty)
    }

    private func streamDefinition(
        handle: FakeScreenStreamHandle,
        cancelAfterOpen: Bool = false
    ) throws -> TrailMCPToolDefinition {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.openScreenStreamProbe = { _ in
            if cancelAfterOpen {
                withUnsafeCurrentTask { task in
                    task?.cancel()
                }
            }
            return handle
        }
        return try #require(
            StreamTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )
    }
}

private let sampleDeviceID = "ios:sample"

private enum SyntheticStreamError: Error {
    case closeFailed
}

private actor FakeScreenStreamHandle: TrailMCPScreenStreamHandle {
    nonisolated let opened: ScreenStreamOpened
    private let closeError: SyntheticStreamError?
    private(set) var closeCount = 0

    init(
        deviceID: String = sampleDeviceID,
        closeError: SyntheticStreamError? = nil
    ) {
        self.opened = ScreenStreamOpened(
            streamID: "stream-safe",
            deviceID: deviceID,
            sessionID: "session-safe",
            generation: 7,
            reconnected: false
        )
        self.closeError = closeError
    }

    func close() async throws {
        closeCount += 1
        if let closeError {
            throw closeError
        }
    }
}
