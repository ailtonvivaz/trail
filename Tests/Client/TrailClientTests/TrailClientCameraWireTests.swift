import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient Camera wire")
struct TrailClientCameraWireTests {
    @Test("A device selector resolves to the canonical Camera response identity")
    func selectorResolvesToCanonicalDevice() async throws {
        let api = CameraAPIStub(responseDeviceID: cameraDeviceID)
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.describeCamera(
            deviceID: "@started",
            clientKind: .test,
            clientInstanceID: "test-camera-selector",
        )

        #expect(result.deviceID == cameraDeviceID)
    }

    @Test("Describe maps honest surface coverage and canonical frame geometry")
    func describeMapsCoverageAndGeometry() async throws {
        let api = CameraAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.describeCamera(
            deviceID: cameraDeviceID,
            clientKind: .cli,
            clientInstanceID: "cli-camera-describe",
        )

        #expect(result.description.surfaces.map(\.id) == ["preview", "picker"])
        #expect(result.description.surfaces.map(\.supported) == [true, false])
        #expect(result.description.previewOrigin == .deviceFrame)
        #expect(result.description.frame?.width == 1080)
        #expect(result.description.frame?.height == 1440)
        #expect(result.description.frame?.safeArea == .init(
            x: 210,
            y: 0,
            width: 660,
            height: 1440,
        ))
        #expect(result.description.frame?.source == .trailCanonical)
        // A daemon before 1.40 sends no fitSources: every supported source took the fit.
        #expect(result.description.fitSources == [.image, .video, .webcam])
        // Likewise for mirrorSources (absent on older daemons).
        #expect(result.description.mirrorSources == [.image, .video, .webcam])
    }

    @Test("Set maps protocol, identity, application, source, and transaction")
    func setMapsRequestAndResult() async throws {
        let api = CameraAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)
        let selection = try CameraSourceSelection(
            source: CameraSource(kind: .video, path: "/tmp/clip.mov", fit: .cover, mirror: true),
            applicationID: cameraApplicationID,
        )

        let result = try await wire.setCameraSource(
            deviceID: cameraDeviceID,
            selection: selection,
            clientKind: .cli,
            clientInstanceID: "cli-camera-01",
        )

        let input = try #require(await api.recordedInput())
        #expect(input.headers.xTrailProtocolVersion == currentCameraProtocolText)
        let body: Components.Schemas.CameraSetSourceRequest = switch input.body {
        case let .json(body): body
        }
        #expect(body.deviceId == cameraDeviceID)
        #expect(body.clientKind == .cli)
        #expect(body.clientInstanceId == "cli-camera-01")
        #expect(body.applicationId == cameraApplicationID)
        #expect(body.source.kind == .video)
        #expect(body.source.path == "/tmp/clip.mov")
        #expect(body.source.fit == .cover)
        #expect(body.source.mirror == true)
        #expect(result.deviceID == cameraDeviceID)
        #expect(result.report.operation == .setSource)
        #expect(result.report.disposition == .committed)
        #expect(result.report.current.pendingSource?.kind == .video)
    }

    @Test("Preview maps bounded request and raw image metadata")
    func previewMapsRequestAndFrame() async throws {
        let api = CameraAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.captureCameraPreview(
            deviceID: cameraDeviceID,
            request: CameraPreviewRequest(maxWidth: 320, format: .png),
            clientKind: .cli,
            clientInstanceID: "cli-camera-preview",
        )

        let input = try #require(await api.recordedPreviewInput())
        let body: Components.Schemas.CameraPreviewRequest = switch input.body {
        case let .json(body): body
        }
        #expect(input.headers.xTrailProtocolVersion == currentCameraProtocolText)
        #expect(body.deviceId == cameraDeviceID)
        #expect(body.maxWidth == 320)
        #expect(body.format == .png)
        let frame = try #require(result.frame)
        #expect(frame.data == Data([1, 2, 3]))
        #expect(frame.width == 320)
        #expect(frame.height == 240)
        #expect(frame.safeArea == .init(x: 0, y: 10, width: 320, height: 220))
    }

    @Test("Android describe, pending mutation, and preview preserve the contract")
    func androidContractRoundTrip() async throws {
        let api = CameraAPIStub(
            responseDeviceID: androidCameraDeviceID,
            androidContract: true,
        )
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let described = try await wire.describeCamera(
            deviceID: androidCameraDeviceID,
            clientKind: .test,
            clientInstanceID: "test-camera-android",
        )
        #expect(described.description.requiresColdBoot == [.video, .webcam])
        #expect(described.description.fitSources == [.image, .video])
        #expect(described.description.mirrorSources.isEmpty)
        #expect(described.description.coldBootPolicy == .userApprovalRequired)
        #expect(described.description.coldBootHint == "-camera-back imagefile:/tmp/trail/source.png")
        #expect(described.description.appliesOn == .nextCameraOpen)
        #expect(described.description.previewOrigin == .injectedSource)
        #expect(described.description.frame?.source == .platformDictated)

        let configured = try await wire.setCameraSource(
            deviceID: androidCameraDeviceID,
            selection: .init(
                source: CameraSource(kind: .video, path: "/tmp/clip.mov"),
                applicationID: cameraApplicationID,
            ),
            clientKind: .test,
            clientInstanceID: "test-camera-android",
        )
        #expect(configured.report.current.state == .pending)
        #expect(
            configured.report.current.diagnostic?.fields.first {
                $0.key == "requiredFlag"
            }?.value == "-camera-back videofile:/tmp/clip.mov",
        )

        let preview = try await wire.captureCameraPreview(
            deviceID: androidCameraDeviceID,
            request: CameraPreviewRequest(),
            clientKind: .test,
            clientInstanceID: "test-camera-android",
        )
        #expect(preview.frame?.origin == .injectedSource)
        #expect(preview.frame?.width == 640)
        #expect(preview.frame?.height == 480)
        #expect(preview.frame?.safeArea == .init(x: 0, y: 0, width: 360, height: 480))
    }

    @Test("Code reads preserve no-frame distinct from an empty detection")
    func codeReadPreservesAbsentFrame() async throws {
        let api = CameraAPIStub()
        let wire = OpenAPIWireClient(api: api, requestedProtocol: .current)

        let result = try await wire.readCameraCodes(
            deviceID: cameraDeviceID,
            clientKind: .cli,
            clientInstanceID: "cli-camera-codes",
        )

        #expect(result.codes == nil)
        #expect(result.metadata.protocolVersion == .current)
    }
}

