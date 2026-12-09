import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `networkCondition` (device, state): the network condition of the device's current traffic,
    /// as `POST /v0/network-condition-states` reads it for that traffic. Unavailable while the
    /// device has no traffic, or one that cannot be shaped (the JavaScript source, a traffic
    /// starting or stopping). The condition lives in the daemon's proxy, so every change goes through
    /// the daemon: re-read after each apply, clear or reconcile (any client) and each change of the
    /// device's traffic (start, stop, lifecycle), plus a 30 s safety read.
    static func networkCondition(application: DaemonApplication) -> ObservationTopicDescriptor {
        let descriptor = signaledDeviceTopic(
            name: "networkCondition",
            safetyInterval: .seconds(30),
            signals: { deviceID, _ in
                ChangeSignals.merged([
                    application.networkConditionChanges(),
                    application.networkTrafficChanges(deviceID: deviceID),
                ])
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.NetworkConditionStateResponse in
            let traffic = try await application.networkTrafficState(deviceID: deviceID)
            guard let trafficID = traffic.trafficID, !trafficID.isEmpty else {
                throw TrailError(
                    code: .targetNotFound,
                    message: "The device has no network traffic; start one to shape its network.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
            return try DaemonWireMapper.networkConditionState(
                try await application.networkConditionState(trafficID: trafficID),
                correlationID: "observation",
                protocolVersion: .current
            )
        }
        return ObservationTopicDescriptor(
            name: descriptor.name,
            topicClass: descriptor.topicClass,
            scope: descriptor.scope,
            makeFeed: { key, client in
                try Self.refuseParameters(key)
                return try await descriptor.makeFeed(key, client)
            }
        )
    }
}
