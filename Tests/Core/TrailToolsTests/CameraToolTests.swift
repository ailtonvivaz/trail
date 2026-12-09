import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools Camera")
struct CameraToolTests {
    @Test("Camera selection validates and preserves canonical coding keys")
    func selectionRoundTrip() throws {
        let source = try CameraSource(
            kind: .image,
            path: "/tmp/trail-camera.png",
            fit: .cover,
        )
        let selection = try CameraSourceSelection(
            source: source,
            applicationID: "com.example.CameraApp",
        )

        let encoded = try JSONEncoder().encode(selection)
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any],
        )
        let encodedSource = try #require(object["source"] as? [String: Any])

        #expect(object["applicationId"] as? String == selection.applicationID)
        #expect(object["applicationID"] == nil)
        #expect(encodedSource["path"] as? String == source.path)
        #expect(encodedSource["webcamId"] == nil)
        #expect(try JSONDecoder().decode(CameraSourceSelection.self, from: encoded) == selection)
    }

    @Test(
        "Camera models reject invalid source and application values",
        arguments: InvalidCameraInput.allCases,
    )
    private func rejectsInvalidInput(_ invalid: InvalidCameraInput) {
        do {
            try invalid.construct()
            Issue.record("Expected \(invalid) to fail validation")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
            #expect(error.details == [.init(key: "field", value: invalid.field)])
        } catch {
            Issue.record("Expected TrailError, received \(error)")
        }
    }

    @Test("Camera explicitly has no cold-boot execution path")
    func coldBootIsUnsupported() {
        let description = CameraCapabilityDescription(
            supportedSources: CameraSourceKind.allCases,
            runtime: CameraRuntimeSnapshot(state: .off),
        )

        #expect(description.requiresColdBoot.isEmpty)
        #expect(description.coldBootPolicy == .unsupported)
        #expect(description.appliesOn == .immediate)
    }

    @Test("Camera represents caller-approved Android cold boot without executing it")
    func androidColdBootDescription() throws {
        let description = CameraCapabilityDescription(
            supportedSources: CameraSourceKind.allCases,
            requiresColdBoot: [.video, .webcam],
            coldBootPolicy: .userApprovalRequired,
            coldBootHint: "-camera-back imagefile:/tmp/trail/source.png",
            appliesOn: .nextCameraOpen,
            previewOrigin: .injectedSource,
            frame: .init(
                width: 640,
                height: 480,
                safeArea: .init(x: 0, y: 0, width: 360, height: 480),
                source: .platformDictated,
            ),
            runtime: .init(state: .pending),
        )

        let encoded = try JSONEncoder().encode(description)
        let decoded = try JSONDecoder().decode(
            CameraCapabilityDescription.self,
            from: encoded,
        )
        #expect(decoded == description)
        #expect(decoded.coldBootHint?.hasPrefix("-camera-back imagefile:") == true)
        #expect(decoded.previewOrigin == .injectedSource)
    }

    @Test("Host Camera catalog preserves stable identity, observability and diagnostics")
    func hostCameraCatalogRoundTrip() throws {
        let diagnostic = SafeDiagnostic(
            code: "camera_authorization_not_applicable",
            message: "Host Camera authorization is not applicable to this provider.",
            fields: [.init(key: "providerId", value: "android-emulator-tools")],
        )
        let device = try HostCameraDevice(
            id: "webcam0",
            name: "Host Camera",
            kind: .unknown,
            supported: true,
            selected: true,
            isDefault: nil,
            diagnostics: [diagnostic],
        )
        let catalog = try HostCameraCatalog(
            authorization: .notApplicable,
            devices: [device],
            diagnostics: [diagnostic],
        )

        let encoded = try JSONEncoder().encode(catalog)
        let decoded = try JSONDecoder().decode(HostCameraCatalog.self, from: encoded)

        #expect(decoded == catalog)
        #expect(decoded.authorization == .notApplicable)
        #expect(decoded.devices.first?.id == "webcam0")
        #expect(decoded.devices.first?.selected == true)
        #expect(decoded.devices.first?.isDefault == nil)
        #expect(decoded.devices.first?.diagnostics == [diagnostic])
    }

    @Test("Host Camera catalog rejects unstable and duplicate identifiers")
    func hostCameraCatalogValidation() throws {
        #expect(throws: TrailError.self) {
            _ = try HostCameraDevice(
                id: " webcam0",
                name: "Host Camera",
                kind: .external,
                supported: true,
            )
        }
        let duplicate = try HostCameraDevice(
            id: "stable-camera-id",
            name: "Host Camera",
            kind: .external,
            supported: true,
        )
        #expect(throws: TrailError.self) {
            _ = try HostCameraCatalog(
                authorization: .authorized,
                devices: [duplicate, duplicate],
            )
        }
    }

    @Test("Camera preview and code contracts are bounded")
    func inspectionContractsAreBounded() throws {
        #expect(throws: TrailError.self) { try CameraPreviewRequest(maxWidth: 0) }
        #expect(throws: TrailError.self) {
            try CameraPreviewRequest(maxWidth: CameraToolLimits.maximumPreviewWidth + 1)
        }
        #expect(throws: TrailError.self) {
            try CameraFrameCode(
                payload: String(repeating: "x", count: CameraToolLimits.maximumCodePayloadBytes + 1),
            )
        }
        #expect(try CameraCodesPayload(codes: nil).codes == nil)
        #expect(try CameraCodesPayload(codes: []).codes == [])
    }

    @Test("Toolbox binds every Camera result to the exact Session generation")
    func toolboxPreservesSessionIdentity() async throws {
        let fixture = try CameraToolRuntimeFixture(nativeIdentifier: "CAMERA-DISPATCH")
        let provider = RecordingCameraToolProvider()
        let toolbox = try TrailToolbox(providers: [provider])
        let selection = try CameraSourceSelection(
            source: CameraSource(kind: .video, path: "/tmp/trail-camera.mov"),
            applicationID: "com.example.CameraApp",
        )

        let results = try await fixture.runtime.withSession(
            deviceID: fixture.deviceID,
            owner: fixture.owner,
        ) { access in
            let described = try await toolbox.describeCamera(using: access)
            let configured = try await toolbox.setCameraSource(selection, using: access)
            let health = try await toolbox.cameraRuntimeHealth(using: access)
            let restarted = try await toolbox.restartCameraRuntime(using: access)
            let released = try await toolbox.releaseCameraRuntime(using: access)
            let confirmed = try await toolbox.confirmCameraActive(using: access)
            let preview = try await toolbox.cameraPreview(
                CameraPreviewRequest(),
                using: access,
            )
            let codes = try await toolbox.readCameraCodes(using: access)
            let cleared = try await toolbox.clearCamera(using: access)
            return (
                access,
                described,
                configured,
                health,
                restarted,
                released,
                confirmed,
                preview,
                codes,
                cleared,
            )
        }

        let expectedDeviceID = results.0.deviceID
        let expectedSessionID = results.0.sessionID
        let expectedGeneration = results.0.generation
        #expect(results.1.deviceID == expectedDeviceID)
        #expect(results.1.sessionID == expectedSessionID)
        #expect(results.1.generation == expectedGeneration)
        #expect(results.2.deviceID == expectedDeviceID)
        #expect(results.2.sessionID == expectedSessionID)
        #expect(results.2.generation == expectedGeneration)
        #expect(results.3.deviceID == expectedDeviceID)
        #expect(results.3.sessionID == expectedSessionID)
        #expect(results.3.generation == expectedGeneration)
        #expect(results.4.sessionID == expectedSessionID)
        #expect(results.4.generation == expectedGeneration)
        #expect(results.5.sessionID == expectedSessionID)
        #expect(results.5.generation == expectedGeneration)
        #expect(results.6.sessionID == expectedSessionID)
        #expect(results.6.generation == expectedGeneration)
        #expect(results.7.sessionID == expectedSessionID)
        #expect(results.7.generation == expectedGeneration)
        #expect(results.7.frame == nil)
        #expect(results.8.sessionID == expectedSessionID)
        #expect(results.8.generation == expectedGeneration)
        #expect(results.8.codes == [])
        #expect(results.9.sessionID == expectedSessionID)
        #expect(results.9.generation == expectedGeneration)

        let contexts = await provider.recordedContexts()
        #expect(contexts.count == 9)
        #expect(contexts.allSatisfy { $0.deviceID == expectedDeviceID })
        #expect(contexts.allSatisfy { $0.sessionID == expectedSessionID })
        #expect(contexts.allSatisfy { $0.generation == expectedGeneration })

        let snapshot = try #require(await (fixture.runtime.sessionSnapshots()).first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await fixture.runtime.shutdown()
    }

    @Test("Cancellation prevents a Camera result from escaping the Toolbox")
    func toolboxPropagatesCancellation() async throws {
        let fixture = try CameraToolRuntimeFixture(nativeIdentifier: "CAMERA-CANCEL")
        let entered = CameraTestLatch()
        let provider = SuspendingCameraToolProvider(entered: entered)
        let toolbox = try TrailToolbox(providers: [provider])
        try await closingOnExit({ _ = await fixture.runtime.shutdown() }) {
            try await fixture.runtime.withSessionHandle(
                deviceID: fixture.deviceID,
                owner: fixture.owner,
            ) { handle in
                let task = Task {
                    try await toolbox.describeCamera(using: handle.access)
                }

                await entered.wait()
                task.cancel()
                do {
                    _ = try await task.value
                    Issue.record("Expected cancellation")
                } catch is CancellationError {
                    // Cancellation remains cancellation rather than a typed provider failure.
                } catch {
                    Issue.record("Expected CancellationError, received \(error)")
                }
            }
        }
    }
}

