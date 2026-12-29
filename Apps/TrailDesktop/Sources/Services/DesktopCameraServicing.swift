import Foundation
import OSLog
import TrailClient

protocol DesktopCameraServicing: Sendable {
    func describeCamera(deviceID: String) async throws -> DesktopCameraDescription
    func setCameraSource(
        deviceID: String,
        applicationID: String,
        source: DesktopCameraSource
    ) async throws -> DesktopCameraMutation
    func clearCamera(deviceID: String) async throws -> DesktopCameraMutation
    func cameraHealth(deviceID: String) async throws -> DesktopCameraHealth
    func restartCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation
    func releaseCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation
    func confirmCameraActive(deviceID: String) async throws -> (confirmed: Bool, runtime: DesktopCameraRuntime)
    func captureCameraPreview(deviceID: String, maxWidth: Int?) async throws -> DesktopCameraPreview?
    func readCameraCodes(deviceID: String) async throws -> DesktopCameraCodesState
    /// The device's Camera state as the daemon pushes it (`camera` observation topic): one element
    /// per change any client makes; a failed reading is a `.failure` element, not the end. The
    /// client below reconnects on its own.
    func observeCameraHealth(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error>
}

extension DesktopCameraServicing {
    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeCameraHealth(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    let health = try await service.cameraHealth(deviceID: deviceID)
                    continuation.yield(.value(.success(health)))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite Camera health read cancelled")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite Camera health read failed code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

enum DesktopCameraServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)

