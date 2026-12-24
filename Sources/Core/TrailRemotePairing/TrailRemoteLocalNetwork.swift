import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which IPv4 addresses count as "the local network" for remote access, shared by the Mac's
/// listener and the device's pairing link so both sides draw the same line.
///
/// A private address (RFC 1918) is local wherever it is. Some networks hand out addresses from a
/// public range inside the building (a coworking Wi-Fi on `20.0.6.0/24`, say). Those count only
/// on-link: the other end must be in the subnet of one of this machine's Wi-Fi or Ethernet
/// interfaces. Someone elsewhere on the internet is never on-link, and cannot pose as one either:
/// a TCP handshake needs the replies, and those go to the real address inside the network.
public enum TrailRemoteLocalNetwork {
    /// An IPv4 subnet: `address/prefixLength`.
    public struct Subnet: Sendable, Hashable, CustomStringConvertible {
        public let network: UInt32
        public let prefixLength: Int

        public init?(address: String, netmask: String) {
            guard let address = TrailRemoteLocalNetwork.ipv4(address),
                  let mask = TrailRemoteLocalNetwork.ipv4(netmask)
            else { return nil }
            // A netmask is ones then zeros; anything else is not a subnet.
            let length = mask.nonzeroBitCount
            guard length > 0, mask == UInt32.max << (32 - length) else { return nil }
            network = address & mask
            prefixLength = length
        }

        public func contains(_ address: String) -> Bool {
            guard let value = TrailRemoteLocalNetwork.ipv4(address) else { return false }
            return value & (UInt32.max << (32 - prefixLength)) == network
        }

        public var description: String {
            let octets = [24, 16, 8, 0].map { String((network >> UInt32($0)) & 0xFF) }
            return "\(octets.joined(separator: "."))/\(prefixLength)"
        }
    }

    /// One IPv4 address of a Wi-Fi or Ethernet interface of this machine.
    public struct InterfaceAddress: Sendable, Hashable {
        public let interface: String
        public let address: String
        public let subnet: Subnet

        public init(interface: String, address: String, subnet: Subnet) {
            self.interface = interface
            self.address = address
            self.subnet = subnet
        }

        /// RFC 1918: reachable from anywhere in its private network, not only on-link.
        public var isPrivate: Bool { TrailRemoteLocalNetwork.isPrivate(address) }

        /// Whether this address counts as the local network: private, or from a public range on a
        /// subnet no wider than `minimumPublicRangePrefix`.
        public var isLocalNetwork: Bool { isPrivate || subnet.prefixLength >= minimumPublicRangePrefix }
    }

    /// The widest subnet an address from a public range may have and still count as the local
    /// network: `/20`, 4096 addresses. A wider one (an ISP handing out a `/8` or `/16`, a typo in
    /// a router) is too wide to trust the netmask as "this building", so it does not count.
    public static let minimumPublicRangePrefix = 20

    /// Whether `address` is a dotted IPv4 address in a private range (RFC 1918): `10.0.0.0/8`,
    /// `172.16.0.0/12` or `192.168.0.0/16`.
    public static func isPrivate(_ address: String) -> Bool {
        guard let value = ipv4(address) else { return false }
        switch value >> 24 {
        case 10: return true
        case 172: return (16 ... 31).contains((value >> 16) & 0xFF)
        case 192: return (value >> 16) & 0xFF == 168
        default: return false
        }
    }

    /// Whether `address` may serve as a remote access address on its interface: a usable unicast
    /// IPv4, not loopback, link-local (`169.254.x.x`), unspecified, multicast or broadcast.
    public static func isEligible(_ address: String) -> Bool {
        guard let value = ipv4(address) else { return false }
        let first = value >> 24
        if first == 0 || first == 127 || first >= 224 { return false }
        if value >> 16 == 0xA9FE { return false } // 169.254.0.0/16
        return true
    }

    /// Up, non-loopback IPv4 addresses of this machine's Wi-Fi and Ethernet interfaces (`en*`,
    /// `bridge*`) that are eligible (`isEligible`). VPN tunnels (`utun`), cellular (`pdp_ip`) and
    /// the like are left out.
    public static func interfaceAddresses() -> [InterfaceAddress] {
        #if canImport(Darwin)
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var found: Set<InterfaceAddress> = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let netmask = entry.ifa_netmask,
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            guard let text = numericHost(address), isEligible(text),
                  let mask = numericHost(netmask),
                  let subnet = Subnet(address: text, netmask: mask)
            else { continue }
            found.insert(InterfaceAddress(interface: name, address: text, subnet: subnet))
        }
        return found.sorted { $0.address < $1.address }
        #else
        return []
        #endif
    }

    /// Whether `host` (a dotted IPv4) is on the local network as seen from this machine: private,
    /// or inside the subnet of one of `interfaces`.
    public static func isLocal(_ host: String, interfaces: [InterfaceAddress] = interfaceAddresses()) -> Bool {
        guard isEligible(host) else { return false }
        if isPrivate(host) { return true }
        return interfaces.contains { $0.isLocalNetwork && $0.subnet.contains(host) }
    }

    static func ipv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), let octet = UInt8(part) else { return nil }
            value = value << 8 | UInt32(octet)
        }
        return value
    }

    #if canImport(Darwin)
    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(address.pointee.sa_len == 0 ? UInt8(MemoryLayout<sockaddr_in>.size) : address.pointee.sa_len)
        guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
    #endif
}
