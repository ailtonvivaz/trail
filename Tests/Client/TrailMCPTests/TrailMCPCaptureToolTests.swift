import Foundation
import MCP
import Testing
import TrailLogging
@testable import TrailClient
@testable import TrailMCP

@Suite("capture tools")
struct TrailMCPCaptureToolTests {
    private static let deviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"

    /// Every optional field set: a closed schema must still accept it.
    private static let fullImage = Capture(
        captureID: "01JBX3K9Q8M2T7V5C4N6R1H0ZD",
        kind: .image,
        name: "Example – iPhone 17 Pro",
        title: "Example",
        formatVersion: 1,
        writerVersion: "0.1.0",
        deviceID: deviceID,
        deviceName: "iPhone 17 Pro",
        deviceOS: "iOS 27.0",
        applicationID: "app.example",
        applicationName: "Example",
        applicationVersion: "1.0",
        phase: .ready,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        path: "/tmp/does-not-exist/01JBX3K9Q8M2T7V5C4N6R1H0ZD.trailcapture",
        foldable: true,
        preview: "QuickLook/Preview.png",
        thumbnail: "QuickLook/Thumbnail.png",
        previewLook: "fold3D",
        image: CaptureImage(
            file: "screen.png",
            width: 1206,
            height: 2622,
            geometry: TrailMCPConformanceFixtures.fullGeometry,
            hingeAngleDegrees: 120,
            view: CaptureView(ageMilliseconds: 0, hingeAngleDegrees: 120, rotation: [0, 0, 0, 1], foldTurnShare: 0.5)
        ),
        video: nil
    )

    private static let exportID = "00000000-0000-4000-8000-000000000001"
    private static let fullVideo = Capture(
        captureID: "01JBX3M0000000000000000000",
        kind: .video,
        name: "Example – iPhone 17 Pro",
        deviceID: deviceID,
        applicationID: "app.example",
        phase: .interrupted,
        createdAt: Date(timeIntervalSince1970: 1_800_000_060),
        path: "/tmp/does-not-exist/01JBX3M0000000000000000000.trailcapture",
        foldable: false,
        preview: "QuickLook/Preview.png",
        frame: CaptureFrame(
            size: ScreenPixelSize(width: 872, height: 1816),
            screenRect: ScreenRect(x: 34, y: 34, width: 804, height: 1748),
            cornerRadii: [124, 124, 124, 124],
            contentRotation: 0,
            layers: [CaptureFrame.Layer(
                role: "shell_underlay",
                maskPolarity: nil,
                file: "frame/shell-underlay.png",
                source: ScreenRect(x: 0, y: 0, width: 872, height: 1816),
                destination: ScreenRect(x: 0, y: 0, width: 872, height: 1816)
            )]
        ),
        image: nil,
        video: CaptureVideo(
            endedAt: Date(timeIntervalSince1970: 1_800_000_070),
            durationMilliseconds: 10_000,
            timeline: "video/timeline.jsonl",
            segments: [CaptureSegment(
                panel: "panel-0",
                file: "video/panel-0/0001.mp4",
                width: 1206,
                height: 2622,
                codec: "hevc",
                startMilliseconds: 1,
                frames: 300,
                skippedFrames: 0,
                byteCount: 1_000_000
            )],
            sound: .recorded(CaptureAudioTrack(
                file: "video/audio.m4a", startMilliseconds: 0, codec: "aac", sampleRate: 48_000,
                channels: 2, byteCount: 800, durationMilliseconds: 10_000,
                gaps: [.init(startMilliseconds: 600, durationMilliseconds: 125)], gapsTruncated: true
            )),
            interruptions: [
                CaptureInterruption(startMilliseconds: 2_000, durationMilliseconds: 3_200, code: "runner_unavailable"),
                CaptureInterruption(startMilliseconds: 10_000, durationMilliseconds: nil, code: "device_changed"),
            ],
            idleSections: [CaptureTimeRange(startMilliseconds: 6_000, endMilliseconds: 8_000)]
        ),
        exports: [
            CaptureExportStatus(
                exportID: exportID, phase: .rendering, startedAt: Date(timeIntervalSince1970: 1_800_000_090), progress: 42
            ),
            CaptureExportStatus(
                exportID: "00000000-0000-4000-8000-000000000002", phase: .completed,
                startedAt: Date(timeIntervalSince1970: 1_800_000_080),
                result: CaptureExport(
                    captureID: "01JBX3M0000000000000000000", kind: .video, path: "/tmp/plain.mp4",
                    width: 1206, height: 2622, byteCount: 10, codec: .h264, durationMilliseconds: 10_000,
                    frames: 300, exportID: "00000000-0000-4000-8000-000000000002"
                )
            ),
        ]
    )

