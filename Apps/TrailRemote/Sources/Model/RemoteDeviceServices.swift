import Foundation
import TrailAppUI
import TrailClient
import TrailMirror

/// What the shared device controllers (`TrailAppUI/State`) need, answered by one paired Mac's
/// daemon: the same calls and topics Trail Desktop's service makes, so both apps read the rotation
/// lock, the shell and who uses the device the same way.
///
/// The controllers know a device by its id in this app (`HostedDeviceID.stringValue`, unique
/// across Macs, which also keys the shells kept on this iPhone or iPad); the Mac knows it by its
/// own id, so each call maps it back.
struct RemoteDeviceService: RotationLockServicing, DeviceFrameServicing, DevicePresenceServicing, WifiConnectionServicing {
    let client: TrailClient

    private static func macDeviceID(_ id: String) -> String {
        HostedDeviceID(stringValue: id)?.deviceID ?? id
    }

    func setRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockState {
        try await client.setDeviceRotationLock(deviceID: Self.macDeviceID(deviceID), automatic: automatic).state
    }

    func observeRotationLock(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        AppObservation.rotationLock(client, deviceID: Self.macDeviceID(deviceID))
    }

    func resolveDeviceFrame(deviceID: String) async throws -> MirrorDeviceFrame {
        MirrorDeviceFrame(try await client.resolveDeviceFrame(deviceID: Self.macDeviceID(deviceID)))
    }

    func observeDeviceArt() async -> AsyncThrowingStream<AppObserved<DeviceArtState>, any Error> {
        AppObservation.deviceArt(client)
    }

    func observeMirrorReader(deviceID: String) async -> AsyncThrowingStream<AppObserved<Bool?>, any Error> {
        AppObservation.mirrorReader(client, deviceID: Self.macDeviceID(deviceID))
    }

    func observeDeviceDrivers(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        AppObservation.deviceDrivers(client, deviceID: Self.macDeviceID(deviceID))
    }

    var presenceInstanceID: String { client.clientInstanceID }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        try await client.releaseDeviceControl(deviceID: Self.macDeviceID(deviceID))
    }

    func observeScenarioRun(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        AppObservation.scenarioRun(client, deviceID: Self.macDeviceID(deviceID))
    }

    func cancelScenarioRun(deviceID: String) async throws {
        _ = try await client.cancelScenarioRun(.device(Self.macDeviceID(deviceID)))
    }

    func useDeviceOverWifi(deviceID: String) async throws {
        _ = try await client.useDeviceOverWifi(deviceID: Self.macDeviceID(deviceID))
    }

    func restartADBServer() async throws {
        try await client.restartADBServer()
    }
}

/// "Turn On Wi-Fi Connection" with no Mac to ask (the DEBUG sample data): it succeeds at once, and
/// `turnedOn` lets the sample device say its Wi-Fi connection is on.
struct SampleWifiConnectionService: WifiConnectionServicing {
    let turnedOn: @Sendable (String) async -> Void

    func useDeviceOverWifi(deviceID: String) async throws {
        await turnedOn(deviceID)
    }

    func restartADBServer() async throws {}
}

/// The controllers' services with no Mac to ask (the DEBUG sample data): the rotation lock the
/// scenario gives is read once and changed in memory, no shell is resolved (the sample shells
/// come from `-TrailRemoteSampleFrames` through the frame library), nobody else uses the device.
struct LocalDeviceService: RotationLockServicing, DeviceFrameServicing, DevicePresenceServicing {
    /// nil: the device has no rotation setting (a simulator, an emulator, an iPhone).
    let rotationLock: DeviceRotationLockState?
    /// The Scenario that runs on the device, one state after the other.
    var scenarioRuns: [TrailScenarioRunResult] = []

    func observeScenarioRun(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        AsyncThrowingStream { continuation in
            for run in scenarioRuns { continuation.yield(.value(run)) }
            // Open, as a Mac's topic is: the last state stays on screen.
        }
    }

    func setRotationLock(deviceID _: String, automatic: Bool) async throws -> DeviceRotationLockState {
        DeviceRotationLockState(automatic: automatic, changedByTrail: false, lockedTurns: automatic ? nil : 0)
    }

    func observeRotationLock(
        deviceID _: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        let reading: Result<DeviceRotationLockState, any Error> = if let rotationLock {
            .success(rotationLock)
        } else {
            .failure(TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable."))
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.value(reading))
            continuation.finish()
        }
    }

    func resolveDeviceFrame(deviceID _: String) async throws -> MirrorDeviceFrame {
        throw TrailClientError(code: .capabilityUnavailable, message: "Sample data has no Mac to resolve a shell.")
    }
}

/// The phone's device model read as the shared cable events read a device, so the rules of a
/// cable event (`DeviceCableEvent`) live once for both apps.
struct RemoteCableDevice: CableTrackedDevice {
    let device: RemoteDevice

    init(_ device: RemoteDevice) {
        self.device = device
    }

    var id: String { device.id.stringValue }
    var isPhysicalDevice: Bool { device.isPhysical }
    var hasUSBRoute: Bool { device.physical?.transports.contains(.usb) ?? false }
    var hasNetworkRoute: Bool { device.physical?.transports.contains(.network) ?? false }
}

/// The phone's device model read as the shared Wi-Fi connection offer reads a device.
struct RemoteWifiDevice: WifiConnectionDevice {
    let device: RemoteDevice

    init(_ device: RemoteDevice) {
        self.device = device
    }

    var id: String { device.id.stringValue }
    var isPhysicalDevice: Bool { device.isPhysical }
    var hasUSBRoute: Bool { device.physical?.transports.contains(.usb) ?? false }
    var hasNetworkRoute: Bool { device.physical?.transports.contains(.network) ?? false }
    var wirelessSetUp: Bool? { device.physical?.wirelessSetUp }
    var isHeldByOtherTrail: Bool { device.heldByOtherTrail != nil }
    var isUsageFree: Bool { (device.physical?.usage ?? .free) == .free }
}
