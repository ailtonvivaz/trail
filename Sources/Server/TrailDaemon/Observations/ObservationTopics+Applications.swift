import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `applications` (device, state): the installed applications as `POST /v0/applications/list`
    /// answers. Read when an application is installed, updated or removed, by Trail or anything
    /// else: the Runner's package broadcasts on the Android Emulator, the bundle folder on the iOS
    /// Simulator; 30 s safety.
    static func applications(application: DaemonApplication) -> ObservationTopicDescriptor {
        signaledDeviceTopic(
            name: "applications",
            safetyInterval: .seconds(30),
            signals: { deviceID, _ in
                try await application.observeApplicationInventoryChanges(
                    deviceID: deviceID,
                    owner: try Self.applicationsObserverOwner(operation: "applications.observe-changes")
                )
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.ApplicationListResponse in
            let list = try await application.listApplications(
                deviceID: deviceID,
                owner: try Self.applicationsObserverOwner(operation: "applications.list")
            )
            return DaemonWireMapper.applicationList(
                list,
                correlationID: "observation",
                protocolVersion: .current
            )
        }
    }

    private static func applicationsObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .daemon,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-applications"
        )
    }
}