private enum InvalidCameraInput: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case imageWithoutPath
    case imageWithWebcamID
    case videoWithPaddedPath
    case webcamWithPath
    case webcamWithEmptyID
    case oversizedPath
    case paddedApplicationID

    var testDescription: String { rawValue }

    var field: String {
        switch self {
        case .imageWithoutPath, .videoWithPaddedPath, .webcamWithPath, .oversizedPath:
            "path"
        case .imageWithWebcamID, .webcamWithEmptyID:
            "webcamId"
        case .paddedApplicationID:
            "applicationId"
        }
    }

    func construct() throws {
        switch self {
        case .imageWithoutPath:
            _ = try CameraSource(kind: .image)
        case .imageWithWebcamID:
            _ = try CameraSource(kind: .image, path: "/tmp/image.png", webcamID: "camera-1")
        case .videoWithPaddedPath:
            _ = try CameraSource(kind: .video, path: " /tmp/video.mov")
        case .webcamWithPath:
            _ = try CameraSource(kind: .webcam, path: "/tmp/image.png")
        case .webcamWithEmptyID:
            _ = try CameraSource(kind: .webcam, webcamID: "")
        case .oversizedPath:
            _ = try CameraSource(
                kind: .image,
                path: String(repeating: "p", count: CameraToolLimits.maximumPathBytes + 1),
            )
        case .paddedApplicationID:
            _ = try CameraSourceSelection(
                source: CameraSource(kind: .webcam),
                applicationID: " com.example.CameraApp",
            )
        }
    }
}

