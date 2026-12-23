import Darwin
import Foundation

/// The IP addresses of this iPhone or iPad's own network interfaces. Trail Mobile uses them to leave its own
/// device out of the list: an iOS app cannot read its UDID, and its name and model are shared with other
/// devices of the same user, but the address a Mac reaches it on is one of these.
enum LocalAddresses {
    /// Textual addresses (IPv4 dotted, IPv6 standard text without a scope), loopback left out.
    static func current() -> Set<String> {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        var result = Set<String>()
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr
            else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            // Link-local IPv6 text carries `%en0`: the Mac's entry has no scope, so drop it.
            let text = String(cString: host).split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            if !text.isEmpty { result.insert(text) }
        }
        return result
    }
}
