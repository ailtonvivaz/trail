import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `regional` (device, state): language, region, time zone and time as
    /// `POST /v0/tools/regional/get` answers. Read again after every change made through the
    /// daemon (CLI, MCP, an agent, a Desktop) and when the device itself changes: the Runner's
    /// locale, time zone and time broadcasts on the Android Emulator, the global preferences file
    /// on the iOS Simulator (the Settings app). 30 s safety.
    static func regional(application: DaemonApplication) -> ObservationTopicDescriptor {
        signaledDeviceTopic(
            name: "regional",
            safetyInterval: .seconds(30),
            signals: { deviceID, _ in
                application.observeRegionalChanges(
                    deviceID: deviceID,
                    owner: try Self.regionalObserverOwner(operation: "regional.observe-changes")
                )
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.RegionalSettingsResponse in
            let result = try await application.regionalSettings(
                deviceID: deviceID,
                owner: try Self.regionalObserverOwner(operation: "regional.get")
            )
            return try DaemonWireMapper.regionalSettingsResponse(
                result,
                correlationID: "observation",
                protocolVersion: .current
            )
        }
    }

    private static func regionalObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-regional"
        )
    }
}
