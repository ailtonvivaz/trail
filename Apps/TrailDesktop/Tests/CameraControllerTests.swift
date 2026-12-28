import Foundation
import Testing
@testable import TrailDesktop

@Suite("Camera controller", .serialized)
@MainActor
struct CameraControllerTests {
    @Test("An instance uses only its generated sources and reports QR presence without returning the text")
    func instanceSources() async throws {
        let blue = DesktopCameraSource(kind: .blue, path: nil, webcamID: nil, fit: .contain)
        let initial = DesktopCameraRuntime(
            state: .active, hasQRCode: false, activeSource: blue, pendingSource: nil,
            applicationID: "com.example.app", processID: nil, diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { _ in
                cameraDescription(
                    previewOrigin: nil, runtime: initial, requiresColdBoot: [],
                    coldBootPolicy: .unsupported, fitSources: [], mirrorSources: [], sources: [.blue, .red]
                )
            },
            setOperation: { app, source in
                var reported = source
                reported.qr = nil
                return cameraMutation(
                    operation: .setSource,
                    runtime: DesktopCameraRuntime(
                        state: .active, hasQRCode: source.qr != nil, activeSource: reported, pendingSource: nil,
                        applicationID: app, processID: nil, diagnostic: nil
                    )
                )
            },
            health: DesktopCameraHealth(healthy: true, runtime: initial)
        )
        let controller = CameraController(deviceID: "device", service: service, isInstance: true)
        await controller.activate(applicationID: "com.example.app")
        try await waitForState(controller) { $0 == .ready }
        #expect(controller.isReplacing)
        #expect(!controller.supportsClear)
        controller.selectSourceKind(.webcam)
        #expect(controller.selectedSourceKind == .blue)
        controller.selectSourceKind(.red)
        try await waitUntil { controller.runtime?.activeSource?.kind == .red && !controller.isMutating }
        controller.applyTestSource(qr: String(repeating: "é", count: 129))
        #expect(!controller.isMutating)
        controller.applyTestSource(qr: "sample")
        try await waitUntil { controller.runtime?.hasQRCode == true && !controller.isMutating }
        #expect(await service.lastSelection()?.source.qr == "sample")
        #expect(controller.runtime?.activeSource?.qr == nil)
        controller.applyTestSource()
        try await waitUntil { controller.runtime?.hasQRCode == false && !controller.isMutating }
        controller.clear()
        await controller.deactivate()
        #expect(await service.clearCount() == 0)
    }

