import Foundation
import Synchronization
import Testing
@testable import TrailCommandLine
@testable import TrailClient

@Suite("Trail CLI Camera")
struct TrailCameraCommandTests {
    @Test("set parses Camera options and forwards the selected device")
    func setParsesAndForwards() async throws {
        let backend = CameraCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "camera", "set",
                "--device", "ios:camera",
                "--kind", "video",
                "--path", "/tmp/clip.mov",
                "--app", "com.example.Sample",
                "--fit", "cover",
            ],
            environment: backend.environment(),
        )

        let request = try #require(backend.request)
        #expect(request.deviceID == "ios:camera")
        #expect(request.selection.applicationID == "com.example.Sample")
        #expect(request.selection.source.kind == .video)
        #expect(request.selection.source.path == "/tmp/clip.mov")
        #expect(request.selection.source.fit == .cover)
        #expect(backend.standardOutput.contains("Camera source set for ios:camera"))
        #expect(backend.standardOutput.contains("required-flag=-camera-back videofile:/tmp/clip.mov"))
    }

    @Test("set mirrors a webcam by default and honors --mirror and --no-mirror")
    func setParsesMirror() async throws {
        func mirrored(_ extra: [String], kind: String) async throws -> Bool {
            let backend = CameraCommandBackend()
            let source = kind == "webcam" ? [] : ["--path", "/tmp/a.png"]
            try await TrailCommand.execute(
                arguments: ["camera", "set", "--device", "ios:camera", "--kind", kind,
                            "--app", "com.example.Sample"] + source + extra,
                environment: backend.environment(),
            )
            return try #require(backend.request).selection.source.mirror
        }

        #expect(try await mirrored([], kind: "webcam"))
        #expect(try await !mirrored(["--no-mirror"], kind: "webcam"))
        #expect(try await !mirrored([], kind: "image"))
        #expect(try await mirrored(["--mirror"], kind: "image"))
    }

    @Test("describe prints Android timing, cold-boot sources, and actionable hint")
    func describePrintsAndroidGuidance() async throws {
        let backend = CameraCommandBackend()

        try await TrailCommand.execute(
            arguments: ["camera", "describe", "--device", "ios:camera"],
            environment: backend.environment(),
        )

        #expect(backend.standardOutput.contains("applies-on=next-camera-open"))
        #expect(backend.standardOutput.contains("requires-cold-boot=[video,webcam]"))
        #expect(backend.standardOutput.contains("cold-boot-hint=-camera-back imagefile:"))
    }

    @Test("preview writes bytes atomically through the shared writer")
    func previewWritesExplicitOutput() async throws {
        let backend = CameraCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "camera", "preview", "frame.jpg",
                "--device", "ios:camera",
                "--format", "jpeg",
                "--max-width", "320",
                "--force",
            ],
            environment: backend.environment(),
        )

        let write = try #require(backend.previewWrite)
        #expect(write.data == Data([9, 8, 7]))
        #expect(write.destination.lastPathComponent == "frame.jpg")
        #expect(write.overwrite)
        #expect(backend.previewRequest?.maxWidth == 320)
        #expect(backend.previewRequest?.format == .jpeg)
    }

    @Test("codes human output escapes QR control characters")
    func codesHumanOutputIsTerminalSafe() async throws {
        let backend = CameraCommandBackend()

        try await TrailCommand.execute(
            arguments: ["camera", "codes", "--device", "ios:camera"],
            environment: backend.environment(),
        )

        #expect(backend.standardOutput.contains("line\\nnext"))
        #expect(!backend.standardOutput.contains("line\nnext"))
    }
}

private struct CameraSetRequest: Sendable {
    let deviceID: String
    let selection: CameraSourceSelection
}

private struct CameraPreviewInvocation: Sendable {
    let maxWidth: Int?
    let format: CameraPreviewFormat
}

private struct CameraPreviewWrite: Sendable {
    let data: Data
    let destination: URL
    let overwrite: Bool
}

private final class CameraCommandBackend: Sendable {
    private struct State: Sendable {
        var request: CameraSetRequest?
        var previewRequest: CameraPreviewInvocation?
        var previewWrite: CameraPreviewWrite?
        var standardOutput = ""
    }

