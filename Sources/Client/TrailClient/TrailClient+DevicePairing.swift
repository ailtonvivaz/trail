import Foundation

/// What restarting the adb server does to the programs that share it; CLI and MCP show the same
/// words before asking the person.
public enum ADBServerRestartNotice {
    public static let warning =
        "Restarting the adb server disconnects other programs that use adb for about a second; they reconnect by themselves."
}

/// Pairing and connecting a physical device over the network, without a cable.
/// Host-level: none of these takes a Session or a device lease. Follow an attempt live with
/// `TrailObservationTopic.devicePairings`.
public extension TrailClient {
    /// Starts pairing. `method: .qr` returns the text of a QR code to draw (`qrPayload`, a secret:
    /// never log or store it); `method: .code` takes the code the device shows, and its pairing
    /// `address` when known (without it the host looks for the device). The code is write-only:
    /// nothing the daemon sends back contains it.
    func startPhysicalDevicePairing(
        platform: DevicePlatform = .android,
        method: PhysicalDevicePairingMethod,
        code: String? = nil,
        address: String? = nil
    ) async throws -> PhysicalDevicePairingTicket {
        try await withEnsuredHostWire { wire in
            try await wire.startPhysicalDevicePairing(
                platform: platform,
                method: method,
                code: code,
                address: address
            )
        }
    }

    /// One attempt; the QR payload is still there while it waits for the scan (the Desktop reads it
    /// after a deep link from the MCP). An attempt that ended a minute ago is gone.
    func physicalDevicePairing(id: String) async throws -> PhysicalDevicePairingTicket {
        try await withEnsuredHostWire { wire in
            try await wire.physicalDevicePairing(id: id)
        }
    }

    /// Cancels an attempt that is still waiting; a finished one is returned as it is.
    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing {
        try await withEnsuredHostWire { wire in
            try await wire.cancelPhysicalDevicePairing(id: id)
        }
    }

    /// Connects a device that is already paired, at the `IPv4:port` or `[IPv6]:port` its wireless
    /// debugging screen shows. macOS refusing the connection fails with the detail
    /// `diagnostic=adb_local_network_denied`.
    func connectPhysicalDevice(
        platform: DevicePlatform = .android,
        address: String
    ) async throws -> PhysicalDeviceConnectionResult {
        try await withEnsuredHostWire { wire in
            try await wire.connectPhysicalDevice(
                platform: platform,
                address: address
            )
        }
    }

    /// Removes the wireless route at `address`; the device stays paired.
    func disconnectPhysicalDevice(
        platform: DevicePlatform = .android,
        address: String
    ) async throws -> PhysicalDeviceConnectionResult {
        try await withEnsuredHostWire { wire in
            try await wire.disconnectPhysicalDevice(
                platform: platform,
                address: address
            )
        }
    }

    /// Removes every wireless route of the device (given by ID, short reference or exact name); the
    /// device stays paired and a USB route stays. A device without a wireless route is not an error.
    func disconnectDeviceWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        try validateOperationIdentity(deviceID: deviceID)
        return try await withEnsuredHostWire { wire in
            try await wire.disconnectDeviceWifi(deviceID: deviceID)
        }
    }

}