    @Test("Leaving the Tool cancels presentation work without clearing or releasing the source")
    func deactivatePreservesRuntimeOwnership() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service)

        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        await controller.deactivate()

        #expect(controller.presentationState == .inactive)
        #expect(await service.clearCount() == 0)
        #expect(await service.releaseCount() == 0)
    }

    @Test("A file source remains pending until the daemon confirms it is active")
    func filePendingAndConfirmation() async throws {
        let service = CameraServiceStub(
            setOperation: { applicationID, source in
                cameraMutation(
                    operation: .setSource,
                    runtime: DesktopCameraRuntime(
                        state: .pending,
                        activeSource: nil,
                        pendingSource: source,
                        applicationID: applicationID,
                        processID: 42,
                        diagnostic: nil
                    )
                )
            },
            confirmationOperation: {
                (
                    true,
                    DesktopCameraRuntime(
                        state: .active,
                        activeSource: DesktopCameraSource(
                            kind: .video,
                            path: "/tmp/fixture.mov",
                            webcamID: nil,
                            fit: .cover
                        ),
                        pendingSource: nil,
                        applicationID: "app.example",
                        processID: 42,
                        diagnostic: nil
                    )
                )
            }
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.video)
        controller.selectFit(.cover)
        controller.selectFile(URL(fileURLWithPath: "/tmp/fixture.mov"))
        controller.applySelectedFile()
        try await waitUntil { controller.runtime?.state == .pending && !controller.isMutating }

        let selection = try #require(await service.lastSelection())
        #expect(selection.applicationID == "app.example")
        #expect(selection.source.kind == .video)
        #expect(selection.source.fit == .cover)
        #expect(controller.canConfirm)

        controller.confirmActive()
        try await waitUntil { controller.runtime?.state == .active && !controller.isMutating }
        #expect(controller.lastActivationConfirmed == true)
        await controller.stop()
    }

    @Test("A selected host camera is applied by stable identifier")
    func appliesSelectedHostCamera() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.webcam)
        controller.selectWebcam(id: "host-camera-42")
        #expect(controller.canApplyWebcam)
        controller.applySelectedWebcam()
        try await waitUntil { !controller.isMutating && controller.runtime?.state == .active }

        let selection = try #require(await service.lastSelection())
        #expect(selection.applicationID == "app.example")
        #expect(selection.source.kind == .webcam)
        #expect(selection.source.path == nil)
        #expect(selection.source.webcamID == "host-camera-42")
        #expect(!controller.canRestartRuntime)
        // The restart is offered, never asked on its own: the tab shows a button for it.
        #expect(controller.coldBootRequest == nil)
        #expect(controller.canRequestColdBoot)
        await controller.stop()
    }

    @Test("A pending cold-boot source requires approval and reconciles the fresh session")
    func coldBootApprovalAndReconciliation() async throws {
        let source = DesktopCameraSource(
            kind: .webcam,
            path: nil,
            webcamID: "host-camera-42",
            fit: .contain
        )
        let pending = DesktopCameraRuntime(
            state: .pending,
            activeSource: nil,
            pendingSource: source,
            applicationID: "app.example",
            processID: nil,
            diagnostic: nil
        )
        let active = DesktopCameraRuntime(
            state: .active,
            activeSource: source,
            pendingSource: nil,
            applicationID: "app.example",
            processID: 42,
            diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(
                    generation: UInt64(call),
                    runtime: call >= 3 ? active : (call == 2 ? pending : cameraRuntime(.off))
                )
            },
            setOperation: { _, _ in
                cameraMutation(operation: .setSource, runtime: pending)
            },
            confirmationOperation: { (true, active) },
            health: DesktopCameraHealth(healthy: true, runtime: active)
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.webcam)
        controller.selectWebcam(id: "host-camera-42")
        controller.applySelectedWebcam()
        try await waitUntil { controller.needsColdBoot && !controller.isMutating }
        #expect(controller.coldBootRequest == nil)
        controller.requestColdBootConfirmation()
        #expect(controller.coldBootRequest != nil)

        let request = try #require(controller.acceptColdBootConfirmation())
        #expect(request.applicationID == "app.example")
        #expect(request.source == source)

        try await controller.reconcileAfterColdBoot(request)

        #expect(controller.presentationState == .ready)
        #expect(controller.description?.generation == 3)
        #expect(controller.runtime == active)
        #expect(controller.health?.healthy == true)
        #expect(controller.lastActivationConfirmed == true)
        #expect(controller.canRequestColdBoot)
        let events = await service.recordedEvents()
        #expect(Array(events.suffix(4)) == ["describe", "confirm", "health", "describe"])
        await controller.stop()
    }

    @Test("Replacing a target cancels and fences an older description")
    func targetReplacementFencesOldDescription() async throws {
        let service = CameraServiceStub(
            descriptionOperation: { call in
                if call == 1 {
                    try await Task.sleep(for: .seconds(3_600))
                }
                return cameraDescription(generation: UInt64(call))
            }
        )
        let controller = CameraController(deviceID: "device", service: service)

        await controller.activate(applicationID: "first.app")
        try await waitUntil { await service.descriptionCount() == 1 }
        await controller.activate(applicationID: "second.app")
        try await waitForState(controller) { $0 == .ready }

        #expect(controller.applicationID == "second.app")
        #expect(controller.description?.generation == 2)
        #expect(await service.descriptionCount() == 2)
        await controller.stop()
    }

    @Test("A suspended activation cannot overwrite a newer deactivation")
    func suspendedActivationThenDeactivationKeepsInactiveState() async throws {
        let gate = SuspendedCancellationGate()
        let service = CameraServiceStub(
            descriptionOperation: { call in
                if call == 1 {
                    await gate.suspendUntilReleased()
                }
                return cameraDescription(generation: UInt64(call))
            }
        )
        let controller = CameraController(deviceID: "device", service: service)

        await controller.activate(applicationID: "first.app")
        try await waitUntil { await gate.hasEntered() }

        let activation = Task { @MainActor in
            await controller.activate(applicationID: "second.app")
        }
        try await waitUntil { await gate.hasObservedCancellation() }
        await controller.deactivate()

        await gate.release()
        await activation.value

        #expect(controller.applicationID == nil)
        #expect(controller.presentationState == .inactive)
        #expect(controller.description == nil)
        #expect(await service.descriptionCount() == 1)
    }

    @Test("A suspended deactivation cannot erase a newer activation of the same application")
    func suspendedDeactivationThenActivationKeepsNewActivation() async throws {
        let gate = SuspendedCancellationGate()
        let service = CameraServiceStub(
            descriptionOperation: { call in
                if call == 1 {
                    await gate.suspendUntilReleased()
                }
                return cameraDescription(generation: UInt64(call))
            }
        )
        let controller = CameraController(deviceID: "device", service: service)

        await controller.activate(applicationID: "app.example")
        try await waitUntil { await gate.hasEntered() }

        let deactivation = Task { @MainActor in
            await controller.deactivate()
        }
        try await waitUntil { await gate.hasObservedCancellation() }
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        await gate.release()
        await deactivation.value

        #expect(controller.applicationID == "app.example")
        #expect(controller.presentationState == .ready)
        #expect(controller.description?.generation == 2)
        #expect(await service.descriptionCount() == 2)
        await controller.stop()
    }

    @Test("Preview, code availability and runtime health stay independently observable")
    func auxiliaryReadsPreserveTypedStates() async throws {
        let preview = DesktopCameraPreview(
            deviceID: "device",
            sessionID: "session",
            generation: 1,
            format: .png,
            data: Data([1]),
            width: 100,
            height: 200,
            origin: .deviceFrame,
            safeArea: DesktopCameraFrameRect(x: 0, y: 10, width: 100, height: 180),
            correlationID: "correlation"
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(
                    generation: UInt64(call),
                    requiresColdBoot: [],
                    coldBootPolicy: .unsupported
                )
            },
            preview: preview,
            codeStates: [.unavailable, .known([])],
            health: DesktopCameraHealth(
                healthy: false,
                runtime: DesktopCameraRuntime(
                    state: .failed,
                    activeSource: nil,
                    pendingSource: nil,
                    applicationID: "app.example",
                    processID: nil,
                    diagnostic: DesktopCameraDiagnostic(
                        code: "producer_failed",
                        message: "The producer stopped.",
                        fields: [
                            DesktopCameraDiagnosticField(
                                key: "requiredFlag",
                                value: "-camera-back imagefile:/tmp/source.png"
                            ),
                        ]
                    )
                )
            )
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.capturePreview(maxWidth: 400)
        try await waitUntil { controller.preview != nil && !controller.isCapturingPreview }
        #expect(controller.preview?.origin == .deviceFrame)
        #expect(await service.lastPreviewWidth() == 400)

        controller.readCodes()
        try await waitUntil { controller.codesState == .unavailable && !controller.isReadingCodes }
        controller.readCodes()
        try await waitUntil { controller.codesState == .known([]) && !controller.isReadingCodes }

        controller.checkHealth()
        try await waitUntil { controller.health != nil && !controller.isCheckingHealth }
        #expect(controller.health?.healthy == false)
        #expect(controller.runtime?.diagnostic?.code == "producer_failed")
        #expect(
            controller.runtime?.diagnostic?.requiredFlag
                == "-camera-back imagefile:/tmp/source.png"
        )
        #expect(controller.canRestartRuntime)
        #expect(controller.isProducerStalled)
        await controller.stop()
    }

    @Test("Choosing a file, then a fit, applies each right away")
    func choosingApplies() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.setReplacing(true)
        #expect(controller.isReplacing)
        #expect(await service.setCount() == 0)

        controller.selectSourceKind(.image)
        controller.chooseFile(URL(fileURLWithPath: "/tmp/qr.png"))
        try await waitUntil { controller.runtime?.state == .active && !controller.isMutating }
        #expect(await service.lastSelection()?.source.path == "/tmp/qr.png")
        #expect(await service.lastSelection()?.source.fit == .contain)

        controller.chooseFit(.cover)
        try await waitUntil { await service.setCount() == 2 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.fit == .cover)
        await controller.stop()
    }

    @Test("Turning a live source off reads as stopping until the app reopens its camera")
    func turningOffLiveSourceStops() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.chooseFile(URL(fileURLWithPath: "/tmp/qr.png"))
        try await waitUntil { controller.runtime?.state == .active && !controller.isMutating }

        controller.setReplacing(false)
        try await waitUntil { await service.clearCount() == 1 && !controller.isMutating }
        #expect(controller.runtime?.state == .off)
        #expect(controller.isStopping)
        #expect(!controller.isReplacing)

        controller.applicationReopened()
        try await waitUntil { !controller.isStopping && !controller.isRefreshing }
        #expect(controller.runtime?.state == .off)
        await controller.stop()
    }

    @Test("Turning off a source the app never took is off at once")
    func turningOffPendingSourceIsOff() async throws {
        let service = CameraServiceStub(
            setOperation: { applicationID, source in
                cameraMutation(
                    operation: .setSource,
                    runtime: DesktopCameraRuntime(
                        state: .pending,
                        activeSource: nil,
                        pendingSource: source,
                        applicationID: applicationID,
                        processID: nil,
                        diagnostic: nil
                    )
                )
            }
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.chooseFile(URL(fileURLWithPath: "/tmp/qr.png"))
        try await waitUntil { controller.runtime?.state == .pending && !controller.isMutating }
        controller.setReplacing(false)
        try await waitUntil { await service.clearCount() == 1 && !controller.isMutating }
        #expect(!controller.isStopping)
        #expect(!controller.isReplacing)
        await controller.stop()
    }

    @Test("A running source is what the tab shows when it opens")
    func loadAdoptsRunningSource() async throws {
        let source = DesktopCameraSource(kind: .video, path: "/tmp/loop.mov", webcamID: nil, fit: .cover)
        let running = DesktopCameraRuntime(
            state: .active,
            activeSource: source,
            pendingSource: nil,
            applicationID: "app.example",
            processID: 7,
            diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), runtime: running)
            },
            health: DesktopCameraHealth(healthy: true, runtime: running)
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        #expect(controller.isReplacing)
        #expect(controller.selectedSourceKind == .video)
        #expect(controller.selectedFileURL?.path == "/tmp/loop.mov")
        #expect(controller.fit == .cover)
        await controller.stop()
    }

    @Test("A chosen file that went away is reported and never applied")
    func missingFileIsDetected() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in false })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectFile(URL(fileURLWithPath: "/tmp/gone.png"))
        #expect(controller.isSelectedFileMissing)
        controller.setReplacing(true)
        controller.chooseFit(.cover)
        #expect(!controller.isMutating)
        #expect(await service.setCount() == 0)
        await controller.stop()
    }

    @Test("A Mac camera missing from the host catalog is disconnected")
    func disconnectedWebcamIsDetected() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.webcam)
        controller.chooseWebcam(id: "cam-1")
        try await waitUntil { controller.runtime?.state == .active && !controller.isMutating }

        let present = DesktopHostCameraCatalog(
            authorization: .authorized,
            devices: [DesktopHostCameraDevice(id: "cam-1", name: "FaceTime", kind: .builtIn, supported: true)]
        )
        let gone = DesktopHostCameraCatalog(authorization: .authorized, devices: [])
        #expect(!controller.isWebcamDisconnected(in: present))
        #expect(controller.isWebcamDisconnected(in: gone))
        #expect(!controller.isWebcamDisconnected(in: DesktopHostCameraCatalog(authorization: .denied)))
        #expect(!controller.isWebcamDisconnected(in: nil))
        await controller.stop()
    }

    @Test("Frames stopped by a missing Mac camera grant are not a stalled producer")
    func hostAuthorizationIsNotStall() async throws {
        let grantDiagnostic = DesktopCameraDiagnostic(
            code: "android_camera_host_authorization_denied",
            message: "No access.",
            fields: []
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                DesktopCameraDescription(
                    deviceID: "device",
                    sessionID: "session",
                    generation: UInt64(call),
                    supportedSources: [.image, .video, .webcam],
                    requiresColdBoot: [],
                    coldBootPolicy: .unsupported,
                    coldBootHint: nil,
                    appliesOn: .immediate,
                    surfaces: [],
                    previewOrigin: .deviceFrame,
                    frame: nil,
                    runtime: cameraRuntime(.off),
                    warnings: [
                        grantDiagnostic,
                        DesktopCameraDiagnostic(code: "ios_camera_surface_uncovered", message: "Photos picker.", fields: []),
                    ],
                    correlationID: "correlation"
                )
            },
            health: DesktopCameraHealth(
                healthy: false,
                runtime: DesktopCameraRuntime(
                    state: .active,
                    activeSource: nil,
                    pendingSource: nil,
                    applicationID: "app.example",
                    processID: nil,
                    diagnostic: grantDiagnostic
                )
            )
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        #expect(controller.sourceWarnings.map(\.code) == ["ios_camera_surface_uncovered"])
        controller.checkHealth()
        try await waitUntil { controller.health != nil && !controller.isCheckingHealth }
        #expect(controller.health?.healthy == false)
        #expect(!controller.isProducerStalled)
        await controller.stop()
    }

    @Test("Turning off on Android waits for a device restart that brings no source")
    func clearAwaitingColdBoot() async throws {
        let webcam = DesktopCameraSource(kind: .webcam, path: nil, webcamID: "cam-1", fit: .contain)
        let live = DesktopCameraRuntime(
            state: .active, activeSource: webcam, pendingSource: nil,
            applicationID: "app.example", processID: nil, diagnostic: nil
        )
        let clearing = DesktopCameraRuntime(
            state: .active, activeSource: webcam, pendingSource: nil,
            applicationID: "app.example", processID: nil,
            diagnostic: DesktopCameraDiagnostic(
                code: "android_camera_clear_requires_cold_boot",
                message: "The Android Camera stays on this source until the device restarts.",
                fields: [DesktopCameraDiagnosticField(key: "requiredFlag", value: "-camera-back imagefile:/tmp/n.png")]
            )
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), runtime: call == 1 ? live : cameraRuntime(.off))
            },
            clearOperation: { cameraMutation(operation: .clear, runtime: clearing) },
            health: DesktopCameraHealth(healthy: true, runtime: live)
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        #expect(controller.isReplacing)

        controller.setReplacing(false)
        try await waitUntil { await service.clearCount() == 1 && !controller.isMutating }
        #expect(controller.isClearAwaitingColdBoot)
        #expect(!controller.isReplacing)
        #expect(!controller.isStopping)
        #expect(!controller.isProducerStalled)
        #expect(controller.canRequestColdBoot)

        controller.requestColdBootConfirmation()
        let request = try #require(controller.acceptColdBootConfirmation())
        #expect(request.source == nil)
        try await controller.reconcileAfterColdBoot(request)

        #expect(controller.runtime?.state == .off)
        #expect(!controller.isClearAwaitingColdBoot)
        #expect(controller.lastActivationConfirmed == nil)
        let events = await service.recordedEvents()
        #expect(!events.contains("confirm"))
        #expect(Array(events.suffix(3)) == ["describe", "health", "describe"])
        await controller.stop()
    }

    @Test("A changed Mac camera grant reads the camera description again")
    func grantChangeReloadsDescription() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        #expect(await service.descriptionCount() == 1)

        controller.hostCameraAuthorizationChanged(to: nil)
        controller.hostCameraAuthorizationChanged(to: .notDetermined)
        controller.hostCameraAuthorizationChanged(to: .notDetermined)
        #expect(await service.descriptionCount() == 1)

        controller.hostCameraAuthorizationChanged(to: .authorized)
        try await waitUntil { await service.descriptionCount() == 2 }
        #expect(controller.presentationState == .ready)
        await controller.stop()
    }

    @Test("Webcam chosen before the Mac camera grant stays chosen and applies after the grant")
    func webcamChosenBeforeGrantSurvivesTheGrant() async throws {
        // An image runs; the person picks Webcam, which has no camera to apply until macOS grants
        // access. The grant reads the description again, which still reports the running image.
        let image = DesktopCameraSource(kind: .image, path: "/tmp/qr.png", webcamID: nil, fit: .contain)
        let running = DesktopCameraRuntime(
            state: .active,
            activeSource: image,
            pendingSource: nil,
            applicationID: "app.example",
            processID: 1,
            diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), runtime: running)
            },
            health: DesktopCameraHealth(healthy: true, runtime: running)
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        controller.hostCameraAuthorizationChanged(to: .notDetermined)
        #expect(controller.selectedSourceKind == .image)

        controller.selectSourceKind(.webcam)
        #expect(controller.selectedSourceKind == .webcam)
        #expect(controller.selectedWebcamID == nil)

        controller.hostCameraAuthorizationChanged(to: .authorized, defaultWebcamID: "cam-default")
        try await waitUntil { await service.descriptionCount() == 2 }
        try await waitUntil { await service.setCount() == 1 && !controller.isMutating }

        #expect(controller.selectedSourceKind == .webcam)
        #expect(controller.selectedWebcamID == "cam-default")
        let selection = try #require(await service.lastSelection())
        #expect(selection.source.kind == .webcam)
        #expect(selection.source.webcamID == "cam-default")
        #expect(controller.runtime?.activeSource?.kind == .webcam)
        await controller.stop()
    }

    @Test("A description read keeps a picked source that has not run yet")
    func unappliedPickSurvivesReload() async throws {
        let image = DesktopCameraSource(kind: .image, path: "/tmp/qr.png", webcamID: nil, fit: .contain)
        let running = DesktopCameraRuntime(
            state: .active, activeSource: image, pendingSource: nil,
            applicationID: "app.example", processID: 1, diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in cameraDescription(generation: UInt64(call), runtime: running) },
            health: DesktopCameraHealth(healthy: true, runtime: running)
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.video)
        controller.reloadDescription(reason: "test")
        try await waitUntil { controller.description?.generation == 2 }
        #expect(controller.selectedSourceKind == .video)
        #expect(await service.setCount() == 0)

        // Coming back to the running kind shows its source again.
        controller.selectSourceKind(.image)
        #expect(controller.selectedFileURL?.path == "/tmp/qr.png")
        await controller.stop()
    }

    @Test("Fit is offered and re-applied only for the sources that take one")
    func fitFollowsFitSources() async throws {
        // Android: the Emulator crops a webcam itself and reports cover.
        let webcam = DesktopCameraSource(kind: .webcam, path: nil, webcamID: "cam-1", fit: .cover)
        let running = DesktopCameraRuntime(
            state: .active, activeSource: webcam, pendingSource: nil,
            applicationID: "app.example", processID: 1, diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), runtime: running, fitSources: [.image, .video])
            },
            health: DesktopCameraHealth(healthy: true, runtime: running)
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        #expect(controller.selectedSourceKind == .webcam)
        #expect(!controller.selectedSourceTakesFit)
        // The fit the platform gives a webcam is not the person's choice for images and videos.
        #expect(controller.fit == .contain)
        controller.chooseFit(.cover)
        #expect(controller.fit == .contain)
        #expect(await service.setCount() == 0)

        controller.selectSourceKind(.video)
        #expect(controller.selectedSourceTakesFit)
        controller.selectFile(URL(fileURLWithPath: "/tmp/loop.mov"))
        controller.chooseFit(.cover)
        try await waitUntil { await service.setCount() == 1 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.fit == .cover)
        await controller.stop()
    }

    @Test("Changing the fit of a webcam that takes one re-applies the camera")
    func webcamFitReapplies() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.webcam)
        controller.chooseWebcam(id: "cam-1")
        try await waitUntil { await service.setCount() == 1 && !controller.isMutating }
        controller.chooseFit(.cover)
        try await waitUntil { await service.setCount() == 2 && !controller.isMutating }

        let selection = try #require(await service.lastSelection())
        #expect(selection.source.kind == .webcam)
        #expect(selection.source.fit == .cover)
        await controller.stop()
    }

    @Test("Mirror defaults on for a webcam, off for a file, and re-applies the source when changed")
    func mirrorDefaultsAndReapplies() async throws {
        let service = CameraServiceStub()
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.image)
        #expect(controller.selectedSourceTakesMirror)
        #expect(!controller.mirror)
        controller.chooseFile(URL(fileURLWithPath: "/tmp/qr.png"))
        try await waitUntil { await service.setCount() == 1 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.mirror == false)

        controller.chooseMirror(true)
        try await waitUntil { await service.setCount() == 2 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.mirror == true)

        // Switching kind goes back to that kind's default.
        controller.selectSourceKind(.webcam)
        #expect(controller.mirror)
        controller.chooseWebcam(id: "cam-1")
        try await waitUntil { await service.setCount() == 3 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.mirror == true)

        controller.chooseMirror(false)
        try await waitUntil { await service.setCount() == 4 && !controller.isMutating }
        #expect(await service.lastSelection()?.source.mirror == false)
        #expect(!controller.mirror)
        await controller.stop()
    }

    @Test("Mirror is offered only for the kinds the platform can flip")
    func mirrorFollowsMirrorSources() async throws {
        // Android: the Emulator cannot flip anything.
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), mirrorSources: [])
            }
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectSourceKind(.webcam)
        #expect(!controller.selectedSourceTakesMirror)
        #expect(!controller.mirror)
        controller.chooseMirror(true)
        #expect(!controller.mirror)
        #expect(await service.setCount() == 0)
        await controller.stop()
    }

    @Test("A pending source waiting for the app to reopen is not a stalled producer")
    func pendingRelaunchIsNotStall() async throws {
        let webcam = DesktopCameraSource(kind: .webcam, path: nil, webcamID: "cam-1", fit: .contain, mirror: true)
        let pending = DesktopCameraRuntime(
            state: .pending,
            activeSource: nil,
            pendingSource: webcam,
            applicationID: "app.example",
            processID: nil,
            diagnostic: DesktopCameraDiagnostic(
                code: "ios_camera_app_relaunch_required",
                message: "Reopen the app.",
                fields: []
            )
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), runtime: pending)
            },
            health: DesktopCameraHealth(healthy: false, runtime: pending)
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.checkHealth()
        try await waitUntil { controller.health != nil && !controller.isCheckingHealth }
        #expect(controller.health?.healthy == false)
        #expect(controller.isAwaitingAppRelaunch)
        #expect(!controller.isProducerStalled)
        await controller.stop()
    }

    @Test("The tab follows the Camera state the daemon pushes and never reads it on a timer")
    func followsPushedState() async throws {
        let live = DesktopCameraRuntime(
            state: .active,
            activeSource: DesktopCameraSource(kind: .image, path: "/tmp/qr.png", webcamID: nil, fit: .contain),
            pendingSource: nil, applicationID: "app.example", processID: 1, diagnostic: nil
        )
        let (pushes, push) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
        >.makeStream()
        let service = CameraServiceStub(
            descriptionOperation: { call in cameraDescription(generation: UInt64(call), runtime: live) },
            health: DesktopCameraHealth(healthy: true, runtime: live),
            pushes: pushes
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        try await waitUntilTime { !controller.isCheckingHealth }
        let readsBefore = await service.healthCount()

        controller.startHealthWatch()
        #expect(controller.isWatchingHealth)
        try await waitUntilTime { await service.observeCount() == 1 }
        #expect(!controller.isProducerStalled)

        push.yield(.value(.success(DesktopCameraHealth(healthy: false, runtime: live))))
        try await waitUntilTime { controller.isProducerStalled }

        // An unavailable reading or a reconnect keeps the last state, without an alert.
        push.yield(.value(.failure(DesktopCameraServiceError.invalidResponse("camera_unavailable"))))
        push.yield(.stale(PresentationError.map(DesktopCameraServiceError.invalidResponse("camera_stale"))))
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.isProducerStalled)
        #expect(controller.presentedError?.technicalCode == nil)
        #expect(await service.healthCount() == readsBefore)

        controller.stopHealthWatch()
        #expect(!controller.isWatchingHealth)
        push.finish()
        await controller.stop()
    }

    @Test("A push that arrives during a mutation is applied when the mutation ends")
    func pushDuringMutationAppliesAfterIt() async throws {
        let gate = SuspendedCancellationGate()
        let (pushes, push) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
        >.makeStream()
        let service = CameraServiceStub(
            setOperation: { applicationID, source in
                await gate.suspendUntilReleased()
                return cameraMutation(
                    operation: .setSource,
                    runtime: DesktopCameraRuntime(
                        state: .active, activeSource: source, pendingSource: nil,
                        applicationID: applicationID, processID: 1, diagnostic: nil
                    )
                )
            },
            pushes: pushes
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        try await waitUntilTime { !controller.isCheckingHealth }
        controller.startHealthWatch()
        try await waitUntilTime { await service.observeCount() == 1 }

        controller.selectSourceKind(.image)
        controller.chooseFile(URL(fileURLWithPath: "/tmp/qr.png"))
        try await waitUntilTime { await gate.hasEntered() }
        #expect(controller.isMutating)

        // The daemon publishes the newest state (here another client's video, already dead)
        // once, while this tab's mutation still owns the state.
        let video = DesktopCameraSource(kind: .video, path: "/tmp/agent.mov", webcamID: nil, fit: .cover)
        let newest = DesktopCameraRuntime(
            state: .active, activeSource: video, pendingSource: nil,
            applicationID: "app.example", processID: 9, diagnostic: nil
        )
        push.yield(.value(.success(DesktopCameraHealth(healthy: false, runtime: newest))))
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.runtime?.activeSource != video)

        await gate.release()
        try await waitUntilTime { !controller.isMutating && controller.runtime?.activeSource == video }
        #expect(controller.health?.healthy == false)
        #expect(controller.selectedSourceKind == .video)

        push.finish()
        await controller.stop()
    }

    @Test("A source another client started is adopted from the pushed state")
    func adoptsSourceFromAnotherClient() async throws {
        let (pushes, push) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
        >.makeStream()
        let service = CameraServiceStub(pushes: pushes)
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        try await waitUntilTime { !controller.isCheckingHealth }
        controller.startHealthWatch()
        try await waitUntilTime { await service.observeCount() == 1 }

        let video = DesktopCameraSource(kind: .video, path: "/tmp/agent.mov", webcamID: nil, fit: .cover)
        push.yield(.value(.success(DesktopCameraHealth(
            healthy: true,
            runtime: DesktopCameraRuntime(
                state: .active,
                activeSource: video,
                pendingSource: nil,
                applicationID: "app.example",
                processID: 7,
                diagnostic: nil
            )
        ))))
        try await waitUntilTime { controller.runtime?.state == .active }
        #expect(controller.selectedSourceKind == .video)
        #expect(controller.selectedFileURL?.path == "/tmp/agent.mov")
        #expect(controller.isReplacing)

        push.finish()
        await controller.stop()
    }

    @Test("The follow waits for a ready description")
    func followWaitsForTheDescription() async throws {
        let service = CameraServiceStub(holdsFollowOpen: true)
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })

        controller.startHealthWatch()
        #expect(!controller.isWatchingHealth)

        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }
        try await waitUntilTime { controller.isWatchingHealth }

        controller.stopHealthWatch()
        await controller.stop()
    }

    @Test("A description that failed is read again by the next reading on the topic, with no retry")
    func failedDescriptionRecoversOnTheNextReading() async throws {
        struct Unavailable: Error {}
        let (pushes, push) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
        >.makeStream()
        let service = CameraServiceStub(
            descriptionOperation: { call in
                if call == 1 { throw Unavailable() }
                return cameraDescription(generation: UInt64(call))
            },
            pushes: pushes
        )
        let controller = CameraController(deviceID: "device", service: service, fileExists: { _ in true })
        controller.startHealthWatch()
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { ![.ready, .loading, .inactive].contains($0) }
        try await waitUntilTime { await service.observeCount() == 1 }

        push.yield(.value(.success(DesktopCameraHealth(healthy: true, runtime: cameraRuntime(.off)))))

        try await waitForState(controller) { $0 == .ready }
        #expect(await service.descriptionCount() == 2)

        push.finish()
        controller.stopHealthWatch()
        await controller.stop()
    }

    @Test("Warnings show translated text for known codes and a generic one otherwise")
    func warningTitles() {
        let known = DesktopCameraDiagnostic(code: "android_camera_set_cold_boot_conditional", message: "m", fields: [])
        let unknown = DesktopCameraDiagnostic(code: "something_new", message: "m", fields: [])
        #expect(known.warningTitle.key == "camera.warning.android_camera_set_cold_boot_conditional")
        #expect(unknown.warningTitle.key == "camera.warning.unknown")
    }

    @Test("A non-committed mutation remains available with its complete diagnostic")
    func mutationDiagnosticRemainsObservable() async throws {
        let diagnostic = DesktopCameraDiagnostic(
            code: "camera_cold_boot_required",
            message: "The source requires an approved restart.",
            fields: [
                DesktopCameraDiagnosticField(key: "requiredFlag", value: "-camera-back webcam1"),
                DesktopCameraDiagnosticField(key: "sourceKind", value: "webcam"),
            ]
        )
        let service = CameraServiceStub(
            setOperation: { _, _ in
                cameraMutation(
                    operation: .setSource,
                    runtime: cameraRuntime(.off),
                    disposition: .rolledBack,
                    failure: diagnostic
                )
            }
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        controller.selectFile(URL(fileURLWithPath: "/tmp/source.png"))
        controller.applySelectedFile()
        try await waitUntil { controller.lastMutation != nil && !controller.isMutating }

        #expect(controller.lastMutation?.failure == diagnostic)
        #expect(controller.lastMutation?.failure?.requiredFlag == "-camera-back webcam1")
        #expect(controller.presentedError?.technicalCode == "camera_cold_boot_required")
        await controller.stop()
    }

    @Test("Preview availability follows the capability instead of the platform")
    func previewAvailabilityUsesDescription() async throws {
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(generation: UInt64(call), previewOrigin: nil)
            }
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        #expect(!controller.canCapturePreview)
        controller.capturePreview()
        #expect(!controller.isCapturingPreview)
        await controller.stop()
    }

    @Test("Clearing a standby camera turns off immediately without waiting for app reopen")
    func clearWhileWaitingDoesNotSetStopping() async throws {
        let webcam = DesktopCameraSource(kind: .webcam, path: nil, webcamID: "builtin", fit: .cover, mirror: true)
        let waitingRuntime = DesktopCameraRuntime(
            state: .active,
            captureState: .waiting,
            activeSource: webcam,
            pendingSource: nil,
            applicationID: "app.example",
            processID: 4242,
            diagnostic: nil
        )
        let service = CameraServiceStub(
            descriptionOperation: { call in
                cameraDescription(
                    generation: UInt64(call),
                    runtime: waitingRuntime,
                    requiresColdBoot: [],
                    coldBootPolicy: .unsupported
                )
            },
            clearOperation: {
                cameraMutation(operation: .clear, runtime: cameraRuntime(.off))
            }
        )
        let controller = CameraController(deviceID: "device", service: service)
        await controller.activate(applicationID: "app.example")
        try await waitForState(controller) { $0 == .ready }

        #expect(controller.runtime?.captureState == .waiting)
        controller.setReplacing(false)
        try await waitUntil { controller.runtime?.state == .off && !controller.isMutating }
        #expect(!controller.isStopping)
        await controller.stop()
    }

    private func waitForState(
        _ controller: CameraController,
        predicate: @escaping (CameraPresentationState) -> Bool
    ) async throws {
        try await waitUntil { predicate(controller.presentationState) }
    }

    private func waitUntilTime(
        timeout: Duration = .seconds(3),
        _ predicate: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CameraTestTimeout()
    }

    private func waitUntil(
        _ predicate: @escaping @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<2_000 {
            if await predicate() { return }
            await Task.yield()
        }
        throw CameraTestTimeout()
    }
}

