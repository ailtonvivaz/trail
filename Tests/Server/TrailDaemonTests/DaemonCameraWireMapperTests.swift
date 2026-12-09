import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
@testable import TrailTools

@Suite("Daemon Camera wire mapper")
struct DaemonCameraWireMapperTests {
    @Test("Cold-boot errors preserve only the caller-actionable Camera details")
    func coldBootErrorDetails() {
        let mapped = DaemonWireMapper.wireError(
            TrailError(
                code: .capabilityUnavailable,
                message: "The Android Camera source requires a caller-approved cold boot.",
                details: [
                    .init(key: "requiredFlag", value: "-camera-back webcam1"),
                    .init(key: "sourceKind", value: "webcam"),
                    .init(key: "privateState", value: "must-not-cross-wire"),
                ],
            ),
            correlationID: "corr-camera-cold-boot",
        )

        #expect(mapped.envelope.error.details == [
            .init(key: "requiredFlag", value: "-camera-back webcam1"),
            .init(key: "sourceKind", value: "webcam"),
        ])
    }

    @Test("Android description crosses the wire without losing cold-boot semantics")
    func androidDescription() throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_9_API_36",
        )
        let source = CameraDescriptionResult(
            deviceID: deviceID,
            sessionID: "session-camera-android",
            generation: 4,
            description: CameraCapabilityDescription(
                supportedSources: CameraSourceKind.allCases,
                requiresColdBoot: [.video, .webcam],
                fitSources: [.image, .video],
                mirrorSources: [],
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
                runtime: .init(state: .off),
            ),
        )

        let wire = try DaemonWireMapper.cameraDescription(
            source,
            correlationID: "corr-camera-android",
            protocolVersion: .current,
        )

        #expect(wire.description.requiresColdBoot.map(\.rawValue) == ["video", "webcam"])
        #expect(wire.description.fitSources?.map(\.rawValue) == ["image", "video"])
        #expect(wire.description.mirrorSources?.isEmpty == true)
        #expect(wire.description.coldBootPolicy.rawValue == "user-approval-required")
        #expect(wire.description.coldBootHint == "-camera-back imagefile:/tmp/trail/source.png")
        #expect(wire.description.appliesOn.rawValue == "next-camera-open")
        #expect(wire.description.previewOrigin?.rawValue == "injected-source")
        #expect(wire.description.frame?.source.rawValue == "platform-dictated")
        #expect(wire.metadata.protocolVersion.major == DaemonWireProtocol.current.major)
        #expect(wire.metadata.protocolVersion.minor == DaemonWireProtocol.current.minor)
    }

    @Test("Pending mutation and preview preserve the source-specific flag and safe area")
    func pendingMutationAndPreview() throws {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_9_API_36",
        )
        let previous = CameraRuntimeSnapshot(state: .off)
        let current = try CameraRuntimeSnapshot(
            state: .pending,
            pendingSource: CameraSource(kind: .webcam, webcamID: "webcam1"),
            diagnostic: SafeDiagnostic(
                code: "android_camera_cold_boot_required",
                message: "Camera source requires a caller-approved cold boot.",
                fields: [
                    .init(key: "requiredFlag", value: "-camera-back webcam1"),
                ],
            ),
        )
        let mutation = CameraMutationResult(
            deviceID: deviceID,
            sessionID: "session-camera-android",
            generation: 5,
            report: .init(
                operation: .setSource,
                disposition: .committed,
                previous: previous,
                current: current,
            ),
        )

        let mutationWire = try DaemonWireMapper.cameraMutation(
            mutation,
            correlationID: "corr-camera-pending",
            protocolVersion: .current,
        )
        #expect(mutationWire.report.current.state.rawValue == "pending")
        #expect(
            mutationWire.report.current.diagnostic?.fields?.first?.key == "requiredFlag",
        )
        #expect(
            mutationWire.report.current.diagnostic?.fields?.first?.value
                == "-camera-back webcam1",
        )

        let preview = CameraPreviewResult(
            deviceID: deviceID,
            sessionID: "session-camera-android",
            generation: 5,
            frame: .init(
                format: .png,
                data: Data([1]),
                width: 640,
                height: 480,
                origin: .injectedSource,
                safeArea: .init(x: 0, y: 0, width: 360, height: 480),
            ),
        )
        let headers = try DaemonWireMapper.cameraPreviewHeaders(
            preview,
            correlationID: "corr-camera-preview",
            protocolVersion: .current,
        )
        #expect(headers.xTrailCameraPreviewOrigin?.rawValue == "injected-source")
        #expect(headers.xTrailSafeAreaWidth == 360)
        #expect(headers.xTrailSafeAreaHeight == 480)
    }
}