    private let state = Mutex(State())
    var request: CameraSetRequest? { state.withLock { $0.request } }
    var previewRequest: CameraPreviewInvocation? { state.withLock { $0.previewRequest } }
    var previewWrite: CameraPreviewWrite? { state.withLock { $0.previewWrite } }
    var standardOutput: String { state.withLock { $0.standardOutput } }

    func environment() -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpectedCameraCommand() },
            shutdownDaemon: { throw unexpectedCameraCommand() },
            devices: {
                DeviceList(
                    devices: [DeviceDescriptor(
                        deviceID: "ios:camera",
                        reference: "ios:camera",
                        platform: .ios,
                        environment: .simulator,
                        name: "Camera",
                        runtime: "iOS 27.2",
                        observedState: .started,
                        bootIdentity: "boot-camera",
                        sessionReadiness: .ready,
                        diagnostic: nil,
                        observedMonotonicNanoseconds: 1,
                    )],
                    diagnostics: [],
                    metadata: cameraCommandMetadata,
                )
            },
            sessions: { throw unexpectedCameraCommand() },
            probeSession: { _ in throw unexpectedCameraCommand() },
            describeCamera: { deviceID in
                CameraDescriptionResult(
                    deviceID: deviceID,
                    sessionID: "session-camera",
                    generation: 1,
                    description: .init(
                        supportedSources: CameraSourceKind.allCases,
                        requiresColdBoot: [.video, .webcam],
                        coldBootPolicy: .userApprovalRequired,
                        coldBootHint: "-camera-back imagefile:/tmp/trail/source.png",
                        appliesOn: .nextCameraOpen,
                        previewOrigin: .injectedSource,
                        runtime: .init(state: .off),
                    ),
                    metadata: cameraCommandMetadata,
                )
            },
            setCameraSource: { deviceID, selection in
                self.state.withLock { $0.request = .init(deviceID: deviceID, selection: selection) }
                let previous = CameraRuntimeSnapshot(state: .off)
                let current = CameraRuntimeSnapshot(
                    state: .pending,
                    pendingSource: selection.source,
                    applicationID: selection.applicationID,
                    diagnostic: .init(
                        code: "android_camera_cold_boot_required",
                        message: "Camera source requires a caller-approved cold boot.",
                        fields: [
                            .init(
                                key: "requiredFlag",
                                value: "-camera-back videofile:/tmp/clip.mov",
                            ),
                        ],
                    ),
                )
                return CameraMutationResult(
                    deviceID: deviceID,
                    sessionID: "session-camera",
                    generation: 1,
                    report: .init(
                        operation: .setSource,
                        disposition: .committed,
                        previous: previous,
                        current: current,
                    ),
                    metadata: cameraCommandMetadata,
                )
            },
            captureCameraPreview: { deviceID, maxWidth, format in
                self.state.withLock {
                    $0.previewRequest = .init(maxWidth: maxWidth, format: format)
                }
                return CameraPreviewResult(
                    deviceID: deviceID,
                    sessionID: "session-camera",
                    generation: 2,
                    frame: CameraPreviewFrame(
                        format: format,
                        data: Data([9, 8, 7]),
                        width: 320,
                        height: 240,
                        origin: .deviceFrame,
                        safeArea: .init(x: 0, y: 0, width: 320, height: 240),
                    ),
                    metadata: cameraCommandMetadata,
                )
            },
            readCameraCodes: { deviceID in
                try CameraCodesResult(
                    deviceID: deviceID,
                    sessionID: "session-camera",
                    generation: 2,
                    codes: [CameraFrameCode(payload: "line\nnext")],
                    metadata: cameraCommandMetadata,
                )
            },
            openSessionHold: { _ in throw unexpectedCameraCommand() },
            writeFile: { data, destination, overwrite in
                self.state.withLock {
                    $0.previewWrite = .init(
                        data: data,
                        destination: destination,
                        overwrite: overwrite,
                    )
                }
            },
            waitForInterrupt: {},
            writeStandardOutput: { value in
                self.state.withLock { $0.standardOutput += value }
            },
            writeStandardError: { _ in },
        )
    }
}

private let cameraCommandMetadata = ResponseMetadata(
    protocolVersion: .current,
    correlationID: "corr-camera-cli",
)

private func unexpectedCameraCommand() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected Camera CLI test operation.")
}
