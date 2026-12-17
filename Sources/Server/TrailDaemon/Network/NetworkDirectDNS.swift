import Foundation
import NIOCore
import NIOPosix
import TrailLogging
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Extracts POSIX `errno` codes from NIO and Foundation errors for diagnostic logging.
enum NetworkPOSIXErrno {
    static func code(from error: any Error) -> Int32? {
        if let ioError = error as? IOError {
            return ioError.errnoCode
        }
        if let posixError = error as? POSIXError {
            return posixError.code.rawValue
        }
        if let connectionError = error as? NIOConnectionError {
            for failure in connectionError.connectionErrors {
                if let code = code(from: failure.error) { return code }
            }
            if let dnsError = connectionError.dnsAError, let code = code(from: dnsError) { return code }
            if let dnsError = connectionError.dnsAAAAError, let code = code(from: dnsError) { return code }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return Int32(nsError.code)
        }
        return nil
    }

    static func fields(for error: any Error, base: TrailLogFields = [:]) -> TrailLogFields {
        var fields = base
        fields.append("error.type", .type(of: error))
        if let code = code(from: error) {
            fields.append("errno", .public(code))
        }
        return fields
    }
}

/// Direct UDP A-record DNS resolution shared by the network sharing and capture proxies.
///
/// Sending a plain UDP query to the Mac's configured nameserver(s) bypasses the OS resolver cache
/// (`mDNSResponder`/`getaddrinfo`), which can keep stale public addresses after a VPN reconnects.
enum NetworkDirectDNS {
    struct Nameserver: Equatable, Hashable, Sendable {
        let host: String
        let port: Int

        init(host: String, port: Int = 53) {
            self.host = host
            self.port = port
        }
    }

    enum AddressClassification: String, Equatable, Sendable, CaseIterable {
        case local
        case `private`
        case `public`
    }

    enum ResolutionSource: String, Equatable, Sendable, CaseIterable {
        case directDNS = "direct_dns"
        case systemFallback = "system_fallback"
    }

    enum DecodeError: Error, Equatable, Sendable {
        case truncated
        case mismatchedTransactionID
        case notAResponse
        case errorResponse(rcode: UInt8)
        case truncatedMessage
        case invalidLabel
        case invalidPointer
        case pointerLoop
    }

    enum QueryError: Error, Equatable, Sendable {
        case invalidHost
        case timedOut
        case channelClosed
    }

    static let defaultResolvConfPath = "/etc/resolv.conf"
    static let defaultTimeout: TimeAmount = .seconds(2)