private actor CameraServiceStub: DesktopCameraServicing {
    struct Selection: Sendable {
        let applicationID: String
        let source: DesktopCameraSource
    }

    typealias DescriptionOperation = @Sendable (Int) async throws -> DesktopCameraDescription
    typealias SetOperation = @Sendable (String, DesktopCameraSource) async throws -> DesktopCameraMutation
    typealias ClearOperation = @Sendable () async throws -> DesktopCameraMutation
    typealias ConfirmationOperation = @Sendable () async throws -> (
        confirmed: Bool,
        runtime: DesktopCameraRuntime
    )

    private let descriptionOperation: DescriptionOperation
    private let setOperation: SetOperation
    private let confirmationOperation: ConfirmationOperation
    private let clearOperation: ClearOperation
    private let preview: DesktopCameraPreview?
    private var codeStates: [DesktopCameraCodesState]
    private let health: DesktopCameraHealth
    private let pushes: AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error>?
    private let holdsFollowOpen: Bool
    private var openFollows: [AsyncThrowingStream<
        DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
    >.Continuation] = []
    private var observeCalls = 0
    private var descriptionCalls = 0
    private var clearCalls = 0
    private var releaseCalls = 0
    private var selection: Selection?
    private var previewWidth: Int?
    private var events: [String] = []

    init(
        descriptionOperation: @escaping DescriptionOperation = { call in
            cameraDescription(generation: UInt64(call))
        },
        setOperation: @escaping SetOperation = { applicationID, source in
            cameraMutation(
                operation: .setSource,
                runtime: DesktopCameraRuntime(
                    state: .active,
                    activeSource: source,
                    pendingSource: nil,
                    applicationID: applicationID,
                    processID: 1,
                    diagnostic: nil
                )
            )
        },
        confirmationOperation: @escaping ConfirmationOperation = {
            (false, cameraRuntime(.pending))
        },
        clearOperation: @escaping ClearOperation = {
            cameraMutation(operation: .clear, runtime: cameraRuntime(.off))
        },
        preview: DesktopCameraPreview? = nil,
        codeStates: [DesktopCameraCodesState] = [.known([])],
        health: DesktopCameraHealth = DesktopCameraHealth(
            healthy: true,
            runtime: cameraRuntime(.off)
        ),
        pushes: AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error>? = nil,
        holdsFollowOpen: Bool = false
    ) {
        self.descriptionOperation = descriptionOperation
        self.setOperation = setOperation
        self.confirmationOperation = confirmationOperation
        self.clearOperation = clearOperation
        self.preview = preview
        self.codeStates = codeStates
        self.health = health
        self.pushes = pushes
        self.holdsFollowOpen = holdsFollowOpen
    }

    func describeCamera(deviceID _: String) async throws -> DesktopCameraDescription {
        events.append("describe")
        descriptionCalls += 1
        return try await descriptionOperation(descriptionCalls)
    }

    func setCameraSource(
        deviceID _: String,
        applicationID: String,
        source: DesktopCameraSource
    ) async throws -> DesktopCameraMutation {
        events.append("set")
        selection = Selection(applicationID: applicationID, source: source)
        return try await setOperation(applicationID, source)
    }

    func clearCamera(deviceID _: String) async throws -> DesktopCameraMutation {
        events.append("clear")
        clearCalls += 1
        return try await clearOperation()
    }

    func cameraHealth(deviceID _: String) async throws -> DesktopCameraHealth {
        events.append("health")
        return health
    }

    func restartCameraRuntime(deviceID _: String) async throws -> DesktopCameraMutation {
        cameraMutation(operation: .restartRuntime, runtime: cameraRuntime(.off))
    }

    func releaseCameraRuntime(deviceID _: String) async throws -> DesktopCameraMutation {
        releaseCalls += 1
        return cameraMutation(operation: .releaseRuntime, runtime: cameraRuntime(.off))
    }

    func confirmCameraActive(
        deviceID _: String
    ) async throws -> (confirmed: Bool, runtime: DesktopCameraRuntime) {
        events.append("confirm")
        return try await confirmationOperation()
    }

    func captureCameraPreview(
        deviceID _: String,
        maxWidth: Int?
    ) async throws -> DesktopCameraPreview? {
        previewWidth = maxWidth
        return preview
    }

    func readCameraCodes(deviceID _: String) async throws -> DesktopCameraCodesState {
        if codeStates.isEmpty { return .known([]) }
        return codeStates.removeFirst()
    }

    /// The daemon's pushes as the test drives them; `holdsFollowOpen` gives each follow its own
    /// stream that stays open and silent; otherwise a follow that ends at once.
    func observeCameraHealth(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error> {
        observeCalls += 1
        if let pushes { return pushes }
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error
        >.makeStream()
        if holdsFollowOpen {
            openFollows.append(continuation)
        } else {
            continuation.finish()
        }
        return stream
    }

    func descriptionCount() -> Int { descriptionCalls }
    func clearCount() -> Int { clearCalls }
    func releaseCount() -> Int { releaseCalls }
    func lastSelection() -> Selection? { selection }
    func lastPreviewWidth() -> Int? { previewWidth }
    func recordedEvents() -> [String] { events }
    func setCount() -> Int { events.filter { $0 == "set" }.count }
    func healthCount() -> Int { events.filter { $0 == "health" }.count }
    func observeCount() -> Int { observeCalls }
}

private actor SuspendedCancellationGate {
    private var entered = false
    private var cancellationObserved = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func suspendUntilReleased() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
                entered = true
            }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
    }

    func hasEntered() -> Bool { entered }

    func hasObservedCancellation() -> Bool { cancellationObserved }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    private func recordCancellation() {
        cancellationObserved = true
    }
}

