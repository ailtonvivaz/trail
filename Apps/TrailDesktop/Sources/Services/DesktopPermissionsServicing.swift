import Foundation
import OSLog
import TrailClient

protocol DesktopPermissionsServicing: Sendable {
    func permissionsCapability(deviceID: String) async throws -> DesktopPermissionsCapability
    func appPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog
    func setAppPermission(
        deviceID: String,
        applicationID: String,
        kind: DesktopPermissionKind,
        status: DesktopPermissionStatus
    ) async throws -> DesktopPermissionsCatalog
    func resetAppPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog
    /// The app's permissions as the daemon follows them (`permissions` observation topic): a
    /// failed reading is a `.failure` element, not the end; the client below reconnects on its own.
    func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>, any Error>
}

extension DesktopPermissionsServicing {
    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    let catalog = try await service.appPermissions(
                        deviceID: deviceID,
                        applicationID: applicationID
                    )
                    continuation.yield(.value(.success(catalog)))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite permissions read cancelled")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite permissions read failed code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopPermissionsServicing {
    func permissionsCapability(deviceID: String) async throws -> DesktopPermissionsCapability {
        Self.permissionsCapability(
            try await client.toolCapabilities(deviceID: deviceID),
            expectedDeviceID: deviceID
        )
    }