    var technicalCode: String {
        switch self {
        case let .invalidResponse(code): code
        }
    }
}

extension TrailDesktopService: DesktopCameraServicing {
    func describeCamera(deviceID: String) async throws -> DesktopCameraDescription {
        try Self.cameraDescription(
            await client.describeCamera(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func setCameraSource(
        deviceID: String,
        applicationID: String,
        source: DesktopCameraSource
    ) async throws -> DesktopCameraMutation {
        let selection = try CameraSourceSelection(
            source: CameraSource(
                kind: Self.cameraSourceKind(source.kind),
                path: source.path,
                webcamID: source.webcamID,
                fit: Self.cameraSourceFit(source.fit),
                mirror: source.mirror
            ),
            applicationID: applicationID
        )
        return try Self.cameraMutation(
            await client.setCameraSource(deviceID: deviceID, selection: selection),
            expectedDeviceID: deviceID,
            expectedApplicationID: applicationID
        )
    }

    func clearCamera(deviceID: String) async throws -> DesktopCameraMutation {
        try Self.cameraMutation(
            await client.clearCamera(deviceID: deviceID),
            expectedDeviceID: deviceID,
            expectedApplicationID: nil
        )
    }

    func cameraHealth(deviceID: String) async throws -> DesktopCameraHealth {
        try Self.cameraHealth(
            try await client.cameraRuntimeHealth(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func observeCameraHealth(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopCameraHealth, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<CameraRuntimeHealthResult>>.camera(
                deviceID: deviceID
            )),
            topic: "camera"
        ) { reading in
            reading.desktopToolResult {
                try Self.cameraHealth($0, expectedDeviceID: deviceID)
            }
        }
    }

    static func cameraHealth(
        _ result: CameraRuntimeHealthResult,
        expectedDeviceID: String
    ) throws -> DesktopCameraHealth {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_health_device_mismatch")
        }
        return DesktopCameraHealth(
            healthy: result.healthy,
            runtime: cameraRuntime(result.runtime)
        )
    }

    func restartCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation {
        try Self.cameraMutation(
            await client.restartCameraRuntime(deviceID: deviceID),
            expectedDeviceID: deviceID,
            expectedApplicationID: nil
        )
    }

    func releaseCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation {
        try Self.cameraMutation(
            await client.releaseCameraRuntime(deviceID: deviceID),
            expectedDeviceID: deviceID,
            expectedApplicationID: nil
        )
    }

    func confirmCameraActive(
        deviceID: String
    ) async throws -> (confirmed: Bool, runtime: DesktopCameraRuntime) {
        let result = try await client.confirmCameraActive(deviceID: deviceID)
        guard result.deviceID == deviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_confirmation_device_mismatch")
        }
        return (result.confirmed, Self.cameraRuntime(result.runtime))
    }

    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int?
    ) async throws -> DesktopCameraPreview? {
        try Self.cameraPreview(
            await client.captureCameraPreview(
                deviceID: deviceID,
                maxWidth: maxWidth,
                format: .png
            ),
            expectedDeviceID: deviceID
        )
    }

    func readCameraCodes(deviceID: String) async throws -> DesktopCameraCodesState {
        try Self.cameraCodes(
            await client.readCameraCodes(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    static func cameraPreview(
        _ result: CameraPreviewResult,
        expectedDeviceID: String
    ) throws -> DesktopCameraPreview? {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_preview_device_mismatch")
        }
        guard let frame = result.frame else { return nil }
        try validateCameraPreview(frame)
        let format: DesktopCameraPreviewFormat = switch frame.format {
        case .png: .png
        case .jpeg: .jpeg
        }
        return DesktopCameraPreview(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            format: format,
            data: frame.data,
            width: frame.width,
            height: frame.height,
            origin: cameraPreviewOrigin(frame.origin),
            safeArea: cameraRect(frame.safeArea),
            correlationID: result.metadata.correlationID
        )
    }

    static func cameraCodes(
        _ result: CameraCodesResult,
        expectedDeviceID: String
    ) throws -> DesktopCameraCodesState {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_codes_device_mismatch")
        }
        guard let codes = result.codes else { return .unavailable }
        return .known(codes.map {
            DesktopCameraCode(payload: $0.payload, symbology: $0.symbology.rawValue)
        })
    }

    static func cameraDescription(
        _ result: CameraDescriptionResult,
        expectedDeviceID: String
    ) throws -> DesktopCameraDescription {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_description_device_mismatch")
        }
        let description = result.description
        if let frame = description.frame {
            try validateCameraGeometry(frame)
        }
        guard Set(description.surfaces.map(\.id)).count == description.surfaces.count else {
            throw DesktopCameraServiceError.invalidResponse("camera_description_duplicate_surface")
        }
        let coldBootPolicy: DesktopCameraColdBootPolicy = switch description.coldBootPolicy {
        case .unsupported: .unsupported
        case .userApprovalRequired: .userApprovalRequired
        }
        let appliesOn: DesktopCameraApplyTiming = switch description.appliesOn {
        case .immediate: .immediate
        case .nextCameraOpen: .nextCameraOpen
        }
        return DesktopCameraDescription(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            supportedSources: description.supportedSources.compactMap(cameraSourceKind),
            requiresColdBoot: Set(description.requiresColdBoot.compactMap(cameraSourceKind)),
            fitSources: Set(description.fitSources.compactMap(cameraSourceKind)),
            mirrorSources: Set(description.mirrorSources.compactMap(cameraSourceKind)),
            coldBootPolicy: coldBootPolicy,
            coldBootHint: description.coldBootHint,
            appliesOn: appliesOn,
            surfaces: description.surfaces.map {
                DesktopCameraSurface(id: $0.id, supported: $0.supported, note: $0.note)
            },
            previewOrigin: description.previewOrigin.map(cameraPreviewOrigin),
            frame: description.frame.map(cameraGeometry),
            runtime: cameraRuntime(description.runtime),
            warnings: description.warnings.map(cameraDiagnostic),
            correlationID: result.metadata.correlationID
        )
    }

    static func cameraMutation(
        _ result: CameraMutationResult,
        expectedDeviceID: String,
        expectedApplicationID: String?
    ) throws -> DesktopCameraMutation {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopCameraServiceError.invalidResponse("camera_mutation_device_mismatch")
        }
        let runtime = cameraRuntime(result.report.current)
        if result.report.committed,
           runtime.state != .off,
           let expectedApplicationID,
           runtime.applicationID != expectedApplicationID
        {
            throw DesktopCameraServiceError.invalidResponse("camera_mutation_application_mismatch")
        }
        let operation: DesktopCameraMutationOperation = switch result.report.operation {
        case .setSource: .setSource
        case .clear: .clear
        case .restartRuntime: .restartRuntime
        case .releaseRuntime: .releaseRuntime
        }
        let disposition: DesktopCameraMutationDisposition = switch result.report.disposition {
        case .committed: .committed
        case .unchanged: .unchanged
        case .rolledBack: .rolledBack
        case .rollbackFailed: .rollbackFailed
        }
        return DesktopCameraMutation(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            operation: operation,
            disposition: disposition,
            runtime: runtime,
            failure: result.report.failure.map(cameraDiagnostic),
            rollbackFailure: result.report.rollbackFailure.map(cameraDiagnostic),
            correlationID: result.metadata.correlationID
        )
    }
}

private extension TrailDesktopService {
    static func validateCameraGeometry(_ frame: CameraFrameGeometry) throws {
        guard frame.width > 0, frame.height > 0 else {
            throw DesktopCameraServiceError.invalidResponse("camera_geometry_invalid_size")
        }
        if let safeArea = frame.safeArea {
            try validateCameraRect(safeArea, width: frame.width, height: frame.height)
        }
    }

