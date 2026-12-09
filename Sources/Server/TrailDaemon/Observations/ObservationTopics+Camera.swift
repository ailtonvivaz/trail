import Foundation
import TrailLogging
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    static let cameraTopicName = "camera"

    private static var cameraLogger: TrailLogger { TrailLogger(.daemon, "observations") }

    /// `camera` (device, state): the Camera health route's payload (`CameraRuntimeHealthResponse`)
    /// as a reading, pushed by the daemon's own Camera controller each time a lifecycle operation
    /// (set source, swap, clear, restart, release, confirm, a health read, a cleanup or a device
    /// restart) leaves the device's Camera in a new state. Never read on a timer: a read takes the
    /// device's Camera lifecycle slot, so a poll would turn the person's changes into
    /// `claimConflict`. Each new observation starts with one fresh health read (never the state
    /// held from before, which may be stale) that waits for, and is waited for by, lifecycle
    /// requests. A device that stops or boots again outside an operation turns a live state into
    /// failed and unhealthy (`DaemonCameraController.devicesObserved`).
    ///
    /// A producer that stops on its own between operations on a running device (a Mac camera
    /// unplugged, a decoder failure) is not pushed: no provider signals it yet (iOS producers only
    /// answer `health()` when read; Android has no host producer); the next operation, health read
    /// or new observation reports it. Params: none.
    static func camera(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: cameraTopicName,
            topicClass: .state,
            scope: .device,
        ) { key, _ in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The camera topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            try Self.refuseParameters(key)
            let owner = try SessionOwnerRequest(
                clientKind: .daemon,
                clientInstanceID: Self.observerClientInstanceID,
                operation: "tools.camera.observe",
                correlationID: "observation-tools.camera.observe"
            )
            return StateObservationFeed<ObservationReading<Components.Schemas.CameraRuntimeHealthResponse>> {
                Self.relay(bufferingNewest: true) { continuation in
                    let states = application.cameraStates
                    // Subscribed before the first read: a change published during it is not lost.
                    // The board replays the state it holds first; that one may be stale (a producer
                    // that died since), so every new observation reads the device again instead.
                    let changes = states.changes(for: deviceID)
                    let held = states.latest(for: deviceID)
                    let first = await Self.firstCameraReading(
                        application: application,
                        deviceID: deviceID,
                        owner: owner
                    )
                    try Task.checkCancellation()
                    var last: ObservationReading<Components.Schemas.CameraRuntimeHealthResponse>? = first
                    continuation.yield(first)
                    // A read that failed published nothing: the held state replayed next is the
                    // stale one it was meant to replace, so it is skipped once.
                    var skipHeldReplay = false
                    if case .unavailable = first, held != nil { skipHeldReplay = true }
                    for await state in changes {
                        try Task.checkCancellation()
                        if skipHeldReplay {
                            skipHeldReplay = false
                            if state == held { continue }
                        }
                        let reading = ObservationReading.available(try Self.cameraValue(state))
                        guard reading != last else { continue }
                        last = reading
                        continuation.yield(reading)
                    }
                    try Task.checkCancellation()
                }
            }
        }
    }

    /// The first reading of a new observation: the observer's one fresh health read, or why it
    /// could not read (no Camera on the device, device off). That unavailable reading stays until
    /// the next lifecycle operation publishes a state.
    private static func firstCameraReading(
        application: DaemonApplication,
        deviceID: DeviceID,
        owner: SessionOwnerRequest
    ) async -> ObservationReading<Components.Schemas.CameraRuntimeHealthResponse> {
        do {
            let state = try await application.observedCameraState(deviceID: deviceID, owner: owner)
            return .available(try cameraValue(state))
        } catch {
            let failure = observationPublicError(error)
            cameraLogger.debug(
                "Camera topic first reading unavailable",
                [
                    "device.id": .id(deviceID.rawValue),
                    "error.code": .public(failure.code),
                    "error.type": .type(of: error),
                ]
            )
            return .unavailable(DaemonWireMapper.errorModel(failure, correlationID: "observation"))
        }
    }

    private static func cameraValue(
        _ state: DaemonCameraState
    ) throws -> Components.Schemas.CameraRuntimeHealthResponse {
        try DaemonWireMapper.cameraState(
            state,
            correlationID: "observation",
            protocolVersion: .current
        )
    }

    /// A topic without parameters refuses any: an unknown one would only split the shared
    /// observation.
    static func refuseParameters(_ key: ObservationKey) throws {
        guard let unknown = key.parameters.keys.sorted().first else { return }
        throw TrailError(
            code: .invalidArgument,
            message: "The \(key.topic) topic does not take parameters.",
            details: [.init(key: "field", value: "params.\(unknown)")]
        )
    }
}