private struct CameraToolRuntimeFixture: Sendable {
    let deviceID: DeviceID
    let runtime: RuntimeCoordinator
    let owner: SessionOwnerRequest

    init(nativeIdentifier: String) throws {
        deviceID = try DeviceID(
            namespace: .iOSSimulator,
            nativeIdentifier: nativeIdentifier,
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Camera Tool Test Device",
            runtime: "test-runtime",
            observedState: .started,
            bootIdentity: "boot-\(nativeIdentifier)",
            observedMonotonicNanoseconds: 1,
        )
        runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-\(nativeIdentifier)",
            adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
        )
        owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "camera-tool-tests",
            operation: "tools.camera",
            correlationID: nativeIdentifier,
        )
    }
}

private actor RecordingCameraToolProvider: CameraToolProvider {
    nonisolated let providerID = "recording-camera-tools"
    nonisolated let namespace = DeviceNamespace.iOSSimulator
    private var contexts: [ToolSessionContext] = []

    func recordedContexts() -> [ToolSessionContext] {
        contexts
    }

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        []
    }

    func describeCamera(
        for context: ToolSessionContext,
    ) async throws -> CameraCapabilityDescription {
        contexts.append(context)
        return Self.description
    }

    func setCameraSource(
        _: CameraSourceSelection,
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        contexts.append(context)
        return Self.mutation(.setSource)
    }

    func clearCamera(for context: ToolSessionContext) async throws -> CameraMutationPayload {
        contexts.append(context)
        return Self.mutation(.clear)
    }

    func cameraRuntimeHealth(
        for context: ToolSessionContext,
    ) async throws -> CameraRuntimeHealthPayload {
        contexts.append(context)
        return CameraRuntimeHealthPayload(healthy: true, runtime: Self.runtime)
    }

    func restartCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        contexts.append(context)
        return Self.mutation(.restartRuntime)
    }

    func releaseCameraRuntime(
        for context: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        contexts.append(context)
        return Self.mutation(.releaseRuntime)
    }

    func confirmCameraActive(
        for context: ToolSessionContext,
    ) async throws -> CameraActivationConfirmationPayload {
        contexts.append(context)
        return CameraActivationConfirmationPayload(confirmed: true, runtime: Self.runtime)
    }

    func cameraPreview(
        _: CameraPreviewRequest,
        for context: ToolSessionContext,
    ) async throws -> CameraPreviewPayload {
        contexts.append(context)
        return CameraPreviewPayload(frame: nil)
    }

    func readCameraCodes(for context: ToolSessionContext) async throws -> CameraCodesPayload {
        contexts.append(context)
        return try CameraCodesPayload(codes: [])
    }

    private static let runtime = CameraRuntimeSnapshot(state: .active, processID: 4242)

    private static let description = CameraCapabilityDescription(
        supportedSources: CameraSourceKind.allCases,
        runtime: runtime,
    )

    private static func mutation(_ operation: CameraMutationOperation) -> CameraMutationPayload {
        CameraMutationPayload(
            report: CameraTransactionReport(
                operation: operation,
                disposition: .committed,
                previous: runtime,
                current: runtime,
            ),
        )
    }
}

