import Foundation

/// Where a `HostConnection` stands. Observed, never polled: every change is yielded by
/// `HostConnection.states()`.
public enum HostConnectionState: Sendable, Hashable {
    /// Reaching the daemon (for the local host, that includes starting it).
    case connecting
    /// The daemon answered and the live connection is up; `protocolVersion` is the version both
    /// sides speak.
    case connected(protocolVersion: TrailProtocolVersion)
    /// The daemon answered but speaks another protocol than this client. Stays until
    /// `reconnect()`: retrying does not change what the daemon speaks.
    case incompatible(daemon: TrailProtocolVersion?)
    /// The daemon cannot be reached (host asleep, network gone, daemon restarting). Retries by
    /// itself with backoff and, once the transport recovers, returns to `connected`.
    case unreachable(TrailClientError)
    /// The daemon no longer accepts this client's identity (the Mac forgot the device). Terminal:
    /// only a new pairing helps, so nothing retries.
    case revoked

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    /// A protocol mismatch also stops automatic retries, but leaves the pairing intact.
    public var requiresNewPairing: Bool { self == .revoked }

    /// No further automatic attempt will change this state.
    public var isTerminal: Bool {
        switch self {
        case .incompatible, .revoked: true
        case .connecting, .connected, .unreachable: false
        }
    }
}
