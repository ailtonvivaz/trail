import Foundation
import OpenAPIRuntime
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient R2 output wire")
struct TrailClientOutputWireTests {
    @Test("A full page keeps its original viewport and only the verified edge")
    func fullPageViewport() throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/122
        let data = Data("""
        {"captureId":"example","kind":"image","name":"Example","formatVersion":1,"phase":"ready",
        "createdAt":0,"path":"Example.trailcapture","foldable":false,
        "image":{"file":"screen.png","width":400,"height":1200,"pageCount":2,"pageStop":"end",
        "viewportHeight":800,"fixedBottomHeight":100,
        "geometry":{"viewportInScreenPoints":{"x":0,"y":0,"width":200,"height":600},
        "scale":2,"orientation":"portrait","pixelSize":{"width":400,"height":1200}}}}
        """.utf8)
        let source = try JSONDecoder().decode(Components.Schemas.Capture.self, from: data)
        let capture = try GeneratedModelMapper.capture(source)
        let image = try #require(capture.image)
        #expect(image.height == 1200)
        #expect(image.viewportHeight == 800)
        #expect(image.fixedBottomHeight == 100)
        #expect(image.fixedTopHeight == nil)
    }

    @Test("An export timeout leaves the result unconfirmed and never asks for a retry")
    func exportTimeout() async {
        let api = OutputAPIStub(exportFailure: URLError(.timedOut))
        let wire = OpenAPIWireClient(api: api)
        let exportID = UUID().uuidString
        var options = CaptureExportOptions()
        options.exportID = exportID
        let expected = TrailClientError(
            code: .timeout,
            message: "Timed out waiting for the export to finish.",
            details: [.init(key: "reason", value: "capture_export_timeout"), .init(key: "exportId", value: exportID)]
        )
        await #expect(throws: expected) {
            _ = try await wire.exportCapture(.id("example"), options: options)
        }
        #expect(await api.exportCount == 1)
        #expect(await api.lastExportID == exportID)
    }

    @Test("A cancelled export stays cancelled")
    func exportCancellation() async {
        let wire = OpenAPIWireClient(api: OutputAPIStub(exportFailure: URLError(.cancelled)))
        await #expect(throws: TrailClientError(code: .cancelled, message: "The client operation was cancelled.")) {
            _ = try await wire.exportCapture(.id("example"), options: .init())
        }
    }

    @Test("A refused export connection still reports an unavailable daemon")
    func exportConnectionFailure() async {
        let wire = OpenAPIWireClient(api: OutputAPIStub(exportFailure: URLError(.cannotConnectToHost)))
        let expected = TrailClientError(
            code: .daemonUnavailable,
            message: "The Trail daemon could not be reached.",
            retryable: true,
            causes: [.internal]
        )
        await #expect(throws: expected) {
            _ = try await wire.exportCapture(.id("example"), options: .init())
        }
    }

    @Test("An implicit read sends one request and returns the actual device and app")
    func implicitRead() async throws {
        let api = OutputAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)
        let selector = "@session:mcp-01:@started"
        let snapshot = try await wire.captureAgentPerceptionSnapshot(
            deviceID: selector, applicationID: nil, clientKind: .mcp, clientInstanceID: "mcp-01"
        )
        let inputs = await api.recordedInputs()
        #expect(inputs.perception.count == 1)
        let input = try #require(inputs.perception.first)
        switch input.body {
        case let .json(body):
            #expect(body.deviceId == selector)
            #expect(body.applicationId == nil)
            #expect(body.clientInstanceId == "mcp-01")
        }
        #expect(snapshot.deviceID == outputDeviceID)
        #expect(snapshot.applicationID == outputApplicationID)
    }

    @Test("AOT requests use the protocol and exact output identity bodies")
    func outputRequestsAndResponsesMapWithoutGeneratedTypesEscaping() async throws {
        let api = OutputAPIStub()
        let wire = OpenAPIWireClient(
            api: api,
            requestedProtocol: TrailProtocolVersion.current
        )

        let screenshot = try await wire.captureScreenImage(
            deviceID: outputDeviceID,
            clientKind: .cli,
            clientInstanceID: "cli-01"
        )
        let snapshot = try await wire.capturePerceptionSnapshot(
            deviceID: outputDeviceID,
            applicationID: outputApplicationID,
            clientKind: .cli,
            clientInstanceID: "cli-01"
        )
        let agent = try await wire.captureAgentPerceptionSnapshot(
            deviceID: outputDeviceID,
            applicationID: outputApplicationID,
            clientKind: .mcp,
            clientInstanceID: "mcp-01"
        )

        #expect(screenshot.png == samplePNG())
        #expect(screenshot.metadata.protocolVersion == TrailProtocolVersion.current)
        #expect(screenshot.metadata.correlationID == "corr-output")
        #expect(screenshot.geometry.devicePhysicalOrientation == nil)
        #expect(snapshot.applicationID == outputApplicationID)
        #expect(snapshot.elements.map(\.elementID) == ["node-0", "node-1"])
        #expect(snapshot.elements[1].parentElementID == "node-0")
        #expect(snapshot.projection == .canonical)
        #expect(agent.projection == .agent)
        #expect(agent.elements.map(\.parentElementID) == [nil, nil])
        #expect(agent.elements.map(\.depth) == [0, 0])
        #expect(agent.elements.map(\.index) == [0, 1])
        #expect(agent.elements[1].stableID == "stable-" + String(repeating: "2", count: 16))

        let inputs = await api.recordedInputs()
        let screenshotInput = try #require(inputs.screenshot.first)
        #expect(screenshotInput.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        switch screenshotInput.body {
        case let .json(body):
            #expect(body.deviceId == outputDeviceID)
            #expect(body.clientKind == .cli)
            #expect(body.clientInstanceId == "cli-01")
        }

        #expect(inputs.perception.count == 2)
        let perceptionInput = try #require(inputs.perception.first)
        #expect(perceptionInput.headers.xTrailProtocolVersion == TrailProtocolVersion.current.description)
        switch perceptionInput.body {
        case let .json(body):
            #expect(body.deviceId == outputDeviceID)
            #expect(body.clientKind == .cli)
            #expect(body.clientInstanceId == "cli-01")
            #expect(body.applicationId == outputApplicationID)
            #expect(body.projection == nil)
        }
        let agentInput = try #require(inputs.perception.last)
        switch agentInput.body {
        case let .json(body):
            #expect(body.clientKind == .mcp)
            #expect(body.clientInstanceId == "mcp-01")
            #expect(body.projection == .agent)
        }
    }

    @Test(
        "Screenshot rejects malformed wire metadata or content",
        arguments: ScreenshotCorruption.allCases
    )
    func screenshotValidation(corruption: ScreenshotCorruption) async {
        let api = OutputAPIStub(screenshotOutput: corruptedScreenshot(corruption))
        let wire = OpenAPIWireClient(
            api: api,
            requestedProtocol: TrailProtocolVersion.current
        )

        do {
            _ = try await wire.captureScreenImage(
                deviceID: outputDeviceID,
                clientKind: .test,
                clientInstanceID: "test-01"
            )
            Issue.record("Expected malformed screenshot wire data to fail")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Screenshot response preserves a typed daemon error")
    func screenshotErrorEnvelopeIsPreserved() async {
        let api = OutputAPIStub(screenshotOutput: .default(
            statusCode: 409,
            .init(
                headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
                body: .json(.init(
                    ok: false,
                    error: .init(
                        code: .applicationNotForeground,
                        message: "The requested application is not in the foreground.",
                        retryable: false,
                        correlationId: "corr-error",
                        details: [.init(key: "applicationId", value: outputApplicationID)],
                        causes: []
                    )
                ))
            )
        ))
        let wire = OpenAPIWireClient(
            api: api,
            requestedProtocol: TrailProtocolVersion.current
        )

        do {
            _ = try await wire.captureScreenImage(
                deviceID: outputDeviceID,
                clientKind: .test,
                clientInstanceID: "test-01"
            )
            Issue.record("Expected the daemon error")
        } catch let error as TrailClientError {
            #expect(error.code == .applicationNotForeground)
            #expect(error.correlationID == "corr-error")
            #expect(error.details == [.init(key: "applicationId", value: outputApplicationID)])
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Perception rejects a projection other than the one requested")
    func perceptionProjectionMismatchIsRejected() async {
        let api = OutputAPIStub(perceptionOutput: .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(samplePerceptionResponse(projection: .agent))
        )))
        let wire = OpenAPIWireClient(
            api: api,
            requestedProtocol: TrailProtocolVersion.current
        )

        do {
            _ = try await wire.capturePerceptionSnapshot(
                deviceID: outputDeviceID,
                applicationID: outputApplicationID,
                clientKind: .test,
                clientInstanceID: "test-01"
            )
            Issue.record("Expected a projection mismatch error")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
            #expect(error.details.contains(.init(key: "received", value: "agent")))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Perception rejects a tree whose parent does not precede its child")
    func invalidPerceptionTreeIsNotPublished() async {
        let api = OutputAPIStub(perceptionOutput: .ok(.init(
            headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
            body: .json(samplePerceptionResponse(invalidParent: true))
        )))
        let wire = OpenAPIWireClient(
            api: api,
            requestedProtocol: TrailProtocolVersion.current
        )

        do {
            _ = try await wire.capturePerceptionSnapshot(
                deviceID: outputDeviceID,
                applicationID: outputApplicationID,
                clientKind: .test,
                clientInstanceID: "test-01"
            )
            Issue.record("Expected an invalid perception tree error")
        } catch let error as TrailClientError {
            #expect(error.code == .protocolMismatch)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }
}

enum ScreenshotCorruption: CaseIterable, Sendable {
    case missingRequiredHeader
    case nonFiniteGeometry
    case incoherentScale
    case mismatchedIHDR
    case mismatchedSHA256
    case oversizedBody
}

private let outputDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let outputApplicationID = "com.example.Sample"

private struct RecordedOutputInputs: Sendable {
    let screen: [Operations.GetScreenInfo.Input]
    let screenshot: [Operations.CaptureScreenImage.Input]
    let perception: [Operations.CapturePerceptionSnapshot.Input]
}

private actor OutputAPIStub: APIProtocol {
    private let exportFailure: any Error
    private(set) var exportCount = 0
    private(set) var lastExportID: String?
    private let screenOutput: Operations.GetScreenInfo.Output
    private let screenshotOutput: Operations.CaptureScreenImage.Output
    private let perceptionOutput: Operations.CapturePerceptionSnapshot.Output
    private var screenInputs: [Operations.GetScreenInfo.Input] = []
    private var screenshotInputs: [Operations.CaptureScreenImage.Input] = []
    private var perceptionInputs: [Operations.CapturePerceptionSnapshot.Input] = []

    init(
        exportFailure: any Error = UnexpectedAPICall.exportCapture,
        screenOutput: Operations.GetScreenInfo.Output = sampleScreenOutput(),
        screenshotOutput: Operations.CaptureScreenImage.Output = sampleScreenshotOutput(),
        perceptionOutput: Operations.CapturePerceptionSnapshot.Output = samplePerceptionOutput()
    ) {
        self.exportFailure = exportFailure
        self.screenOutput = screenOutput
        self.screenshotOutput = screenshotOutput
        self.perceptionOutput = perceptionOutput
    }

    func exportCapture(_ input: Operations.ExportCapture.Input) async throws -> Operations.ExportCapture.Output {
        exportCount += 1
        switch input.body {
        case let .json(request): lastExportID = request.exportId
        }
        throw OpenAPIRuntime.ClientError(
            operationID: "exportCapture",
            operationInput: input,
            causeDescription: "Transport threw an error.",
            underlyingError: exportFailure
        )
    }

    func getScreenInfo(
        _ input: Operations.GetScreenInfo.Input
    ) async throws -> Operations.GetScreenInfo.Output {
        screenInputs.append(input)
        return screenOutput
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input
    ) async throws -> Operations.CaptureScreenImage.Output {
        screenshotInputs.append(input)
        return screenshotOutput
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        perceptionInputs.append(input)
        if case let .json(body) = input.body, body.projection == .agent {
            return .ok(.init(
                headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
                body: .json(samplePerceptionResponse(projection: .agent))
            ))
        }
        return perceptionOutput
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input
    ) async throws -> Operations.PerformInputAction.Output {
        throw UnexpectedAPICall.performInputAction
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input
    ) async throws -> Operations.WaitForSynchronization.Output {
        throw UnexpectedAPICall.waitForSynchronization
    }

    func recordedInputs() -> RecordedOutputInputs {
        RecordedOutputInputs(
            screen: screenInputs,
            screenshot: screenshotInputs,
            perception: perceptionInputs
        )
    }

    func getHealth(
        _ input: Operations.GetHealth.Input
    ) async throws -> Operations.GetHealth.Output {
        throw UnexpectedAPICall.getHealth
    }

    func listDevices(
        _ input: Operations.ListDevices.Input
    ) async throws -> Operations.ListDevices.Output {
        throw UnexpectedAPICall.listDevices
    }

    func listSessions(
        _ input: Operations.ListSessions.Input
    ) async throws -> Operations.ListSessions.Output {
        throw UnexpectedAPICall.listSessions
    }

    func probeSession(
        _ input: Operations.ProbeSession.Input
    ) async throws -> Operations.ProbeSession.Output {
        throw UnexpectedAPICall.probeSession
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input
    ) async throws -> Operations.ShutdownDaemon.Output {
        throw UnexpectedAPICall.shutdownDaemon
    }
}

private enum UnexpectedAPICall: Error {
    case exportCapture
    case getHealth
    case listDevices
    case listSessions
    case probeSession
    case performInputAction
    case waitForSynchronization
    case shutdownDaemon
}

private func sampleScreenOutput() -> Operations.GetScreenInfo.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
        body: .json(.init(
            deviceId: outputDeviceID,
            geometry: sampleWireGeometry(),
            sessionId: "session-output",
            generation: 7,
            capturedAtMonotonicNanoseconds: 42,
            metadata: sampleWireMetadata()
        ))
    ))
}

private func sampleScreenshotOutput() -> Operations.CaptureScreenImage.Output {
    .ok(screenshotOK(png: samplePNG()))
}

private func samplePerceptionOutput() -> Operations.CapturePerceptionSnapshot.Output {
    .ok(.init(
        headers: .init(xTrailProtocolVersion: TrailProtocolVersion.current.description),
        body: .json(samplePerceptionResponse())
    ))
}

private func sampleWireMetadata() -> Components.Schemas.ResponseMetadata {
    .init(
        protocolVersion: .init(
            major: Int(TrailProtocolVersion.current.major), minor: Int(TrailProtocolVersion.current.minor)
        ),
        correlationId: "corr-output"
    )
}

private func sampleWireGeometry() -> Components.Schemas.ScreenGeometry {
    .init(
        viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
        pixelSize: .init(width: 1170, height: 2532),
        scale: 3,
        orientation: .portrait,
        devicePhysicalOrientation: nil
    )
}

private func samplePerceptionResponse(
    projection: Components.Schemas.PerceptionProjection = .canonical,
    invalidParent: Bool = false
) -> Components.Schemas.PerceptionSnapshotResponse {
    let agent = projection == .agent
    return .init(
        snapshotId: "snapshot-output",
        projection: projection,
        deviceId: outputDeviceID,
        applicationId: outputApplicationID,
        geometry: sampleWireGeometry(),
        quality: .complete,
        truncated: false,
        elements: [
            .init(
                elementId: "node-0",
                stableId: "stable-" + String(repeating: "1", count: 64),
                index: 0,
                depth: 0,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
                enabled: true
            ),
            // The agent element travels lean (1.68): short identity, no index or depth.
            .init(
                elementId: "node-1",
                stableId: "stable-" + String(repeating: "2", count: agent ? 16 : 64),
                parentElementId: agent ? nil : invalidParent ? "node-9" : "node-0",
                index: agent ? nil : 1,
                depth: agent ? nil : 1,
                role: .button,
                platformRole: "Button",
                accessibilityIdentifier: "continue",
                label: "Continue",
                frameInScreenPoints: .init(x: 20, y: 40, width: 120, height: 44),
                enabled: true,
                focused: false,
                selected: false
            ),
        ],
        sessionId: "session-output",
        generation: 7,
        mutationSequence: 3,
        capturedAtMonotonicNanoseconds: 42,
        semanticFingerprint: String(repeating: "3", count: 64),
        metadata: sampleWireMetadata()
    )
}

private func corruptedScreenshot(
    _ corruption: ScreenshotCorruption
) -> Operations.CaptureScreenImage.Output {
    var png = samplePNG()
    var sha256 = ScreenshotWireMapper.sha256(png)
    var viewportWidth = 390.0
    var scale = 3.0
    var correlationID: String? = "corr-output"

    switch corruption {
    case .missingRequiredHeader:
        correlationID = nil
    case .nonFiniteGeometry:
        viewportWidth = .infinity
    case .incoherentScale:
        scale = 2
    case .mismatchedIHDR:
        png = samplePNG(width: 1169)
        sha256 = ScreenshotWireMapper.sha256(png)
    case .mismatchedSHA256:
        sha256 = String(repeating: "0", count: 64)
    case .oversizedBody:
        png = Data(repeating: 0, count: ScreenOutputLimits.maximumScreenshotBytes + 1)
        sha256 = ScreenshotWireMapper.sha256(png)
    }

    return .ok(screenshotOK(
        png: png,
        correlationID: correlationID,
        viewportWidth: viewportWidth,
        scale: scale,
        sha256: sha256
    ))
}

private func screenshotOK(
    png: Data,
    correlationID: String? = "corr-output",
    viewportWidth: Double = 390,
    scale: Double = 3,
    sha256: String? = nil
) -> Operations.CaptureScreenImage.Output.Ok {
    .init(
        headers: .init(
            xTrailProtocolVersion: TrailProtocolVersion.current.description,
            xTrailCorrelationID: correlationID,
            xTrailDeviceID: outputDeviceID,
            xTrailSessionID: "session-output",
            xTrailSessionGeneration: 7,
            xTrailCapturedAtNanoseconds: 42,
            xTrailViewportX: 0,
            xTrailViewportY: 0,
            xTrailViewportWidth: viewportWidth,
            xTrailViewportHeight: 844,
            xTrailPixelWidth: 1170,
            xTrailPixelHeight: 2532,
            xTrailScreenScale: scale,
            xTrailScreenOrientation: .portrait,
            xTrailDevicePhysicalOrientation: nil,
            xTrailContentSHA256: sha256 ?? ScreenshotWireMapper.sha256(png)
        ),
        body: .png(.init(png))
    )
}

private func samplePNG(width: UInt32 = 1170, height: UInt32 = 2532) -> Data {
    var data = Data([137, 80, 78, 71, 13, 10, 26, 10])
    appendBigEndian(13, to: &data)
    data.append(contentsOf: Array("IHDR".utf8))
    appendBigEndian(width, to: &data)
    appendBigEndian(height, to: &data)
    data.append(contentsOf: [8, 6, 0, 0, 0])
    data.append(contentsOf: [0, 0, 0, 0])
    return data
}

private func appendBigEndian(_ value: UInt32, to data: inout Data) {
    data.append(UInt8((value >> 24) & 0xff))
    data.append(UInt8((value >> 16) & 0xff))
    data.append(UInt8((value >> 8) & 0xff))
    data.append(UInt8(value & 0xff))
}
