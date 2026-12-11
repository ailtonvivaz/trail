import Foundation
import TrailRemotePairing
#if canImport(Network)
import Network
#endif

/// One address the remote listener listens on, and who may connect to it.
struct RemoteListenAddress: Sendable, Hashable {
    let address: String
    /// Sources the listener accepts on this address; `nil` for a private address (any source).
    /// An address from a public range only takes peers of its own subnet.
    let allowedSources: TrailRemoteLocalNetwork.Subnet?

    init(address: String, allowedSources: TrailRemoteLocalNetwork.Subnet? = nil) {
        self.address = address
        self.allowedSources = allowedSources
    }

    func admits(source: String) -> Bool {
        guard let allowedSources else { return true }
        return allowedSources.contains(source)
    }
}

/// Where the remote listener listens: this computer's addresses on the local network
/// (`TrailRemoteLocalNetwork`), and nothing else. It never binds every interface (`0.0.0.0`): a
/// VPN tunnel or a personal hotspot's carrier side would otherwise reach the listener too.
enum RemoteListenAddresses {
    /// IPv4 addresses of the Mac's up Wi-Fi and Ethernet interfaces (`en*`, `bridge*`). A private
    /// address (RFC 1918) takes any source. An address from a public range (some offices and
    /// coworkings number their Wi-Fi that way) takes only peers on its own subnet, and only when
    /// that subnet is narrow (`TrailRemoteLocalNetwork.minimumPublicRangePrefix`). VPN tunnels
    /// (`utun`) and link-local addresses (`169.254.x.x`) are left out.
    static func current() -> [RemoteListenAddress] {
        resolve(TrailRemoteLocalNetwork.interfaceAddresses())
    }

    static func resolve(_ interfaces: [TrailRemoteLocalNetwork.InterfaceAddress]) -> [RemoteListenAddress] {
        var byAddress: [String: RemoteListenAddress] = [:]
        for entry in interfaces where entry.isLocalNetwork && byAddress[entry.address] == nil {
            byAddress[entry.address] = RemoteListenAddress(
                address: entry.address,
                allowedSources: entry.isPrivate ? nil : entry.subnet
            )
        }
        return byAddress.values.sorted { $0.address < $1.address }
    }

    static func isPrivate(_ address: String) -> Bool {
        TrailRemoteLocalNetwork.isPrivate(address)
    }

    /// Yields whenever the Mac's network changes (Wi-Fi joined or left, cable plugged, address
    /// changed), so the listener follows the addresses it may listen on.
    static func networkChanges() -> AsyncStream<Void> {
        #if canImport(Network)
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { _ in continuation.yield() }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "app.vivaz.trail.remote-listen-addresses"))
        }
        #else
        // Off the Mac the same signal the platform setup follows (rtnetlink on Linux): every link or
        // address change reads the addresses again.
        let changes = makePlatformSetupNetworkMonitor().reachability()
        return AsyncStream { continuation in
            let task = Task {
                for await _ in changes {
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        #endif
    }
}
