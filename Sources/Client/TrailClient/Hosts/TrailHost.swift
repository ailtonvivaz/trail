import Foundation

/// A place where a Trail daemon runs and a `TrailClient` can reach it: this Mac's own daemon, or
/// the daemon of another Mac through its remote listener. A host is a transport and an
/// identity, never a platform: "client only" is just a process that has no `.local` host.
public struct TrailHost: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        /// The daemon on this machine, found or started through the registry.
        case local
        #if canImport(Security)
        /// Another Mac's daemon: its remote listener, pinned to its own authority, with this
        /// device's paired identity.
        case remote(TrailRemoteEndpoint)
        #endif
    }

    /// Stable across launches. A paired host uses the daemon's own identity; the local one is
    /// always `TrailHost.localID`, since there is exactly one per process.
    public let id: String
    /// What the person calls it. Text for the UI comes from the caller: this layer has none.
    public let name: String
    public let kind: Kind

    public static let localID = "local"

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }

    public static func local(name: String) -> TrailHost {
        TrailHost(id: localID, name: name, kind: .local)
    }

    #if canImport(Security)
    public static func remote(id: String, name: String, endpoint: TrailRemoteEndpoint) -> TrailHost {
        TrailHost(id: id, name: name, kind: .remote(endpoint))
    }

    /// Bonjour's ID and 16-character fingerprint prefix select a candidate for the pinned TLS
    /// connection. Anyone on the network can copy these values from an announcement.
    public func matchesBonjour(id: String, fingerprintPrefix: String?) -> Bool {
        guard self.id == id, case let .remote(endpoint) = kind,
              let fingerprintPrefix, fingerprintPrefix.utf8.count == 16
        else { return false }
        return endpoint.authorityFingerprint.hasPrefix(fingerprintPrefix.lowercased())
    }
    #endif

    public var isLocal: Bool {
        if case .local = kind { return true }
        return false
    }

    /// Whether `other` reaches the same daemon the same way (address, port, pinned authority),
    /// whatever identity it presents. A change here means a connection has to be made again.
    public func reachesSameDaemon(as other: TrailHost) -> Bool {
        guard id == other.id else { return false }
        switch (kind, other.kind) {
        case (.local, .local):
            return true
        #if canImport(Security)
        case let (.remote(a), .remote(b)):
            return a.host == b.host && a.port == b.port && a.authorityFingerprint == b.authorityFingerprint
        case (.local, .remote), (.remote, .local):
            return false
        #endif
        }
    }
}
