#if !canImport(Network) && os(Linux)
    import Foundation
    import Glibc
    import TrailRuntime

    func makePlatformSetupNetworkMonitor() -> any PlatformSetupNetworkMonitoring {
        NetlinkPlatformSetupNetworkMonitor()
    }

    /// Reachable = some interface other than loopback is up and running and has an IPv4 or IPv6
    /// address. Re-read on every rtnetlink link or address notification, so no polling.
    struct NetlinkPlatformSetupNetworkMonitor: PlatformSetupNetworkMonitoring {
        private static let logger = TrailLogger(.daemon, "platform-setup")

        // <linux/netlink.h> and <linux/rtnetlink.h>, which the Glibc module does not export.
        // Kernel ABI: stable values and layout.
        private static let netlinkRoute: Int32 = 0  // NETLINK_ROUTE
        private static let groups: UInt32 = 0x1 | 0x10 | 0x100  // RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR
        private struct NetlinkAddress {  // struct sockaddr_nl
            var family = sa_family_t(AF_NETLINK)
            var pad: UInt16 = 0
            var pid: UInt32 = 0
            var groups: UInt32
        }

        func reachability() -> AsyncStream<Bool> {
            AsyncStream(Bool.self, bufferingPolicy: .bufferingNewest(1)) { continuation in
                continuation.yield(Self.hasRoutableInterface())
                let descriptor = socket(AF_NETLINK, Int32(SOCK_RAW.rawValue) | Int32(SOCK_CLOEXEC.rawValue), Self.netlinkRoute)
                guard descriptor >= 0 else {
                    Self.logger.debug(
                        "rtnetlink socket unavailable; network changes are not followed",
                        ["errno": .public(Int(errno))])
                    return
                }
                var address = NetlinkAddress(groups: Self.groups)
                let bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(descriptor, $0, socklen_t(MemoryLayout<NetlinkAddress>.size))
                    }
                }
                guard bound == 0 else {
                    Self.logger.debug(
                        "rtnetlink bind failed; network changes are not followed",
                        ["errno": .public(Int(errno))])
                    close(descriptor)
                    return
                }
                let queue = DispatchQueue(label: "app.vivaz.trail.platform-setup-network")
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler {
                    // The message content does not matter: drain it and read the interfaces again.
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    while recv(descriptor, &buffer, buffer.count, Int32(MSG_DONTWAIT)) > 0 {}
                    continuation.yield(Self.hasRoutableInterface())
                }
                source.setCancelHandler { close(descriptor) }
                // Cancelling a dispatch source is thread-safe.
                nonisolated(unsafe) let cancellable = source
                continuation.onTermination = { @Sendable _ in cancellable.cancel() }
                source.resume()
            }
        }

        private static func hasRoutableInterface() -> Bool {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0, let first = list else {
                logger.debug("getifaddrs failed; network treated as reachable", ["errno": .public(Int(errno))])
                return true
            }
            defer { freeifaddrs(list) }
            let wanted = UInt32(IFF_UP) | UInt32(IFF_RUNNING)
            for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = entry.pointee.ifa_flags
                guard flags & wanted == wanted, flags & UInt32(IFF_LOOPBACK) == 0,
                      let address = entry.pointee.ifa_addr
                else { continue }
                let family = Int32(address.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 { return true }
            }
            return false
        }
    }
#endif