    func appPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        let target = DesktopPermissionsTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.permissionsCatalog(
            try await client.listAppPermissions(deviceID: deviceID, bundleID: applicationID),
            expectedTarget: target
        )
    }

    func setAppPermission(
        deviceID: String,
        applicationID: String,
        kind: DesktopPermissionKind,
        status: DesktopPermissionStatus
    ) async throws -> DesktopPermissionsCatalog {
        let target = DesktopPermissionsTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.permissionsCatalog(
            try await client.setAppPermission(
                deviceID: deviceID,
                bundleID: applicationID,
                kind: Self.permissionKind(kind),
                status: Self.permissionStatus(status)
            ),
            expectedTarget: target
        )
    }

    func resetAppPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        let target = DesktopPermissionsTarget(deviceID: deviceID, applicationID: applicationID)
        return try Self.permissionsCatalog(
            try await client.resetAppPermissions(deviceID: deviceID, bundleID: applicationID),
            expectedTarget: target
        )
    }

    func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopPermissionsCatalog, any Error>>, any Error> {
        let target = DesktopPermissionsTarget(deviceID: deviceID, applicationID: applicationID)
        return Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AppPermissionsResult>>.permissions(
                deviceID: deviceID,
                applicationID: applicationID
            )),
            topic: "permissions"
        ) { reading in
            reading.desktopToolResult {
                try Self.permissionsCatalog($0, expectedTarget: target)
            }
        }
    }

    static func permissionsCapability(
        _ report: ToolCapabilityReport,
        expectedDeviceID: String
    ) -> DesktopPermissionsCapability {
        guard report.deviceID == expectedDeviceID else {
            let operation = DesktopPermissionsOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopPermissionsDiagnostic(code: "permissions_capability_target_mismatch")
            )
            return DesktopPermissionsCapability(list: operation, set: operation, reset: operation)
        }
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .permissions }) else {
            let operation = DesktopPermissionsOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopPermissionsDiagnostic(code: "permissions_capability_missing")
            )
            return DesktopPermissionsCapability(list: operation, set: operation, reset: operation)
        }
        return DesktopPermissionsCapability(
            list: permissionsOperation("list", in: capability),
            set: permissionsOperation("set", in: capability),
            reset: permissionsOperation("reset", in: capability)
        )
    }

    static func permissionsCatalog(
        _ result: AppPermissionsResult,
        expectedTarget: DesktopPermissionsTarget
    ) throws -> DesktopPermissionsCatalog {
        guard result.deviceID == expectedTarget.deviceID else {
            throw DesktopPermissionsServiceError.invalidResponse("permissions_device_mismatch")
        }
        guard result.bundleID == expectedTarget.applicationID else {
            throw DesktopPermissionsServiceError.invalidResponse("permissions_application_mismatch")
        }
        var seenIDs: Set<DesktopPermissionRowID> = []
        let rows = try result.permissions.map { permission in
            let kind = permissionKind(permission.kind)
            let id: DesktopPermissionRowID
            if kind == .unknown {
                guard permission.nativeIdentifiers.count == 1,
                      let nativeIdentifier = permission.nativeIdentifiers.first,
                      !nativeIdentifier.isEmpty
                else {
                    throw DesktopPermissionsServiceError.invalidResponse(
                        "permissions_unknown_identity_invalid"
                    )
                }
                id = .unknown(nativeIdentifier: nativeIdentifier)
            } else {
                id = .canonical(kind)
            }
            guard seenIDs.insert(id).inserted else {
                throw DesktopPermissionsServiceError.invalidResponse("permissions_duplicate_row")
            }
            return DesktopPermissionRow(
                id: id,
                kind: kind,
                status: permissionStatus(permission.status),
                settableStatuses: permission.settableStatuses.map(permissionStatus),
                nativeIdentifiers: permission.nativeIdentifiers,
                impacts: Dictionary(uniqueKeysWithValues: permission.impacts.map { status, impact in
                    (permissionStatus(status), permissionImpact(impact))
                })
            )
        }
        return DesktopPermissionsCatalog(
            target: expectedTarget,
            sessionID: result.sessionID,
            generation: result.generation,
            rows: rows
        )
    }

    private static func permissionsOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopPermissionsOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID }) else {
            return DesktopPermissionsOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopPermissionsDiagnostic(code: "permissions_\(operationID)_missing")
            )
        }
        let status: DesktopPermissionsOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        return DesktopPermissionsOperationAvailability(
            status: status,
            diagnostic: (operation.diagnostic ?? capability.diagnostic).map {
                DesktopPermissionsDiagnostic(code: $0.code)
            }
        )
    }

    private static func permissionKind(_ kind: PermissionKind) -> DesktopPermissionKind {
        switch kind {
        case .location: .location
        case .camera: .camera
        case .microphone: .microphone
        case .photos: .photos
        case .contacts: .contacts
        case .calendar: .calendar
        case .reminders: .reminders
        case .motion: .motion
        case .mediaLibrary: .mediaLibrary
        case .siri: .siri
        case .notifications: .notifications
        case .tracking: .tracking
        case .bluetooth: .bluetooth
        case .speechRecognition: .speechRecognition
        case .faceID: .faceID
        case .health: .health
        case .localNetwork: .localNetwork
        case .phone: .phone
        case .sms: .sms
        case .storage: .storage
        case .sensors: .sensors
        case .nearbyDevices: .nearbyDevices
        case .unknown: .unknown
        }
    }

    private static func permissionKind(_ kind: DesktopPermissionKind) -> PermissionKind {
        switch kind {
        case .location: .location
        case .camera: .camera
        case .microphone: .microphone
        case .photos: .photos
        case .contacts: .contacts
        case .calendar: .calendar
        case .reminders: .reminders
        case .motion: .motion
        case .mediaLibrary: .mediaLibrary
        case .siri: .siri
        case .notifications: .notifications
        case .tracking: .tracking
        case .bluetooth: .bluetooth
        case .speechRecognition: .speechRecognition
        case .faceID: .faceID
        case .health: .health
        case .localNetwork: .localNetwork
        case .phone: .phone
        case .sms: .sms
        case .storage: .storage
        case .sensors: .sensors
        case .nearbyDevices: .nearbyDevices
        case .unknown: .unknown
        }
    }

    private static func permissionStatus(_ status: PermissionStatus) -> DesktopPermissionStatus {
        switch status {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .granted: .granted
        case .grantedWhileUsing: .grantedWhileUsing
        case .grantedAlways: .grantedAlways
        case .grantedLimited: .grantedLimited
        case .grantedApproximate: .grantedApproximate
        case .mixed: .mixed
        case .unknown: .unknown
        }
    }

    private static func permissionStatus(_ status: DesktopPermissionStatus) -> PermissionStatus {
        switch status {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .granted: .granted
        case .grantedWhileUsing: .grantedWhileUsing
        case .grantedAlways: .grantedAlways
        case .grantedLimited: .grantedLimited
        case .grantedApproximate: .grantedApproximate
        case .mixed: .mixed
        case .unknown: .unknown
        }
    }

    private static func permissionImpact(_ impact: PermissionChangeImpact) -> DesktopPermissionImpact {
        switch impact {
        case .none: .none
        case .appRestart: .appRestart
        case .springboardRestart: .springboardRestart
        }
    }
}
