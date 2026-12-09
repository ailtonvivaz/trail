import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Camera service boundary")
struct DesktopCameraServiceTests {
    @Test("Description preserves authoritative source, geometry and pending state")
    func mapsDescription() throws {
        let pendingSource = try CameraSource(
            kind: .video,
            path: "/tmp/fixture.mov",
            fit: .cover,
            mirror: true
        )
        let result = CameraDescriptionResult(
            deviceID: "device",
            sessionID: "session",
            generation: 7,
            description: CameraCapabilityDescription(
                supportedSources: [.image, .video, .webcam],
                requiresColdBoot: [.video, .webcam],
                mirrorSources: [.webcam, .video],
                coldBootPolicy: .userApprovalRequired,
                coldBootHint: "restart required",
                appliesOn: .nextCameraOpen,
                surfaces: [CameraSurfaceCoverage(
                    id: "avfoundation",
                    supported: true,
                    note: "Photo capture and frame delivery are covered."
                )],
                previewOrigin: .deviceFrame,
                frame: CameraFrameGeometry(
                    width: 1179,
                    height: 2556,
                    safeArea: CameraFrameRect(x: 0, y: 171, width: 1179, height: 2214),
                    source: .trailCanonical
                ),
                runtime: CameraRuntimeSnapshot(
                    state: .pending,
                    pendingSource: pendingSource,
                    applicationID: "app.example",
                    diagnostic: SafeDiagnostic(
                        code: "cold_boot_required",
                        message: "Restart with the required Camera flag.",
                        fields: [
                            .init(key: "requiredFlag", value: "-camera-back video=/tmp/fixture.mov"),
                            .init(key: "sourceKind", value: "video"),
                        ]
                    )
                ),
                warnings: [SafeDiagnostic(
                    code: "warmup",
                    message: "Camera warmup is still in progress.",
                    fields: [.init(key: "requiredFlag", value: "-camera-back imagefile:/tmp/source.png")]
                )]
            ),
            metadata: metadata
        )

        let mapped = try TrailDesktopService.cameraDescription(
            result,
            expectedDeviceID: "device"
        )

        #expect(mapped.supportedSources == [.image, .video, .webcam])
        #expect(mapped.fileSources == [.image, .video])
        #expect(mapped.supportsWebcam)
        #expect(mapped.requiresColdBoot == [.video, .webcam])
        #expect(mapped.coldBootPolicy == .userApprovalRequired)
        #expect(mapped.coldBootHint == "restart required")
        #expect(mapped.appliesOn == .nextCameraOpen)
        #expect(mapped.previewOrigin == .deviceFrame)
        #expect(mapped.surfaces.first?.note == "Photo capture and frame delivery are covered.")
        #expect(mapped.frame?.safeArea == DesktopCameraFrameRect(
            x: 0,
            y: 171,
            width: 1179,
            height: 2214
        ))
        #expect(mapped.runtime.pendingSource?.fit == .cover)
        #expect(mapped.runtime.pendingSource?.mirror == true)
        #expect(mapped.mirrorSources == [.video, .webcam])
        #expect(mapped.runtime.applicationID == "app.example")
        let runtimeDiagnostic = try #require(mapped.runtime.diagnostic)
        #expect(runtimeDiagnostic.message == "Restart with the required Camera flag.")
        #expect(runtimeDiagnostic.requiredFlag == "-camera-back video=/tmp/fixture.mov")
        #expect(runtimeDiagnostic.additionalFields == [
            DesktopCameraDiagnosticField(key: "sourceKind", value: "video"),
        ])
        let warning = try #require(mapped.warnings.first)
        #expect(warning.code == "warmup")
        #expect(warning.message == "Camera warmup is still in progress.")
        #expect(warning.requiredFlag == "-camera-back imagefile:/tmp/source.png")
    }

    @Test("Description rejects a safe area outside the returned frame")
    func rejectsInvalidGeometry() {
        let result = CameraDescriptionResult(
            deviceID: "device",
            sessionID: "session",
            generation: 1,
            description: CameraCapabilityDescription(
                supportedSources: [.image],
                frame: CameraFrameGeometry(
                    width: 100,
                    height: 200,
                    safeArea: CameraFrameRect(x: 0, y: 0, width: 101, height: 200),
                    source: .trailCanonical
                ),
                runtime: CameraRuntimeSnapshot(state: .off)
            ),
            metadata: metadata
        )

        #expect(throws: DesktopCameraServiceError.invalidResponse("camera_safe_area_invalid")) {
            try TrailDesktopService.cameraDescription(result, expectedDeviceID: "device")
        }
    }

    @Test("Preview preserves origin and safe area")
    func mapsPreview() throws {
        let result = CameraPreviewResult(
            deviceID: "device",
            sessionID: "session",
            generation: 3,
            frame: CameraPreviewFrame(
                format: .png,
                data: Data([1, 2, 3]),
                width: 320,
                height: 640,
                origin: .injectedSource,
                safeArea: CameraFrameRect(x: 8, y: 16, width: 304, height: 608)
            ),
            metadata: metadata
        )

        let mappedPreview = try TrailDesktopService.cameraPreview(
            result,
            expectedDeviceID: "device"
        )
        let preview = try #require(mappedPreview)

        #expect(preview.origin == .injectedSource)
        #expect(preview.safeArea == DesktopCameraFrameRect(x: 8, y: 16, width: 304, height: 608))
        #expect(preview.width == 320)
        #expect(preview.height == 640)
    }

    @Test("Codes preserve unavailable, empty and populated as distinct states")
    func mapsCodeStates() throws {
        let unavailable = try TrailDesktopService.cameraCodes(
            codesResult(nil),
            expectedDeviceID: "device"
        )
        let empty = try TrailDesktopService.cameraCodes(
            codesResult([]),
            expectedDeviceID: "device"
        )
        let populated = try TrailDesktopService.cameraCodes(
            codesResult([try CameraFrameCode(payload: "trail://fixture")]),
            expectedDeviceID: "device"
        )

        #expect(unavailable == .unavailable)
        #expect(empty == .known([]))
        #expect(populated == .known([
            DesktopCameraCode(payload: "trail://fixture", symbology: "qr"),
        ]))
    }

    @Test("Committed mutation is fenced to the selected application")
    func rejectsMutationForAnotherApplication() throws {
        let source = try CameraSource(kind: .image, path: "/tmp/fixture.png")
        let previous = CameraRuntimeSnapshot(state: .off)
        let current = CameraRuntimeSnapshot(
            state: .active,
            activeSource: source,
            applicationID: "other.app"
        )
        let result = CameraMutationResult(
            deviceID: "device",
            sessionID: "session",
            generation: 2,
            report: CameraTransactionReport(
                operation: .setSource,
                disposition: .committed,
                previous: previous,
                current: current
            ),
            metadata: metadata
        )

        #expect(throws: DesktopCameraServiceError.invalidResponse(
            "camera_mutation_application_mismatch"
        )) {
            try TrailDesktopService.cameraMutation(
                result,
                expectedDeviceID: "device",
                expectedApplicationID: "app.example"
            )
        }
    }

    @Test("Mutation preserves failure and rollback diagnostics without field loss")
    func mapsMutationDiagnostics() throws {
        let failure = SafeDiagnostic(
            code: "camera_activation_failed",
            message: "The source could not become active.",
            fields: [
                .init(key: "requiredFlag", value: "-camera-back webcam1"),
                .init(key: "sourceKind", value: "webcam"),
            ]
        )
        let rollbackFailure = SafeDiagnostic(
            code: "camera_rollback_failed",
            message: "The previous source could not be restored.",
            fields: [.init(key: "errorType", value: "FixtureError")]
        )
        let result = CameraMutationResult(
            deviceID: "device",
            sessionID: "session",
            generation: 4,
            report: CameraTransactionReport(
                operation: .setSource,
                disposition: .rollbackFailed,
                previous: CameraRuntimeSnapshot(state: .off),
                current: CameraRuntimeSnapshot(state: .failed),
                failure: failure,
                rollbackFailure: rollbackFailure
            ),
            metadata: metadata
        )

        let mapped = try TrailDesktopService.cameraMutation(
            result,
            expectedDeviceID: "device",
            expectedApplicationID: nil
        )

        #expect(mapped.disposition == .rollbackFailed)
        #expect(mapped.failure?.requiredFlag == "-camera-back webcam1")
        #expect(mapped.failure?.additionalFields == [
            DesktopCameraDiagnosticField(key: "sourceKind", value: "webcam"),
        ])
        #expect(mapped.rollbackFailure?.message == "The previous source could not be restored.")
        #expect(mapped.rollbackFailure?.fields == [
            DesktopCameraDiagnosticField(key: "errorType", value: "FixtureError"),
        ])
    }

    private func codesResult(_ codes: [CameraFrameCode]?) -> CameraCodesResult {
        CameraCodesResult(
            deviceID: "device",
            sessionID: "session",
            generation: 1,
            codes: codes,
            metadata: metadata
        )
    }

    private var metadata: ResponseMetadata {
        ResponseMetadata(protocolVersion: .current, correlationID: "correlation")
    }
}
