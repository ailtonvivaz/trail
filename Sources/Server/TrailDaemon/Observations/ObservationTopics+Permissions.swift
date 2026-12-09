import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// The application permissions topic.
    static func permissionTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [permissions(application: application)]
    }

    static let permissionsTopicName = "permissions"

    /// `permissions` (device, state): one application's permissions, the same finite read as the
    /// permissions list route with the same payload object. Re-read when the device's provider
    /// signals a possible change (iOS Simulator: file-system events on the simulator's TCC and
    /// settings files; Android: the foreground application changing) and on the provider's safety
    /// interval (iOS 30 s, the read spawns several processes; Android 3 s). The daemon's observer
    /// owns every lease: one finite lease per read, and one for the signal while it is observed.
    /// Params: `applicationId` (required).
    private static func permissions(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: permissionsTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            let applicationID = try PermissionTopicParameters.applicationID(key)
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The permissions topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            let readOwner = try Self.permissionsObserverOwner(operation: "tools.permissions.list")
            let signalOwner = try Self.permissionsObserverOwner(operation: "tools.permissions.observe")
            let safetyInterval = await application.permissionsSafetyInterval(deviceID: deviceID)
            return try await Self.signaledDeviceTopic(
                name: Self.permissionsTopicName,
                safetyInterval: safetyInterval,
                signals: { deviceID, _ in
                    try await application.observePermissionChanges(
                        deviceID: deviceID,
                        bundleID: applicationID,
                        owner: signalOwner
                    )
                },
                recoveries: { application.deviceAvailabilityChanges() },
                read: { deviceID, _ -> Components.Schemas.AppPermissionsResponse in
                    let result = try await application.listAppPermissions(
                        deviceID: deviceID,
                        bundleID: applicationID,
                        owner: readOwner
                    )
                    return try DaemonWireMapper.appPermissions(
                        result,
                        correlationID: "observation",
                        protocolVersion: .current
                    )
                }
            ).makeFeed(key, client)
        }
    }

    private static func permissionsObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}

/// The parameters the permissions topic reads from the observation key.
private enum PermissionTopicParameters {
    static let allowed: Set<String> = ["applicationId"]

    /// An unknown parameter would only split the shared observation, and a missing or malformed
    /// application would be an `unavailable` reading that never changes: both refuse the
    /// subscription instead.
    static func applicationID(_ key: ObservationKey) throws -> String {
        if let unknown = key.parameters.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw invalid(unknown, "The topic does not take this parameter.")
        }
        guard let applicationID = key.parameters["applicationId"], !applicationID.isEmpty else {
            throw invalid("applicationId", "The permissions topic needs an application.")
        }
        do {
            try PermissionContract.validate(bundleID: applicationID)
        } catch {
            throw invalid("applicationId", "The application identifier is not valid.")
        }
        return applicationID
    }

    static func invalid(_ parameter: String, _ message: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [.init(key: "field", value: "params.\(parameter)")]
        )
    }
}