    @Test("Get a Capture reports export progress, completed files and missing audio without exporting again")
    func showReceipts() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.readCapture = { _ in
            CaptureResult(capture: Self.fullVideo, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler(["action": "show", "captureId": .string(Self.fullVideo.captureID)])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        let captures = try #require(output.objectValue?["captures"])
        let expected = try TrailMCPResult.isoDated([Self.fullVideo])
        #expect(captures == expected)
        let text = result.content.compactMap { item -> String? in
            if case let .text(value, _, _) = item { return value }
            return nil
        }.joined()
        #expect(text.contains("125 ms at 600 ms"))
        #expect(text.contains("42%"))
        #expect(text.contains("/tmp/plain.mp4"))
    }

    @Test("A timeout can identify an export without exposing paths or arbitrary text")
    func exportTimeoutDetails() {
        let details = TrailMCPResult.agentDetails([
            .init(key: "reason", value: "capture_export_timeout"),
            .init(key: "exportId", value: Self.exportID),
            .init(key: "path", value: "/tmp/private.mp4"),
            .init(key: "exportId", value: "/tmp/private.mp4"),
        ])
        #expect(details == ["reason": "capture_export_timeout", "exportId": Self.exportID])
    }

    @Test("show and import address a package by path and conform")
    func pathActionsConform() async throws {
        let package = "/tmp/does-not-exist/01JBX3K9Q8M2T7V5C4N6R1H0ZD.trailcapture"
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.readCapture = { reference in
            #expect(reference == .path(package))
            return CaptureResult(capture: Self.fullImage, metadata: TrailMCPConformanceFixtures.metadata)
        }
        handlers.importCapture = { path in
            #expect(path == package)
            return CaptureImportResult(capture: Self.fullImage, imported: false, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let schema = try #require(definition.tool.outputSchema)
        for action in ["show", "import"] {
            let result = try await definition.handler(["action": .string(action), "path": .string(package)])
            let output = try #require(result.structuredContent)
            #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
        }
        let ambiguous = await #expect(throws: (any Error).self) {
            _ = try await definition.handler([
                "action": "show",
                "path": .string(package),
                "captureId": .string(Self.fullImage.captureID),
            ])
        }
        #expect(ambiguous != nil)
    }

    @Test("an answer about one Capture links it as trail://captures/{id}")
    func linksCapture() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.readCapture = { _ in
            CaptureResult(capture: Self.fullImage, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let result = try await definition(handlers).handler([
            "action": "show", "captureId": .string(Self.fullImage.captureID),
        ])
        let links = result.content.compactMap { content -> String? in
            if case let .resourceLink(uri, _, _, _, _, _) = content { return uri }
            return nil
        }
        #expect(links == ["trail://captures/\(Self.fullImage.captureID)"])
    }

    @Test("trail://captures and trail://devices read the gallery and the catalog on demand")
    func stateResources() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.readCapture = { reference in
            #expect(reference == .id(Self.fullImage.captureID))
            return CaptureResult(capture: Self.fullImage, metadata: TrailMCPConformanceFixtures.metadata)
        }
        handlers.devices = {
            DeviceList(
                devices: [DeviceDescriptor(
                    deviceID: Self.deviceID,
                    reference: "11111111",
                    platform: .ios,
                    environment: .simulator,
                    name: "iPhone 17",
                    runtime: "iOS 26",
                    observedState: .started,
                    bootIdentity: nil,
                    sessionReadiness: .ready,
                    diagnostic: nil,
                    observedMonotonicNanoseconds: 1
                )],
                diagnostics: [],
                metadata: TrailMCPConformanceFixtures.metadata
            )
        }
        let resources = TrailMCPStateResources(
            client: FakeTrailMCPClient(handlers: handlers),
            logger: TrailLogger(.mcp, "tests")
        )

        let capture = try #require(try await resources.read(uri: "trail://captures/\(Self.fullImage.captureID)"))
        #expect(capture.contents.first?.mimeType == "application/json")
        #expect(capture.contents.first?.text?.contains(Self.fullImage.captureID) == true)

        let encodedID = Self.deviceID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let device = try #require(try await resources.read(uri: "trail://devices/\(encodedID)"))
        #expect(device.contents.first?.text?.contains("iPhone 17") == true)

        await #expect(throws: (any Error).self) {
            _ = try await resources.read(uri: "trail://devices/missing")
        }
        #expect(try await resources.read(uri: "skill://trail/SKILL.md") == nil)
        #expect(TrailMCPStateResources.identifier(in: "trail://captures/a/b", after: TrailMCPStateResources.capturePrefix) == nil)
        #expect(TrailMCPStateResources.templates.map(\.uriTemplate) == ["trail://devices/{deviceId}", "trail://captures/{captureId}"])
    }

    private func definition(_ handlers: FakeTrailMCPClient.Handlers) throws -> TrailMCPToolDefinition {
        try #require(CaptureTool.definitions(client: FakeTrailMCPClient(handlers: handlers), environmentDeviceID: Self.deviceID)
            .routed)
    }

