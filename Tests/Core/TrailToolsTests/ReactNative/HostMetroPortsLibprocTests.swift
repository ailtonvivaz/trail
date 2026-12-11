// libproc (listening sockets of a process) is macOS only.
#if os(macOS)
    import Darwin
    import Foundation
    import Testing
    @testable import TrailTools

    @Suite("Metro ports from libproc")
    struct HostMetroPortsLibprocTests {
        @Test("A listening socket of a process is read from libproc")
        func readsOwnListeningPort() throws {
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            try #require(socket >= 0)
            defer { close(socket) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            try #require(bound == 0)
            try #require(listen(socket, 1) == 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
            }
            let port = Int(UInt16(bigEndian: address.sin_port))

            #expect(HostMetroPorts.listeningPorts(of: getpid()).contains(port))
            // Found by the process's own name too, as Metro is by `node`.
            var name = [CChar](repeating: 0, count: 64)
            proc_name(getpid(), &name, 64)
            #expect(HostMetroPorts.listeningPorts(processNames: [String(cString: name)]).contains(port))
        }
    }
#endif
