import Foundation
import Synchronization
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

/// Where the remote listener listens: this Mac's addresses on the local network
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

    /// Observable snapshot of the Mac's active network path used to filter out redundant
    /// `NWPathMonitor` callbacks where nothing changed.
    struct PathSignature: Equatable, Sendable {
        let status: String
        let interfaces: [String]
        let gateways: [String]
        let supportsDNS: Bool
        let supportsIPv4: Bool
        let supportsIPv6: Bool
        let localAddresses: [RemoteListenAddress]
        let nameservers: [String]
    }

    /// True only when a subsequent path snapshot actually differs from the previous one.
    /// The initial snapshot is absorbed without emitting a change.
    static func shouldEmitChange(previous: PathSignature?, current: PathSignature) -> Bool {
        guard let previous else { return false }
        return previous != current
    }

    /// Yields whenever the Mac's network changes (Wi-Fi joined or left, cable plugged, address,
    /// gateway or DNS changed), so listeners follow active addresses and drop stale relays.
    static func networkChanges() -> AsyncStream<Void> {
        #if canImport(Network)
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            let lastSignature = Mutex<PathSignature?>(nil)
            monitor.pathUpdateHandler = { path in
                let signature = PathSignature(
                    status: String(describing: path.status),
                    interfaces: Set(path.availableInterfaces.map { "\($0.name):\($0.type)" }).sorted(),
                    gateways: Set(path.gateways.map { String(describing: $0) }).sorted(),
                    supportsDNS: path.supportsDNS,
                    supportsIPv4: path.supportsIPv4,
                    supportsIPv6: path.supportsIPv6,
                    localAddresses: current(),
                    nameservers: NetworkDirectDNS.systemNameservers().map(\.host)
                )
                let changed = lastSignature.withLock { previous in
                    let emit = shouldEmitChange(previous: previous, current: signature)
                    previous = signature
                    return emit
                }
                if changed { continuation.yield() }
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "app.vivaz.trail.remote-listen-addresses"))
        }
        #else
        AsyncStream { $0.finish() }
        #endif
    }
}