    @Test("list of fully populated images and videos conforms to the closed output schema")
    func listConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.listCaptures = { _, _ in
            CaptureListResult(captures: [Self.fullImage, Self.fullVideo], metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler(["action": "list"])
        let output = try #require(result.structuredContent)
        let captures = try #require(output.objectValue?["captures"]?.arrayValue)
        #expect(captures.count == 2)
        #expect(captures.allSatisfy { $0.objectValue?["exports"] == nil })
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        let video = try #require(output.objectValue?["captures"]?.arrayValue?.last?.objectValue?["video"])
        let section = try #require(video.objectValue?["idleSections"]?.arrayValue?.first)
        #expect(section.objectValue?["startMilliseconds"]?.intValue == 6_000)
        #expect(section.objectValue?["endMilliseconds"]?.intValue == 8_000)
    }

    @Test("Smart export can use recorded idle sections without caller-supplied pauses")
    func automaticPauses() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.exportCapture = { reference, options in
            #expect(reference == .id(Self.fullVideo.captureID))
            #expect(options == CaptureExportOptions(mode: .smart, compact: true))
            return CaptureExportResult(
                export: CaptureExport(
                    captureID: Self.fullVideo.captureID, kind: .video, path: "/tmp/example.mp4",
                    width: 1080, height: 1920, byteCount: 10000, codec: .hevc,
                    durationMilliseconds: 10000, frames: 300, edits: []
                ),
                metadata: TrailMCPConformanceFixtures.metadata
            )
        }
        let result = try await definition(handlers).handler([
            "action": "export", "captureId": .string(Self.fullVideo.captureID), "mode": "smart", "compact": true,
        ])
        let output = try #require(result.structuredContent)
        #expect(output.objectValue?["export"]?.objectValue?["edits"] == .array([]))
    }

