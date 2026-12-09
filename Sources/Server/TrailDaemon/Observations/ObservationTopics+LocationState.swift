import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `location` (device, state): the device's simulated location as
    /// `POST /v0/location-readbacks` reads it. Re-read after every location set or cleared through
    /// the daemon (any client), every status of the device's trip (one per step) and, on
    /// the Android Emulator, every move of the guest's GPS fix (the Runner's push:
    /// Extended Controls, `adb emu geo fix`). The iOS Simulator cannot be read back (the answer is
    /// what Trail applied), so a location set from Xcode or `simctl` outside Trail never shows.
    /// The readback carries `place` (what titles the position: a teleport to a place, arrival at a
    /// trip's destination). 30 s safety read on both.
    ///
    /// Side effect on Android: the push needs an active GPS request
    /// (with GPS off, a `geo fix` never reaches the guest, so a passive listener hears nothing),
    /// and Android shows its location indicator in the status bar while somebody observes this
    /// topic; screenshots and recordings taken meanwhile carry it.
    static func location(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "location",
            topicClass: .state,
            scope: .device,
        ) { key, client in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The location topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            return try await Self.signaledDeviceTopic(
                name: "location",
                safetyInterval: .seconds(30),
                signals: { deviceID, _ in
                    application.observeLocationChanges(
                        deviceID: deviceID,
                        owner: try Self.locationObserverOwner(operation: "tools.location.observe-changes")
                    )
                },
                recoveries: { application.deviceAvailabilityChanges() }
            ) { deviceID, _ -> Components.Schemas.LocationReadbackResponse in
                let result = try await application.currentLocation(
                    deviceID: deviceID,
                    owner: try Self.locationObserverOwner(operation: "tools.location.current")
                )
                return try DaemonWireMapper.locationReadback(
                    result,
                    correlationID: "observation",
                    protocolVersion: .current
                )
            }.makeFeed(key, client)
        }
    }

    /// `locationPlaces` (global, state): the saved places as `/v0/location-places`
    /// answers. `places` are the recents (pinned first, then last use, at most 30 unpinned), and
    /// the daemon adds a place on every teleport to a place and every trip start, from any client. The places file lives in the daemon's data folder and only the daemon writes it:
    /// read after every change made through the daemon (any client), plus a 30 s safety read.
    static func locationPlaces(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "locationPlaces",
            topicClass: .state,
            scope: .global,
        ) { key, _ in
            try Self.refuseParameters(key)
            return StateObservationFeed<Components.Schemas.LocationPlacesResponse>(values: {
                SignaledObservationSource(
                    name: "locationPlaces",
                    safetyInterval: .seconds(30),
                    debounce: .milliseconds(150),
                    signals: { application.locationPlacesChanges() },
                    read: {
                        DaemonWireMapper.locationPlaces(
                            try await application.locationPlaces(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }

    private static func locationObserverOwner(operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: observerClientInstanceID,
            operation: operation,
            correlationID: "observation-\(operation)"
        )
    }
}
