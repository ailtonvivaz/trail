import Foundation

/// How the user pairs a physical device that is not on a cable: scanning the QR code the host
/// shows, or typing the code the device shows.
public enum PhysicalDevicePairingMethod: String, Codable, Sendable, CaseIterable {
    case qr
    case code
}

/// Where one pairing attempt is. Terminal: `connected`, `pairedNotConnected`, `failed`,
/// `cancelled`, `expired`.
public enum PhysicalDevicePairingState: String, Codable, Sendable, CaseIterable {
    /// QR: the code is shown and the device has not read it yet.
    case waitingForScan
    /// Code, without an address: looking for the device's pairing service on the network.
    case discovering
    case pairing
    /// The device trusts this host. The device identity is known from here on.
    case paired
    /// Waiting for the device's wireless route to show up.
    case connecting
    case connected
    /// Paired, but the device did not announce a connection route: the user gives its
    /// `IP address & Port`, and the host connects to it.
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

/// A secret the user types or the host generates for one pairing (the 6-digit code of the device's
/// pairing screen, the QR password). It never prints, logs, encodes or compares: the adapter that
/// sends it reads it with `withValue`, once.
public struct PhysicalDevicePairingSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let value: String

    public init(_ value: String) {
        self.value = value
    }

    public func withValue<Result>(_ body: (String) throws -> Result) rethrows -> Result {
        try body(value)
    }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A request to pair a device. `code` belongs to `method == .code`; `address` is the device's
/// pairing `IP address & Port`, optional for a code (the host looks for the device otherwise) and
/// ignored by a QR.
public struct PhysicalDevicePairingRequest: Sendable {
    public let platform: DevicePlatform
    public let method: PhysicalDevicePairingMethod
    public let code: PhysicalDevicePairingSecret?
    public let address: String?

    public init(
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        code: PhysicalDevicePairingSecret? = nil,
        address: String? = nil
    ) {
        self.platform = platform
        self.method = method
        self.code = code
        self.address = address
    }
}

/// One pairing attempt. It carries no secret: not the code, not the QR payload.
public struct PhysicalDevicePairing: Codable, Sendable, Hashable {
    public let id: String
    public let platform: DevicePlatform
    public let method: PhysicalDevicePairingMethod
    public let state: PhysicalDevicePairingState
    /// The device, from `paired` on (the pairing answer names it).
    public let deviceID: DeviceID?
    /// Why the attempt failed or expired, and what to tell the user at `pairedNotConnected`.
    public let diagnostic: SafeDiagnostic?
    public let startedAt: Date
    /// When a waiting attempt gives up.
    public let expiresAt: Date

    public init(
        id: String,
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        state: PhysicalDevicePairingState,
        deviceID: DeviceID? = nil,
        diagnostic: SafeDiagnostic? = nil,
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

/// The attempt, with the QR payload for the client that started it while the device has not read
/// the code. The payload is a secret: only the caller of `startPairing` and the reads of that
/// attempt see it, never an observation, a log or a diagnostic.
public struct PhysicalDevicePairingTicket: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let pairing: PhysicalDevicePairing
    public let qrPayload: String?

    public init(pairing: PhysicalDevicePairing, qrPayload: String? = nil) {
        self.pairing = pairing
        self.qrPayload = qrPayload
    }

    public var description: String { "PhysicalDevicePairingTicket(pairing: \(pairing.id))" }
    public var debugDescription: String { description }
}

/// Stable `SafeDiagnostic.code` values of a failed pairing or wireless connection.
public enum PhysicalDevicePairingDiagnostic: String, Codable, Sendable, CaseIterable {
    case adbServerUnavailable = "adb_server_unavailable"
    case adbMDNSUnavailable = "adb_mdns_unavailable"
    /// The QR was not read, or no pairing service answers for the code.
    case pairingServiceNotFound = "pairing_service_not_found"
    /// More than one device offers pairing; the user gives the address.
    case pairingServiceAmbiguous = "pairing_service_ambiguous"
    /// The device refused: wrong or expired code.
    case pairingRejected = "pairing_rejected"
    case connectFailed = "connect_failed"
    /// The wait for the QR ended without a scan.
    case pairingExpired = "pairing_expired"
    case pairingCancelled = "pairing_cancelled"
    /// macOS answered "No route to host": Trail (and the adb server it started) has no Local Network
    /// permission, or the device is off this network. Allow Local Network for Trail in System
    /// Settings, then `adb kill-server` so Trail starts it again (Trail never stops it).
    case localNetworkDenied = "adb_local_network_denied"
    /// Paired, but the device announced no route: give `IP address & Port`.
    case connectionAddressNeeded = "wireless_connection_address_needed"
    /// The address is not `IPv4:port` or `[IPv6]:port`.
    case invalidAddress = "wireless_invalid_address"
    /// "Use over Wi‑Fi" asked the device to turn wireless debugging on and no route appeared in time.
    case wirelessRouteTimeout = "wireless_route_timeout"
    /// The device did not take the wireless debugging setting from the cable.
    case wirelessEnableFailed = "wireless_enable_failed"
    /// The device has no usable USB route to turn wireless debugging on through.
    case wirelessNeedsCable = "wireless_needs_cable"

