import Foundation

/// How a physical device is paired without a cable: the QR code the host shows, or
/// the code the device shows.
public enum PhysicalDevicePairingMethod: String, Codable, Hashable, Sendable, CaseIterable {
    case qr
    case code
}

/// Where one pairing attempt is. Terminal: `connected`, `pairedNotConnected`, `failed`,
/// `cancelled`, `expired`.
public enum PhysicalDevicePairingState: String, Codable, Hashable, Sendable, CaseIterable {
    case waitingForScan
    case discovering
    case pairing
    case paired
    case connecting
    case connected
    /// Paired, but the device announced no route: it needs the `IP address & port` its wireless
    /// debugging screen shows (`connectPhysicalDevice`).
    case pairedNotConnected
    case failed
    case cancelled
    case expired

    public var isTerminal: Bool {
        switch self {
        case .connected, .pairedNotConnected, .failed, .cancelled, .expired: true
        case .waitingForScan, .discovering, .pairing, .paired, .connecting: false
        }
    }
}

/// One pairing attempt, as the `devicePairings` topic and every reply show it. It never carries the
/// pairing code or the QR payload.
public struct PhysicalDevicePairing: Codable, Hashable, Sendable {
    public let id: String
    public let platform: DevicePlatform
    public let method: PhysicalDevicePairingMethod
    public let state: PhysicalDevicePairingState
    /// The device, from `paired` on.
    public let deviceID: String?
    /// Why the attempt failed or expired, and what the user does at `pairedNotConnected`. The
    /// `code` is stable (`pairing_rejected`, `adb_local_network_denied`, `pairing_expired`…).
    public let diagnostic: SafeDiagnostic?
    public let startedAt: Date
    /// When a waiting attempt gives up.
    public let expiresAt: Date

    public init(
        id: String,
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        state: PhysicalDevicePairingState,
        deviceID: String?,
        diagnostic: SafeDiagnostic?,
        startedAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.platform = platform
        self.method = method
        self.state = state
        self.deviceID = deviceID
        self.diagnostic = diagnostic
        self.startedAt = startedAt
        self.expiresAt = expiresAt
    }
}

/// An attempt and, while a QR pairing waits for the scan, the text of its QR code. The payload is a
/// secret that works once, for about two minutes, on the local network: draw it, never log or store
/// it. The type is deliberately not `Codable` and prints without it.
public struct PhysicalDevicePairingTicket: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let pairing: PhysicalDevicePairing
    public let qrPayload: String?
    public let metadata: ResponseMetadata

    public init(pairing: PhysicalDevicePairing, qrPayload: String?, metadata: ResponseMetadata) {
        self.pairing = pairing
        self.qrPayload = qrPayload
        self.metadata = metadata
    }

    public var description: String { "PhysicalDevicePairingTicket(pairing: \(pairing.id), state: \(pairing.state))" }
    public var debugDescription: String { description }
}

/// The attempts of the `devicePairings` topic: running ones and those that ended in the last
/// minute. No secrets.
public struct PhysicalDevicePairingList: Codable, Hashable, Sendable {
    public let pairings: [PhysicalDevicePairing]
    public let metadata: ResponseMetadata

    public init(pairings: [PhysicalDevicePairing], metadata: ResponseMetadata) {
        self.pairings = pairings
        self.metadata = metadata
    }
}

/// The answer to connecting, disconnecting or "Use over Wi‑Fi": the device whose route is up, when
/// it identified itself (absent for a disconnection).
public struct PhysicalDeviceConnectionResult: Codable, Hashable, Sendable {
    public let deviceID: String?
    public let metadata: ResponseMetadata

    public init(deviceID: String?, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.metadata = metadata
    }
}
