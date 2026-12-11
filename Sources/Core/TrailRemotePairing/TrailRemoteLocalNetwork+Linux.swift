#if canImport(Glibc)
    import Foundation
    import Glibc

    extension TrailRemoteLocalNetwork {
        /// Up, non-loopback IPv4 addresses of this machine's Wi-Fi and Ethernet interfaces that are
        /// eligible (`isEligible`), by Linux's interface names: Ethernet `en*`/`eth*` (predictable and
        /// classic names), Wi-Fi `wl*`/`wlan*`. Container bridges (`docker*`, `br-*`, `virbr*`),
        /// virtual pairs (`veth*`) and VPN tunnels (`tun*`, `tailscale*`, `wg*`) are left out, as the
        /// Mac leaves out `utun`.
        public static func interfaceAddresses() -> [InterfaceAddress] {
            var first: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&first) == 0, let first else { return [] }
            defer { freeifaddrs(first) }
            var found: Set<InterfaceAddress> = []
            for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let entry = pointer.pointee
                let flags = entry.ifa_flags
                guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                      let netmask = entry.ifa_netmask,
                      flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0
                else { continue }
                let name = String(cString: entry.ifa_name)
                guard isWiFiOrEthernet(name) else { continue }
                guard let text = numericHost(address), isEligible(text),
                      let mask = numericHost(netmask),
                      let subnet = Subnet(address: text, netmask: mask)
                else { continue }
                found.insert(InterfaceAddress(interface: name, address: text, subnet: subnet))
            }
            return found.sorted { $0.address < $1.address }
        }

        static func isWiFiOrEthernet(_ name: String) -> Bool {
            ["en", "eth", "wl"].contains { name.hasPrefix($0) }
        }

        private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                return nil
            }
            let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
#endif