    @Test("a fully populated export carries the style to the daemon and conforms")
    func exportConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.exportCapture = { reference, options in
            #expect(reference == .id(Self.fullVideo.captureID))
            guard case let .id(captureID) = reference else { throw TrailClientError(code: .internal, message: "Not an id.") }
            #expect(options == CaptureExportOptions(
                framed: false,
                background: "#101010",
                aspect: .landscape,
                touches: false,
                touchColor: "#FF0000",
                codec: .h264
            ))
            return CaptureExportResult(
                export: CaptureExport(
                    captureID: captureID,
                    kind: .video,
                    path: "/tmp/does-not-exist/plain.mp4",
                    width: 1206,
                    height: 2622,
                    byteCount: 10,
                    codec: .h264,
                    durationMilliseconds: 10_000,
                    frames: 300,
                    exportID: Self.exportID
                ),
                metadata: TrailMCPConformanceFixtures.metadata
            )
        }
        let definition = try definition(handlers)
        let result = try await definition.handler([
            "action": "export",
            "captureId": .string(Self.fullVideo.captureID),
            "framed": false,
            "background": "#101010",
            "aspect": "landscape",
            "touches": false,
            "touchColor": "#FF0000",
            "codec": "h264",
        ])
        let output = try #require(result.structuredContent)
        #expect(output.objectValue?["export"]?.objectValue?["exportId"]?.stringValue == Self.exportID)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }

    @Test("transfer_capture accepts editing options and returns both clocks for cuts and Scenario steps")
    func smartExportConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        let export = CaptureExport(
            captureID: Self.fullVideo.captureID, kind: .video, path: "/tmp/example.mp4",
            width: 1080, height: 1920, byteCount: 10000, codec: .hevc,
            durationMilliseconds: 6000, frames: 60, captions: false,
            edits: [.init(
                sourceStartMilliseconds: 1000, sourceEndMilliseconds: 5000,
                outputStartMilliseconds: 1000, outputEndMilliseconds: 1000
            )],
            scenarioSteps: [.init(
                runID: "run-1", index: 0, tool: "assert_element", outcome: .failed,
                partial: false, effectUncertain: false,
                sourceStartMilliseconds: 8500, sourceEndMilliseconds: 9000,
                outputStartMilliseconds: 4500, outputEndMilliseconds: 5000
            ), .init(
                runID: "run-2", outcome: .cancelled, partial: true, effectUncertain: false,
                sourceStartMilliseconds: 9750, sourceEndMilliseconds: 10000,
                outputStartMilliseconds: 5750, outputEndMilliseconds: 6000
            )],
            sourceByteCount: 8000, allocatedByteCount: 12288, sourceDurationMilliseconds: 10000
        )
        handlers.exportCapture = { reference, options in
            #expect(reference == .id(export.captureID))
            #expect(options == CaptureExportOptions(
                captions: false, mode: .smart,
                confirmedPauses: [.init(startMilliseconds: 500, endMilliseconds: 8000)],
                restored: [.init(startMilliseconds: 5000, endMilliseconds: 7000)],
                failures: [9000], minimumPauseMilliseconds: 2000, contextMilliseconds: 500,
                beforeFailureMilliseconds: 3000, compact: true, sensitivity: .balanced
            ))
            return CaptureExportResult(export: export, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let tool = try #require(CaptureTool.definitions(
            client: FakeTrailMCPClient(handlers: handlers), environmentDeviceID: nil
        ).first { $0.tool.name == "transfer_capture" })
        let input: [String: Value] = [
            "action": "export", "captureId": .string(export.captureID),
            "captions": false, "mode": "smart", "compact": true, "sensitivity": "balanced",
            "confirmedPauses": .array([.object(["startMilliseconds": 500, "endMilliseconds": 8000])]),
            "restored": .array([.object(["startMilliseconds": 5000, "endMilliseconds": 7000])]),
            "failures": .array([9000]), "minimumPauseMilliseconds": 2000,
            "contextMilliseconds": 500, "beforeFailureMilliseconds": 3000,
        ]
        #expect(TrailMCPSchemaConformance.violations(of: .object(input), against: tool.tool.inputSchema) == [])
        let result = try await tool.handler(input)
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(tool.tool.outputSchema)) == [])
        struct Response: Decodable { let export: CaptureExport }
        let response = try JSONDecoder().decode(Response.self, from: JSONEncoder().encode(output))
        #expect(response.export == export)
        let text = result.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        let summary = try #require(export.sizeSummary)
        #expect(text.contains(summary + "\nPlayback 10000 ms to 6000 ms (40.0% shorter, 1 edit)."))
        #expect(text.contains("1 Scenario step, 1 failure, 1 cancellation."))
    }

    @Test("Capture reads reject export sensitivity")
    func sensitivityOnRead() async throws {
        let tool = try definition(.init())
        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: sensitivity.")) {
            try await tool.handler(["action": "show", "captureId": .string(Self.fullVideo.captureID), "sensitivity": "strict"])
        }
    }

    @Test("An interval with a misspelled field is rejected before export")
    func unknownIntervalField() async throws {
        let tool = try definition(.init())
        await #expect(throws: TrailMCPArgumentError(message: "Unknown argument: restored[0].duration.")) {
            try await tool.handler([
                "action": "export", "captureId": .string(Self.fullVideo.captureID), "mode": "smart",
                "restored": .array([.object(["startMilliseconds": 0, "endMilliseconds": 1000, "duration": 1200])]),
            ])
        }
    }

    @Test("Timing options belong only to export")
    func timingOnImport() async throws {
        let tool = try definition(.init())
        await #expect(throws: TrailMCPArgumentError(message: "Argument mode requires action export.")) {
            try await tool.handler(["action": "import", "path": "/tmp/example.trailcapture", "mode": "smart"])
        }
    }

    @Test("stopping a video that lost its device says where and why, and conforms")
    func stopTellsInterruptions() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.stopCapture = { _ in
            CaptureResult(capture: Self.fullVideo, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler([
            "action": "stop_video", "captureId": .string(Self.fullVideo.captureID),
        ])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
        let text = result.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined()
        #expect(text.hasPrefix("\(Self.fullVideo.captureID) ended before it was stopped"))
        #expect(text.contains(
            "Interrupted: no picture for 3.2 s at 2.0 s (runner_unavailable); ended early at 10.0 s (device_changed)."
        ))
    }

    @Test("an image capture saves through the daemon and conforms")
    func imageConforms() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.startCapture = { deviceID, kind, _, _ in
            #expect(deviceID == Self.deviceID)
            #expect(kind == .image)
            return CaptureResult(capture: Self.fullImage, metadata: TrailMCPConformanceFixtures.metadata)
        }
        let definition = try definition(handlers)
        let result = try await definition.handler(["action": "image"])
        let output = try #require(result.structuredContent)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: try #require(definition.tool.outputSchema)) == [])
    }
}
