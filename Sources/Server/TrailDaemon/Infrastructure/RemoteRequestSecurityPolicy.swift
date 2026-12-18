import Foundation
import TrailRuntime

/// What Trail Remote's listener admits. A browser never reaches it (any `Origin` is refused);
/// a device without a paired client certificate may only pair; a paired device may only list
/// and run devices, use a physical one (and turn on its Wi-Fi connection), watch them, mirror them and drive them as the mirror does (touches, buttons
/// and turns ride the stream; a foldable's pose and its reading are their own operations), read
/// the screen geometry and fetch the device's 3D model. Everything else is refused, whatever the
/// certificate. The loopback listener keeps its own policy (`DaemonRequestSecurityPolicy`).
struct RemoteRequestSecurityPolicy: Sendable {
    /// Operations a device that is pairing (no client certificate yet) may call.
    static let pairingOperations: Set<String> = [
        "submitRemotePairing",
        "readRemotePairing",
        // Nearby pairing, without a secret: the Mac's approver decides.
        "submitNearbyPairing",
        "revealNearbyPairing",
    ]
    /// Operations a paired device may call.
    static let pairedOperations: Set<String> = [
        "getHealth",
        "listDevices",
        "startDevice",
        "stopDevice",
        "restartDevice",
        "takeOverDevice",
        // Single-agent exclusive control: inspect who controls a device and Take Over immediately.
        "getDeviceControl",
        "releaseDeviceControl",
        // Ends the Scenario that runs on a device it mirrors, as Take Over ends an agent's control.
        // Starting one, which brings a file, stays on the Mac.
        "cancelScenarioRun",
        // A physical device opens only when its user asks (Use) and closes on Stop Using; the
        // paired device is the same user's, so it may ask too. Forgetting and
        // deleting a device stay on the Mac.
        "useDevice",
        "releaseDevice",
        // "Turn On Wi-Fi Connection" of a physical device on its cable: the same click the Mac's own
        // canvas offers, by the same user from the paired device; it only turns on the device's own
        // wireless switch (Android wireless debugging, an iPhone's Wi-Fi switches) and adds a route.
        "useDeviceOverWifi",
        // Restart adb, offered beside that switch when it failed because the adb server has no Local
        // Network access: the same click the Mac's Info offers. Other programs that
        // use adb reconnect in about a second.
        "restartADBServer",
        // The rotation lock of a device in the user's hand, beside Rotate in the mirror's pills.
        "getDeviceRotationLock",
        "setDeviceRotationLock",
        "resolveDeviceFrame",
        "readDeviceFrameAsset",
        "getDeviceFold",
        "changeDeviceFold",
        // Read-only: the lit panel and its rotation of a device the client already mirrors; the
        // 3D mirror needs it between stream epochs.
        "getScreenInfo",
        // Content-addressed read of a model file the daemon itself resolved: the client never
        // names a file, the descriptor never carries an absolute path, chunks are bounded to
        // 4 MiB and the model to 64 MiB.
        "resolveDeviceModel",
        "readDeviceModelAsset",
        // The device's own certificate, for the key it authenticated with.
        "renewRemoteClientCertificate",
    ]
    /// WebSocket upgrades a paired device may open.
    static let pairedWebSocketPaths: Set<String> = ["/v0/observations", "/v0/screen-streams"]
    /// Topics of `/v0/observations` a paired device may subscribe to: the device list, and the
    /// fold and the rotation lock of a device it mirrors, the live forms of `listDevices`,
    /// `getDeviceFold` and `getDeviceRotationLock` above; and the shell art the Mac downloaded
    /// (profile names only), so a shell `resolveDeviceFrame` answered without is asked again when
    /// its art lands; and who else uses a device it mirrors (`deviceDrivers`: client kind, name and
    /// instance id, the same the Mac's own mirror shows); and the daemon-wide physical-device settings
    /// (`physicalDevicePreferences`, read only here: the change stays on the Mac), whose "turn on Wi-Fi
    /// when plugged" decides whether the Wi-Fi connection is offered; and the Scenario that runs on a
    /// device it mirrors (`scenarioRun`: its steps as written, secrets masked, never a path on the Mac),
    /// which holds the device while it runs. The mirror uses `screenReader` to block unsupported
    /// touches before drawing them. Cursor and speech stay private. Any other topic is unknown to a remote
    /// connection.
    static let pairedObservationTopics: Set<String> = [
        "devices", "fold", "rotationLock", "deviceArt", "deviceDrivers", "physicalDevicePreferences",
        "scenarioRun", "screenReader",
    ]

    func validate(
        origin: String?,
        operationID: String?,
        path: String?,
        caller: DaemonRemoteRequest.Caller?
    ) throws {
        guard origin == nil else { throw Self.forbidden("remote_origin_forbidden") }
        // Only requests the remote listener resolved reach here with a caller.
        guard let caller else { throw Self.forbidden("remote_caller_missing") }
        if let operationID {
            if Self.pairingOperations.contains(operationID) { return }
            guard caller.client != nil else { throw Self.unauthenticated() }
            guard Self.pairedOperations.contains(operationID) else {
                throw Self.forbidden("remote_operation_forbidden")
            }
            return
        }
        let route = path.map { String($0.split(separator: "?", maxSplits: 1).first ?? "") }
        guard caller.client != nil else { throw Self.unauthenticated() }
        guard let route, Self.pairedWebSocketPaths.contains(route) else {
            throw Self.forbidden("remote_operation_forbidden")
        }
    }

    private static func forbidden(_ reason: String) -> TrailError {
        TrailError(
            code: .forbidden,
            message: "The request is not allowed.",
            details: [.init(key: "reason", value: reason)]
        )
    }

    private static func unauthenticated() -> TrailError {
        TrailError(code: .unauthenticated, message: "A paired client certificate is required.")
    }
}
