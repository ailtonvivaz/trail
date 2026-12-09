import Foundation
import TrailRuntime

/// Pairing and connecting over Wi‑Fi without a cable. The work is `AndroidWirelessPairing`'s; the
/// adapter only answers the Runtime's contract with it.
extension AndroidDeviceAdapter: PhysicalDevicePairingAdapter {
    public func startPairing(_ request: PhysicalDevicePairingRequest) async throws -> PhysicalDevicePairingTicket {
        await localNetworkRecovery?.settled()
        return try await wireless.start(request)
    }

    public func cancelPairing(id: String) async throws -> PhysicalDevicePairing {
        try await wireless.cancel(id: id)
    }

    public func pairingTicket(id: String) async -> PhysicalDevicePairingTicket? {
        await wireless.ticket(id: id)
    }

    public func pairings() async -> [PhysicalDevicePairing] {
        await wireless.pairings()
    }

    /// A signal at once (a reader subscribes before it reads) and after every change.
    public func pairingChanges() -> AsyncStream<Void> {
        let wireless = wireless
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relay = Task {
            for await _ in await wireless.changes() { continuation.yield() }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in relay.cancel() }
        return stream
    }

    public func connect(address: String) async throws -> DeviceID? {
        await localNetworkRecovery?.settled()
        return try await wireless.connect(address: address)
    }

    public func disconnect(address: String) async throws {
        try await wireless.disconnect(address: address)
    }

    public func disconnectWireless(for deviceID: DeviceID) async throws {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        try await wireless.disconnectWireless(for: deviceID)
    }

    public func useWirelessConnection(for deviceID: DeviceID) async throws {
        guard deviceID.namespace == namespace else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The physical device was not found.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        await localNetworkRecovery?.settled()
        try await wireless.useWireless(for: deviceID)
    }
}


extension AndroidDeviceAdapter: ADBLocalNetworkEvidenceProviding {
    public func isADBLocalNetworkBlocked() async -> Bool {
        if case .denied = await wireless.localNetworkEvidence() { return true }
        return false
    }

    public func isADBServerRestartOffered() async -> Bool {
        await localNetworkRecovery?.isRestartOffered() ?? false
    }

    public func adbLocalNetworkEvidenceChanges() -> AsyncStream<Void> {
        pairingChanges()
    }

    /// With the person's consent: `kill-server` + `start-server` from this daemon, then the old
    /// server's denial is forgotten.
    public func restartADBServer() async throws {
        guard let localNetworkRecovery else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Trail has no Android SDK adb to restart the adb server with."
            )
        }
        try await localNetworkRecovery.restartNow()
    }
}
