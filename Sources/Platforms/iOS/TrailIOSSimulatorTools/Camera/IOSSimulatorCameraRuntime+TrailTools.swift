import Foundation
import TrailRuntime
import TrailTools

public extension CameraFrameFit {
    init(_ fit: CameraSourceFit) {
        switch fit {
        case .contain: self = .contain
        case .cover: self = .cover
        }
    }

    var toolValue: CameraSourceFit {
        switch self {
        case .contain: .contain
        case .cover: .cover
        }
    }
}

public extension IOSCameraRuntimeSource {
    init(_ source: CameraSource) throws {
        switch source.kind {
        case .image:
            guard let path = source.path else {
                throw IOSCameraRuntimeError.invalidSource("Image source path is missing")
            }
            self = .image(fileURL: URL(fileURLWithPath: path), fit: .init(source.fit), mirror: source.mirror)
        case .video:
            guard let path = source.path else {
                throw IOSCameraRuntimeError.invalidSource("Video source path is missing")
            }
            self = .video(fileURL: URL(fileURLWithPath: path), fit: .init(source.fit), mirror: source.mirror)
        case .webcam:
            self = .webcam(deviceID: source.webcamID, fit: .init(source.fit), mirror: source.mirror)
        }
    }

    var toolValue: CameraSource {
        get throws {
            switch self {
            case let .image(fileURL, fit, mirror):
                return try CameraSource(kind: .image, path: fileURL.path, fit: fit.toolValue, mirror: mirror)
            case let .video(fileURL, fit, mirror):
                return try CameraSource(kind: .video, path: fileURL.path, fit: fit.toolValue, mirror: mirror)
            case let .webcam(deviceID, fit, mirror):
                return try CameraSource(kind: .webcam, webcamID: deviceID, fit: fit.toolValue, mirror: mirror)
            }
        }
    }
}

public extension IOSSimulatorCameraRuntime {
    func prepare(
        source: CameraSource,
        geometry: CameraPixelGeometry,
        frameURL: URL
    ) async throws -> IOSCameraRuntimePreparation {
        try await prepare(
            source: IOSCameraRuntimeSource(source),
            geometry: geometry,
            frameURL: frameURL
        )
    }
}

public extension IOSCameraRuntimeSnapshot {
    /// Adapts producer lifecycle to the public Tool contract. The provider may override `state`
    /// with `.pending` until the guest hook handshake proves that the current app process is using
    /// the published frame.
    func toolSnapshot(
        state override: CameraRuntimeState? = nil,
        applicationID: String? = nil,
        processID: Int? = nil
    ) throws -> CameraRuntimeSnapshot {
        let resolvedState = override ?? defaultToolState
        let source = try source?.toolValue
        let diagnostic = diagnostic.map {
            SafeDiagnostic(code: "ios_camera_runtime", message: $0)
        }
        return CameraRuntimeSnapshot(
            state: resolvedState,
            activeSource: resolvedState == .active ? source : nil,
            pendingSource: resolvedState == .pending || resolvedState == .failed ? source : nil,
            applicationID: applicationID,
            processID: processID,
            diagnostic: diagnostic
        )
    }

    func transactionReport(
        operation: CameraMutationOperation,
        previous: CameraRuntimeSnapshot,
        state override: CameraRuntimeState? = nil,
        applicationID: String? = nil,
        processID: Int? = nil,
        disposition: CameraTransactionDisposition = .committed,
        failure: SafeDiagnostic? = nil,
        rollbackFailure: SafeDiagnostic? = nil
    ) throws -> CameraTransactionReport {
        try CameraTransactionReport(
            operation: operation,
            disposition: disposition,
            previous: previous,
            current: toolSnapshot(
                state: override,
                applicationID: applicationID,
                processID: processID
            ),
            failure: failure,
            rollbackFailure: rollbackFailure
        )
    }

    private var defaultToolState: CameraRuntimeState {
        switch phase {
        case .off: .off
        case .prepared, .released: .pending
        case .standby, .running: .active
        case .failed: .failed
        }
    }
}