    static func validateCameraPreview(_ frame: CameraPreviewFrame) throws {
        guard !frame.data.isEmpty, frame.width > 0, frame.height > 0 else {
            throw DesktopCameraServiceError.invalidResponse("camera_preview_invalid_frame")
        }
        try validateCameraRect(frame.safeArea, width: frame.width, height: frame.height)
    }

    static func validateCameraRect(
        _ rect: CameraFrameRect,
        width: Int,
        height: Int
    ) throws {
        guard rect.x >= 0,
              rect.y >= 0,
              rect.width > 0,
              rect.height > 0,
              rect.width <= width,
              rect.height <= height,
              rect.x <= width - rect.width,
              rect.y <= height - rect.height
        else {
            throw DesktopCameraServiceError.invalidResponse("camera_safe_area_invalid")
        }
    }

    /// The pictures an app instance generates itself are not a source to choose here.
    static func cameraSourceKind(_ source: CameraSourceKind) -> DesktopCameraSourceKind? {
        switch source {
        case .image: .image
        case .video: .video
        case .webcam: .webcam
        case .pattern, .blue, .red: nil
        }
    }

    static func cameraSourceKind(_ source: DesktopCameraSourceKind) -> CameraSourceKind {
        switch source {
        case .image: .image
        case .video: .video
        case .webcam: .webcam
        }
    }

    static func cameraSourceFit(_ fit: CameraSourceFit) -> DesktopCameraSourceFit {
        switch fit {
        case .contain: .contain
        case .cover: .cover
        }
    }

    static func cameraSourceFit(_ fit: DesktopCameraSourceFit) -> CameraSourceFit {
        switch fit {
        case .contain: .contain
        case .cover: .cover
        }
    }

    static func cameraSource(_ source: CameraSource) -> DesktopCameraSource? {
        guard let kind = cameraSourceKind(source.kind) else { return nil }
        return DesktopCameraSource(
            kind: kind,
            path: source.path,
            webcamID: source.webcamID,
            fit: cameraSourceFit(source.fit),
            mirror: source.mirror
        )
    }

    static func cameraDiagnostic(_ diagnostic: SafeDiagnostic) -> DesktopCameraDiagnostic {
        DesktopCameraDiagnostic(
            code: diagnostic.code,
            message: diagnostic.message,
            fields: diagnostic.fields.map {
                DesktopCameraDiagnosticField(key: $0.key, value: $0.value)
            }
        )
    }

    static func cameraPreviewOrigin(_ origin: CameraPreviewOrigin) -> DesktopCameraPreviewOrigin {
        switch origin {
        case .deviceFrame: .deviceFrame
        case .injectedSource: .injectedSource
        }
    }

    static func cameraRect(_ rect: CameraFrameRect) -> DesktopCameraFrameRect {
        DesktopCameraFrameRect(
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height
        )
    }

    static func cameraGeometry(_ geometry: CameraFrameGeometry) -> DesktopCameraFrameGeometry {
        let source: DesktopCameraGeometrySource = switch geometry.source {
        case .trailCanonical: .trailCanonical
        case .platformDictated: .platformDictated
        }
        return DesktopCameraFrameGeometry(
            width: geometry.width,
            height: geometry.height,
            safeArea: geometry.safeArea.map(cameraRect),
            source: source
        )
    }
}

extension TrailDesktopService {
    static func cameraRuntime(_ runtime: CameraRuntimeSnapshot) -> DesktopCameraRuntime {
        // With a picture of the instance's own, nothing replaces the app's camera.
        let generated = (runtime.activeSource ?? runtime.pendingSource).map { cameraSourceKind($0.kind) == nil } ?? false
        let state: DesktopCameraRuntimeState = switch runtime.state {
        case _ where generated: .off
        case .off: .off
        case .pending: .pending
        case .active: .active
        case .failed: .failed
        }
        let captureState: DesktopCameraAppCaptureState? = runtime.captureState.map {
            switch $0 {
            case .waiting: .waiting
            case .streaming: .streaming
            case .closed: .closed
            }
        }
        return DesktopCameraRuntime(
            state: state,
            captureState: captureState,
            activeSource: runtime.activeSource.flatMap(cameraSource),
            pendingSource: runtime.pendingSource.flatMap(cameraSource),
            applicationID: runtime.applicationID,
            processID: runtime.processID,
            diagnostic: runtime.diagnostic.map(cameraDiagnostic)
        )
    }
}