    public func diagnostic(message: String, fields: [DiagnosticField] = []) -> SafeDiagnostic {
        SafeDiagnostic(code: rawValue, message: message, fields: fields)
    }
}

/// Platform capability of a Session adapter whose physical devices Trail can switch to Wi‑Fi from
/// their cable: "Use over Wi‑Fi" (`trail devices wifi`, `connect_device` operation `wifi_on_device`, the Desktop's offer).
/// Narrower than pairing on purpose: an iPhone has no pairing flow (it trusts the Mac once), only
/// switches the cable can turn on, so it adopts this alone.
///
/// Never called by the adapter itself: only an explicit request turns anything on (the plug policy
/// has its own switch, `WirelessOnPlugPolicy`).
public protocol PhysicalDeviceWirelessUsing: SessionAdapter {
    /// Turns the device's wireless connection on through its cable. Android waits for the device's
    /// wireless route before returning; an iPhone returns once the switches are on, and the route
    /// follows on the device catalog when the phone announces itself on the network. A device with
    /// no cable is `device_not_ready` (`wireless_needs_cable`).
    func useWirelessConnection(for deviceID: DeviceID) async throws
}

/// Platform capability of a Session adapter whose devices are paired and connected over the
/// network without a cable. Host-level (no Session): the platform's own bridge does the work, and
/// the result shows up in the adapter's device catalog as a new route of the device.
///
/// The pairing secret lives only in the adapter's memory while the attempt runs. Neither the
/// attempts it lists nor anything it logs carries it.
public protocol PhysicalDevicePairingAdapter: PhysicalDeviceWirelessUsing {
    /// Starts one attempt and returns at once; the state moves on `pairingChanges()`.
    func startPairing(_ request: PhysicalDevicePairingRequest) async throws -> PhysicalDevicePairingTicket

    /// Ends a waiting attempt (`cancelled`). A terminal attempt is returned as it is.
    func cancelPairing(id: String) async throws -> PhysicalDevicePairing

    /// One attempt, with its QR payload while it waits for the scan; nil once it left the list.
    func pairingTicket(id: String) async -> PhysicalDevicePairingTicket?

    /// Every attempt that is running or ended recently (terminal ones stay about a minute), without
    /// secrets.
    func pairings() async -> [PhysicalDevicePairing]

    /// Signals each time `pairings()` may have changed.
    func pairingChanges() -> AsyncStream<Void>

    /// Connects to a device that is already paired, by the address its wireless debugging screen
    /// shows. Returns the device when the platform names it.
    func connect(address: String) async throws -> DeviceID?

    /// Removes the wireless route at `address`. The device stays paired.
    func disconnect(address: String) async throws

    /// Removes every wireless route of the device; the device stays paired; a device without one is
    /// not an error.
    func disconnectWireless(for deviceID: DeviceID) async throws
}


/// Host-level evidence used by wireless Android tools and the connection inspector.
public protocol ADBLocalNetworkEvidenceProviding: Sendable {
    func isADBLocalNetworkBlocked() async -> Bool
    /// True when Local Network is blocked and the adb server was not started by this Trail, so
    /// `restartADBServer()` would help.
    func isADBServerRestartOffered() async -> Bool
    func adbLocalNetworkEvidenceChanges() -> AsyncStream<Void>
    /// Restarts the adb server from this daemon (`kill-server` + `start-server`) with the person's
    /// consent, so the new server takes this daemon's Local Network access.
    func restartADBServer() async throws
}