private struct SuspendingCameraToolProvider: CameraToolProvider {
    let providerID = "suspending-camera-tools"
    let namespace = DeviceNamespace.iOSSimulator
    let entered: CameraTestLatch

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        []
    }

    func describeCamera(for _: ToolSessionContext) async throws -> CameraCapabilityDescription {
        await entered.signal()
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return CameraCapabilityDescription(
            supportedSources: [],
            runtime: CameraRuntimeSnapshot(state: .off),
        )
    }

    func setCameraSource(
        _: CameraSourceSelection,
        for _: ToolSessionContext,
    ) async throws -> CameraMutationPayload {
        Self.unreachableMutation(.setSource)
    }

    func clearCamera(for _: ToolSessionContext) async throws -> CameraMutationPayload {
        Self.unreachableMutation(.clear)
    }

    func cameraRuntimeHealth(
        for _: ToolSessionContext,
    ) async throws -> CameraRuntimeHealthPayload {
        CameraRuntimeHealthPayload(healthy: false, runtime: CameraRuntimeSnapshot(state: .off))
    }

    func restartCameraRuntime(for _: ToolSessionContext) async throws -> CameraMutationPayload {
        Self.unreachableMutation(.restartRuntime)
    }

    func releaseCameraRuntime(for _: ToolSessionContext) async throws -> CameraMutationPayload {
        Self.unreachableMutation(.releaseRuntime)
    }

    func confirmCameraActive(
        for _: ToolSessionContext,
    ) async throws -> CameraActivationConfirmationPayload {
        CameraActivationConfirmationPayload(
            confirmed: false,
            runtime: CameraRuntimeSnapshot(state: .off),
        )
    }

    func cameraPreview(
        _: CameraPreviewRequest,
        for _: ToolSessionContext,
    ) async throws -> CameraPreviewPayload {
        CameraPreviewPayload(frame: nil)
    }

    func readCameraCodes(for _: ToolSessionContext) async throws -> CameraCodesPayload {
        try CameraCodesPayload(codes: nil)
    }

    private static func unreachableMutation(
        _ operation: CameraMutationOperation,
    ) -> CameraMutationPayload {
        let runtime = CameraRuntimeSnapshot(state: .off)
        return CameraMutationPayload(
            report: CameraTransactionReport(
                operation: operation,
                disposition: .unchanged,
                previous: runtime,
                current: runtime,
            ),
        )
    }
}

private actor CameraTestLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        guard !signaled else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}
