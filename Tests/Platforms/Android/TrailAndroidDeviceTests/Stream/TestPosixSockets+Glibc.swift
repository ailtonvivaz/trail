#if canImport(Glibc)
    import Glibc

    /// The BSD socket calls the fake scrcpy server makes.
    enum Posix {
        /// 127.0.0.1 on a port the kernel picks.
        static func loopbackAnyPort() -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            return address
        }

        static let stream = Int32(SOCK_STREAM.rawValue)
        static func socket(_ domain: Int32, _ type: Int32, _ proto: Int32) -> Int32 { Glibc.socket(domain, type, proto) }
        static func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { Glibc.bind(fd, address, length) }
        static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 { Glibc.listen(fd, backlog) }
        @discardableResult static func close(_ fd: Int32) -> Int32 { Glibc.close(fd) }
        static func getsockname(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 {
            Glibc.getsockname(fd, address, length)
        }
        static func recv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ flags: Int32) -> Int { Glibc.recv(fd, buffer, count, flags) }
        static func send(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int, _ flags: Int32) -> Int { Glibc.send(fd, buffer, count, flags) }
        static func shutdown(_ fd: Int32, _ how: Int32) -> Int32 { Glibc.shutdown(fd, how) }
        static func accept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
            Glibc.accept(fd, address, length)
        }
    }
#endif
