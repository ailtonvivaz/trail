import Foundation
import Network
import Synchronization

/// What the system says about this process's Local Network permission.
public enum IOSLocalNetworkPathVerdict: Sendable, Equatable {
    /// macOS refuses this process the local network (`unsatisfiedReason == .localNetworkDenied`).
    case denied
    /// The local network is usable.
    case allowed
}

/// Watches the Local Network permission through the system's own path updates, so a denial is known the moment it
/// happens and a grant is known the moment it is given (no poll, no timer). The denial belongs to the process, not
/// to a phone: one watch answers for all of them, even before any phone was found.
public protocol IOSLocalNetworkPathWatching: Sendable {
    /// Verdicts, each one only when it differs from the previous. Ending the consumption of the stream (cancelling
    /// the task that reads it) closes the underlying connection.
    func watch() -> AsyncStream<IOSLocalNetworkPathVerdict>
}

/// A UDP `NWConnection` to the Bonjour multicast group (`224.0.0.251:5353`), an address that is always on the local
/// network, so no phone address is needed (a daemon that starts denied has none). Nothing is sent; only its
/// `pathUpdateHandler` matters.
///
/// Measured: with the permission denied the path is `unsatisfied`
/// with `unsatisfiedReason == .localNetworkDenied` at once; turned back on in System Settings while the connection
/// lives, `pathUpdateHandler` reports `satisfied` in the same millisecond. (A phone's lockdown port behaves the same,
/// and BSD `connect` gives `EHOSTUNREACH (65)` at once while denied.)
public struct IOSNWLocalNetworkPathWatch: IOSLocalNetworkPathWatching {
    /// mDNS: always a local-network destination.
    static let multicastGroup = "224.0.0.251"
    static let multicastPort: UInt16 = 5353

    public init() {}

    public func watch() -> AsyncStream<IOSLocalNetworkPathVerdict> {
        AsyncStream(bufferingPolicy: .bufferingNewest(4)) { continuation in
            guard let port = NWEndpoint.Port(rawValue: Self.multicastPort) else {
                continuation.finish()
                return
            }
            let connection = NWConnection(host: NWEndpoint.Host(Self.multicastGroup), port: port, using: .udp)
            let last = LastVerdict()
            connection.pathUpdateHandler = { path in
                let verdict: IOSLocalNetworkPathVerdict
                if path.unsatisfiedReason == .localNetworkDenied {
                    verdict = .denied
                } else if path.status == .satisfied {
                    verdict = .allowed
                } else {
                    return
                }
                let changed = last.value.withLock { previous -> Bool in
                    guard previous != verdict else { return false }
                    previous = verdict
                    return true
                }
                if changed { continuation.yield(verdict) }
            }
            continuation.onTermination = { _ in connection.cancel() }
            connection.start(queue: DispatchQueue(label: "trail.ios.local-network-path"))
        }
    }
}

/// The last verdict published, shared with the path handler (a `Mutex` cannot be captured by an escaping closure).
private final class LastVerdict: Sendable {
    let value = Mutex<IOSLocalNetworkPathVerdict?>(nil)
}
