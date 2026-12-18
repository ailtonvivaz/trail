import Foundation
import TrailAPITypes

// Network sharing: physical devices on the same Wi-Fi open the person's domains through this Mac's network
// and VPN. The same calls back the CLI, the MCP and the Desktop; changes arrive on the `networkSharing` topic.

public struct TrailNetworkSharingStatus: Codable, Hashable, Sendable {
    public enum Issue: String, Codable, Sendable {
        case noLocalNetwork = "no_local_network"
        case portUnavailable = "port_unavailable"
    }

    /// The person's choice; off by default.
    public let enabled: Bool
    /// Devices can connect now.
    public let listening: Bool
    /// Why they cannot while sharing is on.
    public let issue: Issue?
    public let port: Int
    /// This Mac's local network addresses the proxy listens on.
    public let addresses: [String]
    /// The hosts that go through this Mac: a host name (that host only) or a pattern where `*` is any characters.
    public let domains: [String]
    public let devices: [TrailNetworkSharingDevice]

    public init(
        enabled: Bool, listening: Bool, issue: Issue? = nil, port: Int, addresses: [String], domains: [String],
        devices: [TrailNetworkSharingDevice]
    ) {
        self.enabled = enabled
        self.listening = listening
        self.issue = issue
        self.port = port
        self.addresses = addresses
        self.domains = domains
        self.devices = devices
    }
}

public struct TrailNetworkSharingDevice: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case iphone, ipad, android, other
    }

    public let id: String
    /// Its name on the local network, or an Android device's model; nil until it says one. Untrusted text.
    public let name: String?
    public let kind: Kind
    public let ipAddress: String?
    public let addedAt: Date
    /// Nil until the device's Wi-Fi settings use its address.
    public let lastUsedAt: Date?
    public let inUse: Bool
    /// It was set up with an address this Mac no longer has: it must be added again.
    public let addressChanged: Bool

    public init(
        id: String, name: String?, kind: Kind, ipAddress: String? = nil, addedAt: Date, lastUsedAt: Date? = nil,
        inUse: Bool = false, addressChanged: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.ipAddress = ipAddress
        self.addedAt = addedAt
        self.lastUsedAt = lastUsedAt
        self.inUse = inUse
        self.addressChanged = addressChanged
    }
}

/// The link one device opens to be added. A bearer secret: whoever opens it first is added.
public struct TrailNetworkSharingInvitation: Codable, Hashable, Sendable {
    public let url: String
    public let expiresAt: Date

    public init(url: String, expiresAt: Date) {
        self.url = url
        self.expiresAt = expiresAt
    }
}

public enum TrailNetworkSharingChange: Hashable, Sendable {
    /// Turning on needs at least one domain.
    case enabled(Bool)
    case addDomain(String)
    /// Removing the last domain turns sharing off.
    case removeDomain(String)
    case removeDevice(id: String)
}

public extension TrailClient {
    func networkSharing() async throws -> TrailNetworkSharingStatus {
        try await withEnsuredHostWire { try await $0.networkSharing() }
    }

    /// Makes one change and returns the state after it.
    @discardableResult
    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        try await withEnsuredHostWire { try await $0.changeNetworkSharing(change) }
    }

    /// Works for one device, for 90 seconds. A QR code on screen asks for a new one every minute; the one
    /// before works until it expires.
    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        try await withEnsuredHostWire { try await $0.startNetworkSharingInvitation() }
    }

    /// Ends every invitation not used yet.
    func endNetworkSharingInvitations() async throws {
        try await withEnsuredHostWire { try await $0.endNetworkSharingInvitations() }
    }
}

extension TrailObservationTopic where Value == TrailNetworkSharingStatus {
    /// Network sharing's state: the snapshot on subscribe and every change, from any surface.
    public static var networkSharing: TrailObservationTopic<TrailNetworkSharingStatus> {
        TrailObservationTopic(name: "networkSharing", wire: Components.Schemas.NetworkSharingStatus.self) {
            NetworkSharingWireMapper.status($0)
        }
    }
}

enum NetworkSharingWireMapper {
    static func status(_ source: Components.Schemas.NetworkSharingStatus) -> TrailNetworkSharingStatus {
        .init(
            enabled: source.enabled, listening: source.listening,
            issue: source.issue.flatMap { .init(rawValue: $0.rawValue) },
            port: source.port, addresses: source.addresses, domains: source.domains,
            devices: source.devices.map {
                .init(
                    id: $0.id, name: $0.name, kind: .init(rawValue: $0.kind.rawValue) ?? .other,
                    ipAddress: $0.ipAddress, addedAt: $0.addedAt, lastUsedAt: $0.lastUsedAt, inUse: $0.inUse,
                    addressChanged: $0.addressChanged
                )
            }
        )
    }
}
