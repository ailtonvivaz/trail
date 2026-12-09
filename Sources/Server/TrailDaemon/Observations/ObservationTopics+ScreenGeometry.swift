import Foundation
import Synchronization
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let screenGeometryTopicName = "screenGeometry"

    /// `screenGeometry` (device, state): the device's screen geometry (viewport, pixel size,
    /// orientation, lit display), as `POST /v0/screen-info` reads it.
    /// Read again on the daemon's own turns and folds (any client) and on the platform's geometry
    /// signal (`DaemonApplication.observeScreenGeometryChanges`): the iOS Simulator's CoreDevice
    /// display reports (a turn from Device Hub or the guest) and fold controller, the Android
    /// Emulator's Runner screen change push (a turn relayouts every window) and fold posture.
    /// Reads are spaced 300 ms apart (the Android push fires on every redraw) and a 30 s safety
    /// read covers a source that is down. Each read carries its own capture time, so a reading
    /// whose geometry did not change answers the value already emitted
    /// (`ScreenGeometryObservationMemory`) and subscribers only see a real change.
    static func screenGeometry(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: screenGeometryTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            try Self.refuseParameters(key)
            // One memory per shared observation (per device): never shared between devices.
            let memory = ScreenGeometryObservationMemory()
            return try await Self.signaledDeviceTopic(
                name: Self.screenGeometryTopicName,
                safetyInterval: .seconds(30),
                minimumReadSpacing: .milliseconds(300),
                signals: { deviceID, _ in
                    application.observeScreenGeometryChanges(
                        deviceID: deviceID,
                        owner: try Self.screenGeometryObserverOwner(operation: "device.screen-geometry.observe-changes")
                    )
                },
                recoveries: { application.deviceAvailabilityChanges() }
            ) { deviceID, _ -> Components.Schemas.ScreenInfoResponse in
                let info = try await application.getScreenInfo(
                    deviceID: deviceID,
                    owner: try Self.screenGeometryObserverOwner(operation: "device.screen-geometry.read")
                )
                return memory.settle(try DaemonWireMapper.screenInfo(
                    info,
                    correlationID: "observation",
                    protocolVersion: .current
                ))
            }.makeFeed(key, client)
        }
    }

    private static func screenGeometryObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}

/// The last screen geometry one shared observation emitted. A read carries its capture time (and
/// the Session generation it went through), so two reads of an unchanged screen never encode
/// alike; when the geometry is the same, the read answers the value already emitted and the hub
/// never re-sends it.
final class ScreenGeometryObservationMemory: Sendable {
    private let last = Mutex<Components.Schemas.ScreenInfoResponse?>(nil)

    init() {}

    func settle(_ next: Components.Schemas.ScreenInfoResponse) -> Components.Schemas.ScreenInfoResponse {
        last.withLock { last in
            if let previous = last, previous.deviceId == next.deviceId, previous.geometry == next.geometry {
                return previous
            }
            last = next
            return next
        }
    }
}