    /// Parses IPv4 nameservers from a `resolv.conf` file, preserving order and skipping comments,
    /// non-IPv4 entries and duplicates.
    static func parseResolvConf(_ text: String) -> [Nameserver] {
        var result: [Nameserver] = []
        var seen: Set<String> = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.prefix { $0 != "#" && $0 != ";" }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[0] == "nameserver" else { continue }
            let candidate = String(parts[1])
            guard parseIPv4(candidate) != nil, seen.insert(candidate).inserted else { continue }
            result.append(Nameserver(host: candidate))
        }
        return result
    }

    static func systemNameservers(
        path: String = defaultResolvConfPath,
        logger: TrailLogger = TrailLogger(.daemon, "network-sharing")
    ) -> [Nameserver] {
        do {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return parseResolvConf(text)
        } catch {
            logger.debug(
                "Could not read resolv.conf for direct DNS",
                NetworkPOSIXErrno.fields(for: error)
            )
            return []
        }
    }

    static func isIPLiteral(_ host: String) -> Bool {
        let stripped = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return parseIPv4(stripped) != nil || parseIPv6(stripped) != nil
    }

    /// True for IP literals and local-only host names that should stay on the system resolver.
    static func isLocalOrLiteral(_ host: String) -> Bool {
        if isIPLiteral(host) { return true }
        var normalized = host.lowercased()
        while normalized.hasSuffix(".") { normalized.removeLast() }
        return normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized.hasSuffix(".local")
    }

    static func parseIPv4(_ text: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var addr = in_addr()
        guard text.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        let value = UInt32(bigEndian: addr.s_addr)
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    static func parseIPv6(_ text: String) -> [UInt8]? {
        var addr = in6_addr()
        guard text.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    /// Classifies an IP address as host-local, private/VPN (RFC 1918, CGNAT `100.64.0.0/10`, IPv6 ULA),
    /// or public.
    static func classify(address: String) -> AddressClassification {
        let stripped = address.hasPrefix("[") && address.hasSuffix("]")
            ? String(address.dropFirst().dropLast())
            : address
        if let v4 = parseIPv4(stripped) {
            return classifyIPv4(v4)
        }
        if let v6 = parseIPv6(stripped), v6.count == 16 {
            // IPv4-mapped IPv6 (::ffff:a.b.c.d)
            if v6[0 ..< 10].allSatisfy({ $0 == 0 }) && v6[10] == 0xFF && v6[11] == 0xFF {
                return classifyIPv4((v6[12], v6[13], v6[14], v6[15]))
            }
            // Loopback (::1), unspecified (::), link-local (fe80::/10)
            if v6.allSatisfy({ $0 == 0 })
                || (v6[0 ..< 15].allSatisfy({ $0 == 0 }) && v6[15] == 1)
                || (v6[0] == 0xFE && (v6[1] & 0xC0) == 0x80)
            {
                return .local
            }
            // Unique local address (fc00::/7)
            if (v6[0] & 0xFE) == 0xFC {
                return .private
            }
            return .public
        }
        return .public
    }

    private static func classifyIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> AddressClassification {
        let (a, b, _, _) = octets
        if a == 127 || a == 0 || (a == 169 && b == 254) {
            return .local
        }
        // RFC 1918 private ranges + RFC 6598 CGNAT (100.64.0.0/10)
        if a == 10
            || (a == 172 && (16 ... 31).contains(b))
            || (a == 192 && b == 168)
            || (a == 100 && (64 ... 127).contains(b))
        {
            return .private
        }
        return .public
    }

    static func isPublicOnly(_ addresses: [String]) -> Bool {
        !addresses.isEmpty && addresses.allSatisfy { classify(address: $0) == .public }
    }

    /// Encodes a standard RFC 1035 recursive A/IN query packet.
    static func encodeAQuery(host: String, transactionID: UInt16) -> [UInt8]? {
        var trimmed = host.lowercased()
        while trimmed.hasSuffix(".") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        var qname: [UInt8] = []
        for label in labels {
            let utf8 = Array(label.utf8)
            guard (1 ... 63).contains(utf8.count) else { return nil }
            qname.append(UInt8(utf8.count))
            qname.append(contentsOf: utf8)
        }
        qname.append(0)
        guard qname.count <= 255 else { return nil }

        var packet: [UInt8] = []
        packet.reserveCapacity(12 + qname.count + 4)
        // Header: QID, Flags (RD=1 -> 0x0100), QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
        packet.append(UInt8(transactionID >> 8))
        packet.append(UInt8(transactionID & 0xFF))
        packet.append(0x01)
        packet.append(0x00)
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        packet.append(contentsOf: qname)
        // QTYPE = A (1), QCLASS = IN (1)
        packet.append(contentsOf: [0x00, 0x01, 0x00, 0x01])
        return packet
    }

    /// Decodes a DNS domain name with RFC 1035 compression pointer support, bounds checking,
    /// and cycle/jump-limit protection.
    static func decodeName(
        in packet: [UInt8],
        startingAt start: Int
    ) throws(DecodeError) -> (name: String, nextOffset: Int) {
        var offset = start
        var nextOffset = start
        var jumped = false
        var jumps = 0
        var visitedOffsets: Set<Int> = []
        var labels: [String] = []
        var totalWireLength = 1

        while true {
            guard offset < packet.count else { throw .truncated }
            let lengthByte = packet[offset]
            if lengthByte == 0 {
                if !jumped { nextOffset = offset + 1 }
                return (labels.joined(separator: ".").lowercased(), nextOffset)
            }
            let tag = lengthByte & 0xC0
            if tag == 0xC0 {
                guard offset + 1 < packet.count else { throw .truncated }
                let pointer = Int(lengthByte & 0x3F) << 8 | Int(packet[offset + 1])
                guard pointer < packet.count else { throw .invalidPointer }
                visitedOffsets.insert(offset)
                guard !visitedOffsets.contains(pointer) else { throw .pointerLoop }
                jumps += 1
                guard jumps <= 16 else { throw .pointerLoop }
                if !jumped {
                    nextOffset = offset + 2
                    jumped = true
                }
                offset = pointer
            } else if tag == 0x00 {
                guard visitedOffsets.insert(offset).inserted else { throw .pointerLoop }
                let length = Int(lengthByte)
                guard offset + 1 + length <= packet.count else { throw .truncated }
                totalWireLength += 1 + length
                guard totalWireLength <= 255 else { throw .invalidLabel }
                guard let label = String(bytes: packet[(offset + 1) ..< (offset + 1 + length)], encoding: .utf8) else {
                    throw .invalidLabel
                }
                labels.append(label)
                offset += 1 + length
            } else {
                throw .invalidLabel
            }
        }
    }

    /// Decodes an RFC 1035 response packet, verifying transaction ID, QR and RCODE, following
    /// CNAME chains and returning resolved IPv4 A record addresses in order.
    static func decodeAResponse(
        _ packet: [UInt8],
        expectedTransactionID: UInt16,
        queriedHost: String? = nil
    ) throws(DecodeError) -> [String] {
        guard packet.count >= 12 else { throw .truncated }
        let qid = UInt16(packet[0]) << 8 | UInt16(packet[1])
        guard qid == expectedTransactionID else { throw .mismatchedTransactionID }

        let flags = UInt16(packet[2]) << 8 | UInt16(packet[3])
        guard (flags & 0x8000) != 0 else { throw .notAResponse }
        let rcode = UInt8(flags & 0x000F)
        guard rcode == 0 else { throw .errorResponse(rcode: rcode) }
        guard (flags & 0x0200) == 0 else { throw .truncatedMessage }

        let qdCount = Int(UInt16(packet[4]) << 8 | UInt16(packet[5]))
        let anCount = Int(UInt16(packet[6]) << 8 | UInt16(packet[7]))

        var offset = 12
        var firstQuestionName: String?
        for _ in 0 ..< qdCount {
            let (qname, next) = try decodeName(in: packet, startingAt: offset)
            guard next + 4 <= packet.count else { throw .truncated }
            if firstQuestionName == nil { firstQuestionName = qname }
            offset = next + 4
        }

        var cnames: [String: String] = [:]
        var aRecordsByOwner: [String: [String]] = [:]
        var allARecords: [String] = []

        for _ in 0 ..< anCount {
            let (owner, next) = try decodeName(in: packet, startingAt: offset)
            guard next + 10 <= packet.count else { throw .truncated }
            let rtype = UInt16(packet[next]) << 8 | UInt16(packet[next + 1])
            let rclass = UInt16(packet[next + 2]) << 8 | UInt16(packet[next + 3])
            let rdlength = Int(UInt16(packet[next + 8]) << 8 | UInt16(packet[next + 9]))
            let rdataStart = next + 10
            guard rdataStart + rdlength <= packet.count else { throw .truncated }

            if rclass == 1 && rtype == 5 {
                let (target, cnameEnd) = try decodeName(in: packet, startingAt: rdataStart)
                guard cnameEnd == rdataStart + rdlength else { throw .invalidLabel }
                if cnames[owner] == nil {
                    cnames[owner] = target
                }
            } else if rclass == 1 && rtype == 1 {
                guard rdlength == 4 else { throw .truncated }
                let ip = "\(packet[rdataStart]).\(packet[rdataStart + 1]).\(packet[rdataStart + 2]).\(packet[rdataStart + 3])"
                aRecordsByOwner[owner, default: []].append(ip)
                allARecords.append(ip)
            }
            offset = rdataStart + rdlength
        }

        var normalizedQuery = (queriedHost ?? firstQuestionName)?.lowercased()
        while normalizedQuery?.hasSuffix(".") == true { normalizedQuery?.removeLast() }

        guard let startName = normalizedQuery, !startName.isEmpty else {
            return uniquePreservingOrder(allARecords)
        }

        var current = startName
        var seenNames: Set<String> = [current]
        var resolved: [String] = []
        for _ in 0 ..< 16 {
            if let ips = aRecordsByOwner[current] {
                resolved.append(contentsOf: ips)
            }
            guard let nextName = cnames[current], seenNames.insert(nextName).inserted else { break }
            current = nextName
        }
        return uniquePreservingOrder(resolved)
    }

    private static func uniquePreservingOrder(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0).inserted }
    }

    /// Queries the given nameservers in order via UDP until one returns at least one A record.
    static func resolveDirectA(
        host: String,
        nameservers: [Nameserver],
        timeout: TimeAmount = defaultTimeout,
        eventLoop: any EventLoop = MultiThreadedEventLoopGroup.singleton.next(),
        logger: TrailLogger = TrailLogger(.daemon, "network-sharing")
    ) async -> [String] {
        guard !nameservers.isEmpty else { return [] }
        let transactionID = UInt16.random(in: 0 ... .max)
        guard let queryBytes = encodeAQuery(host: host, transactionID: transactionID) else { return [] }

        for server in nameservers {
            do {
                let addresses = try await queryServer(
                    host: host,
                    queryBytes: queryBytes,
                    transactionID: transactionID,
                    server: server,
                    timeout: timeout,
                    eventLoop: eventLoop
                )
                if !addresses.isEmpty {
                    return addresses
                }
            } catch {
                logger.debug(
                    "Direct UDP DNS query failed",
                    NetworkPOSIXErrno.fields(for: error, base: [
                        "host": .private(host),
                        "nameserver": .private(server.host),
                    ])
                )
            }
        }
        return []
    }

    private static func queryServer(
        host: String,
        queryBytes: [UInt8],
        transactionID: UInt16,
        server: Nameserver,
        timeout: TimeAmount,
        eventLoop: any EventLoop
    ) async throws -> [String] {
        let serverAddress = try SocketAddress(ipAddress: server.host, port: server.port)
        let promise = eventLoop.makePromise(of: [String].self)
        let handler = DirectDNSUDPHandler(
            queriedHost: host,
            queryBytes: queryBytes,
            transactionID: transactionID,
            serverAddress: serverAddress,
            timeout: timeout,
            promise: promise
        )
        let channel: any Channel
        do {
            channel = try await DatagramBootstrap(group: eventLoop)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(handler)
                    }
                }
                .bind(host: "0.0.0.0", port: 0)
                .get()
        } catch {
            promise.fail(error)
            throw error
        }

        return try await withTaskCancellationHandler {
            defer { channel.close(promise: nil) }
            return try await promise.futureResult.get()
        } onCancel: {
            channel.close(promise: nil)
        }
    }
}