private let cameraDeviceID = "ios-simulator:11111111-2222-3333-4444-555555555555"
private let androidCameraDeviceID = "android-emulator:Pixel_9_API_36"
private let cameraApplicationID = "com.example.Sample"
private let currentCameraProtocolText = TrailProtocolVersion.current.description
private let currentCameraWireProtocol = Components.Schemas.ProtocolVersion(
    major: Int(TrailProtocolVersion.current.major),
    minor: Int(TrailProtocolVersion.current.minor)
)

private actor CameraAPIStub: APIProtocol {
    private let responseDeviceID: String
    private let androidContract: Bool
    private var input: Operations.SetCameraSource.Input?
    private var previewInput: Operations.CaptureCameraPreview.Input?

    init(responseDeviceID: String = cameraDeviceID, androidContract: Bool = false) {
        self.responseDeviceID = responseDeviceID
        self.androidContract = androidContract
    }

    func describeCamera(
        _ input: Operations.DescribeCamera.Input,
    ) async throws -> Operations.DescribeCamera.Output {
        _ = input
        let description: Components.Schemas.CameraDescription = if androidContract {
            .init(
                supportedSources: [.image, .video, .webcam],
                requiresColdBoot: [.video, .webcam],
                fitSources: [.image, .video],
                mirrorSources: [],
                coldBootPolicy: .userApprovalRequired,
                coldBootHint: "-camera-back imagefile:/tmp/trail/source.png",
                appliesOn: .nextCameraOpen,
                surfaces: [.init(id: "preview", supported: true)],
                previewOrigin: .injectedSource,
                frame: .init(
                    width: 640,
                    height: 480,
                    safeArea: .init(x: 0, y: 0, width: 360, height: 480),
                    source: .platformDictated,
                ),
                runtime: .init(state: .off),
                warnings: [],
            )
        } else {
            .init(
                supportedSources: [.image, .video, .webcam],
                requiresColdBoot: [],
                coldBootPolicy: .unsupported,
                appliesOn: .immediate,
                surfaces: [
                    .init(id: "preview", supported: true),
                    .init(id: "picker", supported: false, note: "Outside the current surface."),
                ],
                previewOrigin: .deviceFrame,
                frame: .init(
                    width: 1080,
                    height: 1440,
                    safeArea: .init(x: 210, y: 0, width: 660, height: 1440),
                    source: .trailCanonical,
                ),
                runtime: .init(state: .off),
                warnings: [],
            )
        }
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: currentCameraProtocolText),
            body: .json(.init(
                deviceId: responseDeviceID,
                sessionId: "session-camera",
                generation: 7,
                description: description,
                metadata: .init(
                    protocolVersion: currentCameraWireProtocol,
                    correlationId: "corr-camera-describe",
                ),
            )),
        ))
    }

    func setCameraSource(
        _ input: Operations.SetCameraSource.Input,
    ) async throws -> Operations.SetCameraSource.Output {
        self.input = input
        let previous = Components.Schemas.CameraRuntimeSnapshot(state: .off)
        let source = Components.Schemas.CameraSource(
            kind: .video,
            path: "/tmp/clip.mov",
            fit: .cover,
        )
        let current = Components.Schemas.CameraRuntimeSnapshot(
            state: .pending,
            pendingSource: source,
            applicationId: cameraApplicationID,
            diagnostic: androidContract
                ? .init(
                    code: "android_camera_cold_boot_required",
                    message: "Camera source requires a caller-approved cold boot.",
                    fields: [
                        .init(
                            key: "requiredFlag",
                            value: "-camera-back videofile:/tmp/clip.mov",
                        ),
                    ],
                )
                : nil,
        )
        return .ok(.init(
            headers: .init(xTrailProtocolVersion: currentCameraProtocolText),
            body: .json(.init(
                deviceId: responseDeviceID,
                sessionId: "session-camera",
                generation: 7,
                report: .init(
                    operation: .setSource,
                    disposition: .committed,
                    previous: previous,
                    current: current,
                ),
                metadata: .init(
                    protocolVersion: currentCameraWireProtocol,
                    correlationId: "corr-camera-set",
                ),
            )),
        ))
    }

    func recordedInput() -> Operations.SetCameraSource.Input? { input }

    func captureCameraPreview(
        _ input: Operations.CaptureCameraPreview.Input,
    ) async throws -> Operations.CaptureCameraPreview.Output {
        previewInput = input
        return .ok(.init(
            headers: .init(
                xTrailProtocolVersion: currentCameraProtocolText,
                cacheControl: .noStore,
                xTrailCorrelationID: "corr-camera-preview",
                xTrailDeviceID: responseDeviceID,
                xTrailSessionID: "session-camera",
                xTrailSessionGeneration: 8,
                xTrailCameraPreviewOrigin: androidContract ? .injectedSource : .deviceFrame,
                xTrailPixelWidth: androidContract ? 640 : 320,
                xTrailPixelHeight: androidContract ? 480 : 240,
                xTrailSafeAreaX: 0,
                xTrailSafeAreaY: androidContract ? 0 : 10,
                xTrailSafeAreaWidth: androidContract ? 360 : 320,
                xTrailSafeAreaHeight: androidContract ? 480 : 220,
            ),
            body: .png(.init(Data([1, 2, 3]))),
        ))
    }

    func readCameraCodes(
        _ input: Operations.ReadCameraCodes.Input,
    ) async throws -> Operations.ReadCameraCodes.Output {
        _ = input
        return .ok(.init(
            headers: .init(
                xTrailProtocolVersion: currentCameraProtocolText,
                cacheControl: .noStore,
            ),
            body: .json(.init(
                deviceId: responseDeviceID,
                sessionId: "session-camera",
                generation: 8,
                codes: nil,
                metadata: .init(
                    protocolVersion: currentCameraWireProtocol,
                    correlationId: "corr-camera-codes",
                ),
            )),
        ))
    }

    func recordedPreviewInput() -> Operations.CaptureCameraPreview.Input? { previewInput }

    func getHealth(_ input: Operations.GetHealth.Input) async throws -> Operations.GetHealth.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func listDevices(_ input: Operations.ListDevices.Input) async throws -> Operations.ListDevices.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func listSessions(_ input: Operations.ListSessions.Input) async throws -> Operations.ListSessions.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func probeSession(_ input: Operations.ProbeSession.Input) async throws -> Operations.ProbeSession.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func getScreenInfo(_ input: Operations.GetScreenInfo.Input) async throws -> Operations.GetScreenInfo.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func captureScreenImage(
        _ input: Operations.CaptureScreenImage.Input,
    ) async throws -> Operations.CaptureScreenImage.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func capturePerceptionSnapshot(
        _ input: Operations.CapturePerceptionSnapshot.Input,
    ) async throws -> Operations.CapturePerceptionSnapshot.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func performInputAction(
        _ input: Operations.PerformInputAction.Input,
    ) async throws -> Operations.PerformInputAction.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func waitForSynchronization(
        _ input: Operations.WaitForSynchronization.Input,
    ) async throws -> Operations.WaitForSynchronization.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }

    func shutdownDaemon(
        _ input: Operations.ShutdownDaemon.Input,
    ) async throws -> Operations.ShutdownDaemon.Output {
        _ = input
        throw UnexpectedCameraAPICall()
    }
}

private struct UnexpectedCameraAPICall: Error {}
