#if canImport(Darwin)
    import Darwin
    import Foundation

    extension TrailRemoteLocalNetwork {
        /// Up, non-loopback IPv4 addresses of this machine's Wi-Fi and Ethernet interfaces (`en*`,
        /// `bridge*`) that are eligible (`isEligible`). VPN tunnels (`utun`), cellular (`pdp_ip`) and
        /// the like are left out.
        public static func interfaceAddresses() -> [InterfaceAddress] {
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
        }

        private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len == 0 ? UInt8(MemoryLayout<sockaddr_in>.size) : address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                return nil
            }
            let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
#endif
