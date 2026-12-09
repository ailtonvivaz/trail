import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP fold tool")
struct TrailMCPFoldToolTests {
    @Test("status and set dispatch once and share one output shape")
    func dispatch() async throws {
        let folded = DeviceFoldState(
            posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
        )
        let unfolded = DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 130, displayIdentifier: 3, panelCount: 2,
            orientation: .portrait, pose: .book, supportedPoses: DevicePose.allCases
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.deviceFold = { deviceID in
            DeviceFoldResult(
                deviceID: deviceID, sessionID: "session-fold", generation: 2,
                state: folded, metadata: foldMetadata
            )
        }
        handlers.changeDeviceFold = { deviceID, _, _ in
            DeviceFoldChangeResult(
                deviceID: deviceID, sessionID: "session-fold", generation: 2, sequence: 7,
                before: folded, after: unfolded,
                durationMilliseconds: 1_500, metadata: foldMetadata
            )
        }
        let client = FakeTrailMCPClient(handlers: handlers)
        let definition = try #require(
            FoldTool.definitions(client: client, environmentDeviceID: foldDeviceID).routed
        )

        let status = try await definition.handler(["operation": "status"])
        let set = try await definition.handler([
            "operation": "set",
            "posture": "unfolded",
            "sweepMilliseconds": 400,
        ])
        let angle = try await definition.handler(["operation": "set", "angleDegrees": 95])
        let pose = try await definition.handler(["operation": "set", "pose": "book"])

        let statusContent = try #require(status.structuredContent?.objectValue)
        #expect(statusContent["state"]?.objectValue?["posture"] == "folded")
        #expect(statusContent["before"] == nil)
        let setContent = try #require(set.structuredContent?.objectValue)
        #expect(setContent["state"]?.objectValue?["displayIdentifier"] == 3)
        #expect(setContent["before"]?.objectValue?["posture"] == "folded")
        #expect(setContent["postureReached"] == nil)
        #expect(angle.isError != true)
        let poseContent = try #require(pose.structuredContent?.objectValue)
        #expect(poseContent["state"]?.objectValue?["pose"] == "book")
        #expect(poseContent["state"]?.objectValue?["orientation"] == "portrait")
        #expect(
            await client.invocations == [
                .deviceFold(deviceID: foldDeviceID),
                .changeDeviceFold(
                    deviceID: foldDeviceID, target: .posture(.unfolded), sweepMilliseconds: 400
                ),
                .changeDeviceFold(
                    deviceID: foldDeviceID, target: .angle(95), sweepMilliseconds: nil
                ),
                .changeDeviceFold(
                    deviceID: foldDeviceID, target: .pose(.book), sweepMilliseconds: nil
                ),
            ])
    }

    @Test("status and set outputs conform to the closed output schema")
    func outputConformsToSchema() async throws {
        let state = DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 130, displayIdentifier: 3, panelCount: 2,
            orientation: .landscapeLeft, pose: .book, supportedPoses: DevicePose.allCases
        )
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.deviceFold = { deviceID in
            DeviceFoldResult(
                deviceID: deviceID, sessionID: "session-fold", generation: 2,
                state: state, metadata: foldMetadata
            )
        }
        handlers.changeDeviceFold = { deviceID, _, _ in
            DeviceFoldChangeResult(
                deviceID: deviceID, sessionID: "session-fold", generation: 2, sequence: 7,
                before: state, after: state,
                durationMilliseconds: 1_500, metadata: foldMetadata
            )
        }
        let definition = try #require(
            FoldTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: foldDeviceID
            ).routed
        )
        let schema = try #require(definition.tool.outputSchema)

        for arguments: [String: Value] in [
            ["operation": "status"],
            ["operation": "set", "posture": "unfolded", "orientation": "portrait", "sweepMilliseconds": 400],
            ["operation": "set", "pose": "open", "orientation": "landscapeLeft", "sweepMilliseconds": 0],
            ["operation": "set", "angleDegrees": 95, "orientation": "landscapeRight", "sweepMilliseconds": 800],
        ] {
            let output = try #require(try await definition.handler(arguments).structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
    }

    @Test("set takes exactly one target and status takes no target")
    func rejectsAmbiguousArguments() async throws {
        let client = FakeTrailMCPClient()
        let definition = try #require(
            FoldTool.definitions(client: client, environmentDeviceID: foldDeviceID).routed
        )
        for arguments: [String: Value] in [
            ["operation": "set"],
            ["operation": "set", "posture": "folded", "angleDegrees": 10],
            ["operation": "status", "posture": "folded"],
            ["operation": "set", "posture": "tent"],
            ["operation": "set", "pose": "folded"],
            ["operation": "set", "pose": "book", "posture": "unfolded"],
            ["operation": "set", "pose": "openWide"],
            ["operation": "set", "pose": "openTall"],
        ] {
            await #expect(throws: (any Error).self) { _ = try await definition.handler(arguments) }
        }
        #expect(await client.invocations.isEmpty)
    }

    @Test("is part of the device profile and advertises four closed variants")
    func catalog() throws {
        let definition = try #require(
            FoldTool.unsplitDefinitions(client: FakeTrailMCPClient(), environmentDeviceID: nil).first
        )
        let branches = try #require(definition.tool.inputSchema.objectValue?["oneOf"]?.arrayValue)
        #expect(branches.count == 4)
        // Every set variant holds the device in an orientation, as the API and the CLI do.
        for branch in branches.dropFirst() {
            #expect(branch.objectValue?["properties"]?.objectValue?["orientation"] != nil)
        }
        let poseBranch = try #require(branches.first {
            $0.objectValue?["properties"]?.objectValue?["pose"] != nil
        })
        #expect(
            poseBranch.objectValue?["properties"]?.objectValue?["pose"]?.objectValue?["enum"]
                == ["closed", "tent", "laptop", "book", "open"]
        )
    }
}

private let foldDeviceID = "ios-simulator:duo-device"
private let foldMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "mcp-fold-test"
)