private func cameraDescription(
    generation: UInt64 = 1,
    previewOrigin: DesktopCameraPreviewOrigin? = .deviceFrame,
    runtime: DesktopCameraRuntime = cameraRuntime(.off),
    requiresColdBoot: Set<DesktopCameraSourceKind> = [.webcam],
    coldBootPolicy: DesktopCameraColdBootPolicy = .userApprovalRequired,
    fitSources: Set<DesktopCameraSourceKind> = [.image, .video, .webcam],
    mirrorSources: Set<DesktopCameraSourceKind> = [.image, .video, .webcam],
    sources: [DesktopCameraSourceKind] = [.image, .video, .webcam]
) -> DesktopCameraDescription {
    DesktopCameraDescription(
        deviceID: "device",
        sessionID: "session",
        generation: generation,
        supportedSources: sources,
        requiresColdBoot: requiresColdBoot,
        fitSources: fitSources,
        mirrorSources: mirrorSources,
        coldBootPolicy: coldBootPolicy,
        coldBootHint: nil,
        appliesOn: .immediate,
        surfaces: [],
        previewOrigin: previewOrigin,
        frame: nil,
        runtime: runtime,
        warnings: [],
        correlationID: "correlation"
    )
}

private func cameraRuntime(_ state: DesktopCameraRuntimeState) -> DesktopCameraRuntime {
    DesktopCameraRuntime(
        state: state,
        activeSource: nil,
        pendingSource: nil,
        applicationID: nil,
        processID: nil,
        diagnostic: nil
    )
}

private func cameraMutation(
    operation: DesktopCameraMutationOperation,
    runtime: DesktopCameraRuntime,
    disposition: DesktopCameraMutationDisposition = .committed,
    failure: DesktopCameraDiagnostic? = nil,
    rollbackFailure: DesktopCameraDiagnostic? = nil
) -> DesktopCameraMutation {
    DesktopCameraMutation(
        deviceID: "device",
        sessionID: "session",
        generation: 1,
        operation: operation,
        disposition: disposition,
        runtime: runtime,
        failure: failure,
        rollbackFailure: rollbackFailure,
        correlationID: "correlation"
    )
}

private struct CameraTestTimeout: Error {}