private final class DirectDNSUDPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let queriedHost: String
    private let queryBytes: [UInt8]
    private let transactionID: UInt16
    private let serverAddress: SocketAddress
    private let timeout: TimeAmount
    private let promise: EventLoopPromise<[String]>
    private var timeoutTask: Scheduled<Void>?
    private var completed = false

    init(
        queriedHost: String,
        queryBytes: [UInt8],
        transactionID: UInt16,
        serverAddress: SocketAddress,
        timeout: TimeAmount,
        promise: EventLoopPromise<[String]>
    ) {
        self.queriedHost = queriedHost
        self.queryBytes = queryBytes
        self.transactionID = transactionID
        self.serverAddress = serverAddress
        self.timeout = timeout
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        timeoutTask = context.eventLoop.scheduleTask(in: timeout) {
            self.finish(.failure(NetworkDirectDNS.QueryError.timedOut), channel: channel)
        }
        let envelope = AddressedEnvelope(
            remoteAddress: serverAddress,
            data: ByteBuffer(bytes: queryBytes)
        )
        context.writeAndFlush(wrapOutboundOut(envelope)).whenFailure { error in
            self.finish(.failure(error), channel: channel)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !completed else { return }
        let envelope = unwrapInboundIn(data)
        guard envelope.remoteAddress.ipAddress == serverAddress.ipAddress,
              envelope.remoteAddress.port == serverAddress.port
        else { return }
        let bytes = Array(envelope.data.readableBytesView)
        do {
            let addresses = try NetworkDirectDNS.decodeAResponse(
                bytes,
                expectedTransactionID: transactionID,
                queriedHost: queriedHost
            )
            finish(.success(addresses), channel: context.channel)
        } catch NetworkDirectDNS.DecodeError.mismatchedTransactionID {
            // Ignore stray packets with another transaction ID until timeout or the real reply arrives.
            return
        } catch {
            finish(.failure(error), channel: context.channel)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(.failure(error), channel: context.channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(NetworkDirectDNS.QueryError.channelClosed), channel: context.channel)
        context.fireChannelInactive()
    }

    private func finish(_ result: Result<[String], any Error>, channel: any Channel) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        timeoutTask = nil
        promise.completeWith(result)
        channel.close(promise: nil)
    }
}
