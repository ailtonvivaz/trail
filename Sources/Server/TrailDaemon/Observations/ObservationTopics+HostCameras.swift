import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `hostCameras` (device, state): the Mac cameras the device's Camera can use as a webcam
    /// source, as `POST /v0/camera-host-catalogs` answers it. Read again
    /// when a Mac camera is plugged in or out (AVFoundation's discovery session, no read in
    /// between). Trail's camera grant has no notification: a client that knows it changed (the
    /// person answered the prompt, came back from System Settings) asks for the host catalog, and
    /// the daemon pushes the new grant on this topic when that read finds it different
    /// (`DaemonApplication.noteHostCameraAuthorization`). A change nobody asked about shows on the
    /// 60 s read, the `mac_camera_grant` poll exception (`ObservationPollExceptions`).
    static func hostCameras(application: DaemonApplication) -> ObservationTopicDescriptor {
        let descriptor = signaledDeviceTopic(
            name: "hostCameras",
            safetyInterval: ObservationPollExceptions.macCameraGrant.interval,
            pollException: ObservationPollExceptions.macCameraGrant,
            signals: { _, _ in
                application.hostCameraChanges() ?? AsyncStream { $0.finish() }
            },
            recoveries: { application.deviceAvailabilityChanges() }
        ) { deviceID, _ -> Components.Schemas.HostCameraCatalogResponse in
            try DaemonWireMapper.hostCameraCatalog(
                try await application.listHostCameras(
                    deviceID: deviceID,
                    owner: try SessionOwnerRequest(
                        clientKind: .unknown,
                        clientInstanceID: observerClientInstanceID,
                        operation: "tools.camera.host-catalog",
                        correlationID: "observation-tools.camera.host-catalog"
                    )
                ),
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
