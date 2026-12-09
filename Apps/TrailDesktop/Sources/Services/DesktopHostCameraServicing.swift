import Foundation
import TrailClient

protocol DesktopHostCameraServicing: Sendable {
    func listHostCameras(deviceID: String) async throws -> DesktopHostCameraCatalog
    /// The Mac cameras the device's Camera can use as the daemon follows them (`hostCameras`
    /// observation topic): every camera plugged in or out, and the grant when asked again. A
    /// reading that cannot be had is a `.failure` element, not the end; the next reading replaces it.
    func observeHostCameras(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopHostCameraCatalog, PresentationError>>, any Error>
}

extension DesktopHostCameraServicing {
    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeHostCameras(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopHostCameraCatalog, PresentationError>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.value(.success(try await service.listHostCameras(deviceID: deviceID))))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite host camera read cancelled")
                } catch {
                    DesktopLog.tools.debug("Finite host camera read failed code=\(error: error)")
                    continuation.yield(.value(.failure(PresentationError.map(error))))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

enum DesktopHostCameraServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)
}

extension TrailDesktopService: DesktopHostCameraServicing {
    func listHostCameras(deviceID: String) async throws -> DesktopHostCameraCatalog {
        try Self.hostCameraCatalog(
            try await client.hostCameras(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func observeHostCameras(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopHostCameraCatalog, PresentationError>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<HostCameraCatalogResult>>.hostCameras(
                deviceID: deviceID
            )),
            topic: "hostCameras"
        ) { (reading: TrailObservedReading<HostCameraCatalogResult>)
            -> Result<DesktopHostCameraCatalog, PresentationError> in
            switch reading {
            case let .available(result):
                do {
                    return .success(try Self.hostCameraCatalog(result, expectedDeviceID: deviceID))
                } catch {
                    DesktopLog.tools.debug("Host camera reading rejected code=\(error: error)")
                    return .failure(PresentationError.map(error))
                }
            case let .unavailable(error):
                DesktopLog.tools.debug("Host camera reading unavailable code=\(error: error)")
                return .failure(PresentationError.map(error))
            }
        }
    }

    static func hostCameraCatalog(
        _ result: HostCameraCatalogResult,
        expectedDeviceID: String
    ) throws -> DesktopHostCameraCatalog {
        guard result.deviceID == expectedDeviceID else {
            throw DesktopHostCameraServiceError.invalidResponse(
                "host_camera_device_mismatch"
            )
        }
        let catalog = DesktopHostCameraCatalog(
            authorization: hostCameraAuthorization(result.catalog.authorization),
            devices: result.catalog.devices.map { device in
                DesktopHostCameraDevice(
                    id: device.id,
                    name: device.name,
                    kind: hostCameraKind(device.kind),
                    supported: device.supported,
                    selected: device.selected,
                    isDefault: device.isDefault,
                    diagnostics: device.diagnostics.map(hostCameraDiagnostic)
                )
            },
            diagnostics: result.catalog.diagnostics.map(hostCameraDiagnostic)
        )
        do {
            return try catalog.validated()
        } catch let error as DesktopHostCameraCatalogValidationError {
            let code = switch error {
            case .emptyStableID: "host_camera_catalog_empty_stable_id"
            case .duplicateStableID: "host_camera_catalog_duplicate_stable_id"
            }
            throw DesktopHostCameraServiceError.invalidResponse(
                code
            )
        }
    }

    private static func hostCameraDiagnostic(
        _ diagnostic: SafeDiagnostic
    ) -> DesktopHostCameraDiagnostic {
        DesktopHostCameraDiagnostic(
            code: diagnostic.code,
            message: diagnostic.message,
            fields: diagnostic.fields.map {
                DesktopHostCameraDiagnosticField(key: $0.key, value: $0.value)
            }
        )
    }

    private static func hostCameraAuthorization(
        _ authorization: HostCameraAuthorizationState
    ) -> DesktopHostCameraAuthorization {
        switch authorization {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        case .notApplicable: .notApplicable
        }
    }

    private static func hostCameraKind(
        _ kind: HostCameraKind
    ) -> DesktopHostCameraKind {
        switch kind {
        case .builtIn: .builtIn
        case .external: .external
        case .continuity: .continuity
        case .deskView: .deskView
        case .virtual: .virtual
        case .unknown: .unknown
        }
    }
}
