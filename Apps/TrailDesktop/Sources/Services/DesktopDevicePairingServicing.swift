import Foundation
import TrailAppUI
import TrailClient

protocol DesktopDevicePairingServicing: WifiConnectionServicing {
    func startDevicePairing(
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket
    func devicePairing(id: String) async throws -> PhysicalDevicePairingTicket
    func cancelDevicePairing(id: String) async throws
    func connectDevice(address: String) async throws -> String?
    func observeADBLocalNetwork() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error>
    /// True when Local Network is blocked and the adb server is not this Trail's (restart would help).
    func observeADBServerRestartOffered() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error>
    /// Restarts the adb server from the daemon; the person's click is the consent.
    func restartADBServer() async throws
    func prepareDevice(deviceID: String) async throws
    /// "Use over Wi-Fi" for a physical device on its cable (Android or iPhone); the person's click is
    /// the consent. The device's new route arrives on the devices topic.
    func useDeviceOverWifi(deviceID: String) async throws
    /// The daemon sends a snapshot followed by changes. Values contain no pairing secrets.
    func observeDevicePairings() async -> AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error>
}

extension DesktopDevicePairingServicing {
    private var pairingUnavailable: TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "Wireless device pairing is unavailable.")
    }

    func startDevicePairing(
        method _: PhysicalDevicePairingMethod,
        code _: String?,
        address _: String?
    ) async throws -> PhysicalDevicePairingTicket {
        throw pairingUnavailable
    }

    func devicePairing(id _: String) async throws -> PhysicalDevicePairingTicket {
        throw pairingUnavailable
    }

    func cancelDevicePairing(id _: String) async throws {
        throw pairingUnavailable
    }

    func connectDevice(address _: String) async throws -> String? {
        throw pairingUnavailable
    }

    func prepareDevice(deviceID _: String) async throws {
        throw TrailClientError(code: .capabilityUnavailable, message: "Device preparation is unavailable.")
    }

    func useDeviceOverWifi(deviceID _: String) async throws {
        throw pairingUnavailable
    }

    func observeADBLocalNetwork() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: pairingUnavailable) }
    }

    func observeADBServerRestartOffered() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: pairingUnavailable) }
    }

    func restartADBServer() async throws {
        throw pairingUnavailable
    }

    func observeDevicePairings() async -> AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: pairingUnavailable) }
    }
}

extension TrailDesktopService: DesktopDevicePairingServicing {
    func startDevicePairing(
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket {
        try await client.startPhysicalDevicePairing(method: method, code: code, address: address)
    }

    func devicePairing(id: String) async throws -> PhysicalDevicePairingTicket {
        try await client.physicalDevicePairing(id: id)
    }

    func cancelDevicePairing(id: String) async throws {
        _ = try await client.cancelPhysicalDevicePairing(id: id)
    }

    func connectDevice(address: String) async throws -> String? {
        try await client.connectPhysicalDevice(address: address).deviceID
    }

    func prepareDevice(deviceID: String) async throws {
        _ = try await client.prepareDevice(deviceID: deviceID, confirm: true)
    }

    func useDeviceOverWifi(deviceID: String) async throws {
        _ = try await client.useDeviceOverWifi(deviceID: deviceID)
    }

    func observeADBLocalNetwork() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<Bool>.adbLocalNetworkBlocked),
            topic: "adbLocalNetworkBlocked"
        ) { $0 }
    }

    func observeADBServerRestartOffered() async -> AsyncThrowingStream<DesktopObserved<Bool>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<Bool>.adbServerRestartOffered),
            topic: "adbServerRestartOffered"
        ) { $0 }
    }

    func restartADBServer() async throws {
        // The click on "Restart adb" is the person's consent: no dialog, the call carries it.
        try await DeviceEffectConfirmation.run(confirmed: true) {
            try await client.restartADBServer()
        }
    }

    func observeDevicePairings() async -> AsyncThrowingStream<DesktopObserved<[PhysicalDevicePairing]>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<PhysicalDevicePairingList>.devicePairings),
            topic: "devicePairings"
        ) { $0.pairings }
    }
}
