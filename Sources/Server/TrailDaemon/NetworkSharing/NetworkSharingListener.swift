import Foundation
import NIOCore
import NIOPosix
import Synchronization
import TrailLogging
import TrailRuntime

/// The network sharing proxy on the local network: one server per local address of this Mac
/// (`RemoteListenAddresses`), never on every interface, and following them as the network changes.
actor NetworkSharingListener: NetworkSharingListening {
    static let portInUse = TrailErrorDetail(key: "reason", value: "port_in_use")

    private let logger = TrailLogger(.daemon, "network-sharing")
    private let listenAddresses: @Sendable () -> [RemoteListenAddress]
    private let networkChanges: @Sendable () -> AsyncStream<Void>
    private let admitsServer: @Sendable (String) -> Bool
    private let retryDelay: Duration
    private let changeDebounce: Duration
    private let directDNSNameservers: @Sendable () -> [NetworkDirectDNS.Nameserver]
    private let directDNSTimeout: TimeAmount
    private let connections = NetworkSharingConnections()
    private var running: (port: Int, service: NetworkSharingService)?
    private var servers: [RemoteListenAddress: any Channel] = [:]
    private var monitor: Task<Void, Never>?
    /// Waits to open the addresses that did not open.
    private var retry: Task<Void, Never>?

    init(
        listenAddresses: @escaping @Sendable () -> [RemoteListenAddress] = { RemoteListenAddresses.current() },
        networkChanges: @escaping @Sendable () -> AsyncStream<Void> = { RemoteListenAddresses.networkChanges() },
        admitsServer: @escaping @Sendable (String) -> Bool = { !NetworkSharingConnectionHandler.isThisMacOnly($0) },
        retryDelay: Duration = .seconds(30),
        changeDebounce: Duration = .milliseconds(500),
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver] = {
            NetworkDirectDNS.systemNameservers()
        },
        directDNSTimeout: TimeAmount = NetworkDirectDNS.defaultTimeout
    ) {
        self.listenAddresses = listenAddresses
        self.networkChanges = networkChanges
        self.admitsServer = admitsServer
        self.retryDelay = retryDelay
        self.changeDebounce = changeDebounce
        self.directDNSNameservers = directDNSNameservers
        self.directDNSTimeout = directDNSTimeout
    }

    var boundAddresses: [String] { servers.keys.map(\.address).sorted() }

    var hasLocalNetwork: Bool { !listenAddresses().isEmpty }

    func start(port: Int, service: NetworkSharingService, keepsTrying: Bool) async throws {
        if running != nil { await stop() }
        running = (port, service)
        let failures = await reconcile()
        if servers.isEmpty, !failures.isEmpty, !keepsTrying {
            running = nil
            retry?.cancel()
            retry = nil
            let inUse = failures.contains { ($0 as? IOError)?.errnoCode == EADDRINUSE }
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Network sharing could not listen on port \(port).",
                retryable: true,
                details: inUse ? [Self.portInUse] : [.init(key: "reason", value: "listen_failed")]
            )
        }
        let changes = networkChanges()
        monitor = Task { [weak self, changeDebounce] in
            for await _ in changes {
                do {
                    // A network change arrives as a burst; the addresses settle a moment later.
                    if changeDebounce > .zero {
                        try await Task.sleep(for: changeDebounce)
                    }
                } catch {
                    return // The listener stopped.
                }
                guard !Task.isCancelled else { return }
                await self?.handleNetworkChange()
                service.addressesChanged()
            }
        }
    }

    func stop() async {
        running = nil
        monitor?.cancel()
        monitor = nil
        retry?.cancel()
        retry = nil
        let closing = servers.values
        servers = [:]
        for server in closing { await close(server) }
        connections.close { _ in true }
    }

    func closeRelays(where shouldClose: @escaping @Sendable (String, String) -> Bool) {
        connections.close { relay in relay.map { shouldClose($0.deviceID, $0.host) } ?? false }
    }

    private func handleNetworkChange() async {
        let closed = connections.close { $0 != nil }
        logger.debug("Network sharing handled a network change", ["closedRelays": .public(closed)])
        await reconcile()
    }

    /// Brings the servers in line with the addresses this Mac has now; the errors of those that did not open.
    @discardableResult
    private func reconcile(isRetry: Bool = false) async -> [any Error] {
        let wanted = Set(listenAddresses())
        for address in servers.keys where !wanted.contains(address) {
            guard let server = servers.removeValue(forKey: address) else { continue }
            await close(server)
        }
        var failures: [any Error] = []
        for address in wanted where servers[address] == nil {
            guard let running else { return failures }
            do {
                let server = try await bind(address, port: running.port, service: running.service)
                // `stop`, or another change, ran meanwhile.
                guard self.running?.port == running.port, servers[address] == nil else {
                    await close(server)
                    continue
                }
                servers[address] = server
                logger.info("Network sharing listens on an address", [
                    "address": .private(address.address), "port": .public(running.port),
                ])
            } catch {
                failures.append(error)
                let context = NetworkPOSIXErrno.fields(for: error, base: [
                    "address": .private(address.address), "port": .public(running.port),
                ])
                if isRetry {
                    logger.debug("Network sharing still could not listen on an address", context)
                } else {
                    logger.error("Network sharing could not listen on an address", context)
                }
            }
        }
        if !failures.isEmpty { retryLater() }
        return failures
    }

    private func retryLater() {
        guard let running else { return }
        retry?.cancel()
        retry = Task { [weak self, retryDelay] in
            do {
                try await Task.sleep(for: retryDelay)
            } catch {
                return // The listener stopped, or a later retry replaced this one.
            }
            await self?.reconcile(isRetry: true)
            running.service.addressesChanged()
        }
    }

    private func bind(
        _ address: RemoteListenAddress, port: Int, service: NetworkSharingService
    ) async throws -> any Channel {
        let connections = connections, logger = logger, admitsServer = admitsServer
        let directDNSNameservers = directDNSNameservers, directDNSTimeout = directDNSTimeout
        return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.so_keepalive), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    guard let source = channel.remoteAddress?.ipAddress, address.admits(source: source),
                          connections.add(channel)
                    else {
                        channel.close(promise: nil)
                        return
                    }
                    try channel.pipeline.syncOperations.addHandler(NetworkSharingConnectionHandler(
                        source: source, host: address.address, service: service, connections: connections,
                        admitsServer: admitsServer, directDNSNameservers: directDNSNameservers,
                        directDNSTimeout: directDNSTimeout, logger: logger
                    ))
                }
            }
            .bind(host: address.address, port: port)
            .get()
    }

    private func close(_ channel: any Channel) async {
        do {
            try await channel.close()
        } catch {
            logger.debug("A network sharing server was already closed", ["error.type": .type(of: error)])
        }
    }
}

/// The open connections, so removing a device or a domain cuts the ones it had.
final class NetworkSharingConnections: Sendable {
    struct Relay: Sendable {
        let deviceID: String
        let host: String
    }

    static let maximum = 1024

    private struct Entry {
        let channel: any Channel
        var relay: Relay?
    }

    private let entries = Mutex<[ObjectIdentifier: Entry]>([:])

    /// False when there are too many.
    func add(_ channel: any Channel) -> Bool {
        let id = ObjectIdentifier(channel)
        let added = entries.withLock { entries in
            guard entries.count < Self.maximum else { return false }
            entries[id] = Entry(channel: channel)
            return true
        }
        if added {
            channel.closeFuture.whenComplete { _ in self.entries.withLock { _ = $0.removeValue(forKey: id) } }
        }
        return added
    }

    func mark(_ channel: any Channel, as relay: Relay) {
        entries.withLock { $0[ObjectIdentifier(channel)]?.relay = relay }
    }

    @discardableResult
    func close(where shouldClose: (Relay?) -> Bool) -> Int {
        let closing = entries.withLock { entries in entries.values.filter { shouldClose($0.relay) }.map(\.channel) }
        for channel in closing { channel.close(promise: nil) }
        return closing.count
    }
}

/// Reads the head of a connection's first request, asks the service what to do with it, then answers or
/// becomes a blind relay. Everything here runs on the channel's event loop, the server's side included.
final class NetworkSharingConnectionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    static let headDeadline: TimeAmount = .seconds(10)
    static let connectTimeout: TimeAmount = .seconds(15)

    private enum ConnectResolution {
        case literal
        case directDNS
        case systemFallback
    }

    private let source: String
    private let host: String
    private let service: NetworkSharingService
    private let connections: NetworkSharingConnections
    private let admitsServer: @Sendable (String) -> Bool
    private let directDNSNameservers: @Sendable () -> [NetworkDirectDNS.Nameserver]
    private let directDNSTimeout: TimeAmount
    private let logger: TrailLogger
    private var received = ByteBuffer()
    private var asked = false
    private var relaying = false
    /// The device the relay being opened is for.
    private var relayDeviceID: String?
    private var deadline: Scheduled<Void>?

    init(
        source: String, host: String, service: NetworkSharingService,
        connections: NetworkSharingConnections, admitsServer: @escaping @Sendable (String) -> Bool,
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver] = {
            NetworkDirectDNS.systemNameservers()
        },
        directDNSTimeout: TimeAmount = NetworkDirectDNS.defaultTimeout,
        logger: TrailLogger
    ) {
        self.source = source
        self.host = host
        self.service = service
        self.connections = connections
        self.admitsServer = admitsServer
        self.directDNSNameservers = directDNSNameservers
        self.directDNSTimeout = directDNSTimeout
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = context.eventLoop.scheduleTask(in: Self.headDeadline) { channel.close(promise: nil) }
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        deadline?.cancel()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        logger.debug("A network sharing connection failed", NetworkPOSIXErrno.fields(for: error))
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if relaying { return context.fireChannelRead(data) }
        var buffer = unwrapInboundIn(data)
        received.writeBuffer(&buffer)
        guard !asked else { return }
        let bytes = received.readableBytesView
        // iOS tries https first to fetch the automatic proxy file: closing at once makes it go on to http.
        if bytes.first == 0x16 {
            asked = true
            deadline?.cancel()
            logger.debug("Network sharing closed a TLS hello on the plain port", ["source": .private(source)])
            return context.close(promise: nil)
        }
        guard let end = bytes.firstRange(of: Array("\r\n\r\n".utf8)) else {
            if bytes.count > NetworkSharingRequest.maximumHeadBytes {
                logger.debug("Network sharing refused an oversized request head", ["source": .private(source)])
                respond(NetworkSharingResponse.badRequest, channel: context.channel)
            }
            return
        }
        asked = true
        deadline?.cancel()
        let request = NetworkSharingRequest(head: bytes[..<end.lowerBound])
        received.moveReaderIndex(to: end.upperBound)
        let channel = context.channel
        guard let request else {
            logger.debug("Network sharing refused a malformed request head", ["source": .private(source)])
            return respond(NetworkSharingResponse.badRequest, channel: channel)
        }
        // Nothing more is read until there is somewhere to write it.
        channel.setOption(.autoRead, value: false).whenFailure { _ in channel.close(promise: nil) }
        Task {
            let answer = await service.answer(request, source: source, host: host)
            channel.eventLoop.execute {
                switch answer {
                case let .respond(bytes): self.respond(bytes, channel: channel)
                case let .relay(deviceID, name, port, preface):
                    self.relay(channel, deviceID: deviceID, host: name, port: port, preface: preface)
                }
            }
        }
    }

    private func respond(_ bytes: [UInt8], channel: any Channel) {
        asked = true
        channel.writeAndFlush(ByteBuffer(bytes: bytes)).whenComplete { _ in channel.close(promise: nil) }
    }

    private func relay(_ channel: any Channel, deviceID: String, host: String, port: Int, preface: [UInt8]?) {
        guard channel.isActive else { return }
        relayDeviceID = deviceID
        connections.mark(channel, as: .init(deviceID: deviceID, host: host))
        if NetworkDirectDNS.isIPLiteral(host) {
            dialUpstream(channel, host: host, target: host, port: port, preface: preface, resolution: .literal)
            return
        }
        let nameservers = directDNSNameservers()
        if nameservers.isEmpty {
            dialUpstream(channel, host: host, target: host, port: port, preface: preface, resolution: .systemFallback)
            return
        }
        let eventLoop = channel.eventLoop
        let timeout = directDNSTimeout
        let logger = logger
        Task {
            let addresses = await NetworkDirectDNS.resolveDirectA(
                host: host,
                nameservers: nameservers,
                timeout: timeout,
                eventLoop: eventLoop,
                logger: logger
            )
            eventLoop.execute {
                guard channel.isActive else { return }
                guard !addresses.isEmpty else {
                    self.logger.debug("Direct UDP DNS returned no A records; falling back to system resolver", [
                        "host": .private(host), "port": .public(port),
                    ])
                    self.dialUpstream(
                        channel, host: host, target: host, port: port, preface: preface, resolution: .systemFallback
                    )
                    return
                }
                if NetworkDirectDNS.isPublicOnly(addresses) {
                    self.logger.warning("Shared domain resolved only to public addresses", [
                        "host": .private(host),
                        "classification": .public(NetworkDirectDNS.AddressClassification.public),
                        "resolution": .public(NetworkDirectDNS.ResolutionSource.directDNS),
                    ])
                    // A listed host is one only this Mac's network reaches. Its public address is the edge that
                    // does not know the device: the device is better off failing now and retrying.
                    return self.respond(NetworkSharingResponse.unavailable, channel: channel)
                }
                self.logger.debug("Network sharing resolved a shared domain via direct UDP DNS", [
                    "host": .private(host),
                    "target": .private(addresses[0]),
                    "count": .public(addresses.count),
                    "classification": .public(NetworkDirectDNS.classify(address: addresses[0])),
                ])
                self.connectResolvedAddresses(
                    channel, host: host, addresses: addresses, index: 0, port: port, preface: preface
                )
            }
        }
    }

    private func connectResolvedAddresses(
        _ channel: any Channel, host: String, addresses: [String], index: Int, port: Int, preface: [UInt8]?
    ) {
        guard channel.isActive else { return }
        let ip = addresses[index]
        guard admitsServer(ip) else {
            logger.debug("Network sharing refused a resolved server address", [
                "host": .private(host), "target": .private(ip),
            ])
            return respond(NetworkSharingResponse.refused, channel: channel)
        }
        ClientBootstrap(group: channel.eventLoop)
            .connectTimeout(Self.connectTimeout)
            .channelOption(.autoRead, value: false)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .connect(host: ip, port: port)
            .whenComplete { result in
                switch result {
                case let .success(upstream):
                    self.connect(channel, to: upstream, host: host, preface: preface, resolution: .directDNS)
                case let .failure(error):
                    if index + 1 < addresses.count, channel.isActive {
                        self.connectResolvedAddresses(
                            channel, host: host, addresses: addresses, index: index + 1, port: port, preface: preface
                        )
                        return
                    }
                    self.logger.debug("Network sharing could not reach a server", NetworkPOSIXErrno.fields(for: error))
                    self.respond(NetworkSharingResponse.unavailable, channel: channel)
                }
            }
    }

    private func dialUpstream(
        _ channel: any Channel, host: String, target: String, port: Int, preface: [UInt8]?,
        resolution: ConnectResolution
    ) {
        ClientBootstrap(group: channel.eventLoop)
            .connectTimeout(Self.connectTimeout)
            .channelOption(.autoRead, value: false)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .connect(host: target, port: port)
            .whenComplete { result in
                switch result {
                case let .success(upstream):
                    self.connect(channel, to: upstream, host: host, preface: preface, resolution: resolution)
                case let .failure(error):
                    self.logger.debug("Network sharing could not reach a server", NetworkPOSIXErrno.fields(for: error))
                    self.respond(NetworkSharingResponse.unavailable, channel: channel)
                }
            }
    }

    private func connect(
        _ channel: any Channel, to upstream: any Channel, host: String, preface: [UInt8]?,
        resolution: ConnectResolution
    ) {
        // A name that leads back into this Mac would open its private services to the device.
        guard let address = upstream.remoteAddress?.ipAddress, admitsServer(address) else {
            logger.debug("Network sharing refused an upstream address", ["host": .private(host)])
            upstream.close(promise: nil)
            return respond(NetworkSharingResponse.refused, channel: channel)
        }
        let classification = NetworkDirectDNS.classify(address: address)
        if resolution == .systemFallback, classification == .public {
            logger.warning("Shared domain resolved only to public addresses", [
                "host": .private(host),
                "classification": .public(NetworkDirectDNS.AddressClassification.public),
                "resolution": .public(NetworkDirectDNS.ResolutionSource.systemFallback),
            ])
            upstream.close(promise: nil)
            return respond(NetworkSharingResponse.unavailable, channel: channel)
        }
        let resolutionLabel: StaticString = switch resolution {
        case .literal: "literal"
        case .directDNS: "direct_dns"
        case .systemFallback: "system_fallback"
        }
        logger.debug("Network sharing connected a relay", [
            "host": .private(host),
            "target": .private(address),
            "port": .public(upstream.remoteAddress?.port ?? 0),
            "resolution": .public(resolutionLabel),
            "classification": .public(classification),
        ])
        guard channel.isActive else { return upstream.close(promise: nil) }
        do {
            try channel.pipeline.syncOperations.addHandler(NetworkRawTunnelHandler(peer: upstream, logger: logger))
            try upstream.pipeline.syncOperations.addHandler(NetworkRawTunnelHandler(peer: channel, logger: logger))
        } catch {
            logger.debug("A network sharing relay could not start", NetworkPOSIXErrno.fields(for: error))
            upstream.close(promise: nil)
            return channel.close(promise: nil)
        }
        relaying = true
        // The device is in use once it has a server on the other end, not while its relay is still opening or
        // was refused. One task, so the count never sees the close before the open.
        let service = service
        guard let deviceID = relayDeviceID else { return upstream.close(promise: nil) }
        Task {
            if await !service.relayOpened(deviceID: deviceID, host: host) { channel.close(promise: nil) }
            _ = await channel.closeFuture.asResult()
            await service.relayClosed(deviceID: deviceID)
        }
        var toServer = ByteBuffer(bytes: preface ?? [])
        toServer.writeBuffer(&received)
        if toServer.readableBytes > 0 { upstream.writeAndFlush(toServer, promise: nil) }
        if preface == nil { channel.writeAndFlush(ByteBuffer(bytes: NetworkSharingResponse.established), promise: nil) }
        channel.pipeline.fireUserInboundEventTriggered(NetworkRawTunnelStart())
        upstream.pipeline.fireUserInboundEventTriggered(NetworkRawTunnelStart())
    }

    /// Loopback, unspecified and link-local addresses.
    static func isThisMacOnly(_ address: String) -> Bool {
        let address = address.lowercased()
        let v4 = address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address
        return v4.hasPrefix("127.") || v4.hasPrefix("0.") || v4.hasPrefix("169.254.")
            || address == "::1" || address == "::" || address.hasPrefix("fe80:")
    }
}

private extension EventLoopFuture where Value == Void {
    func asResult() async -> Result<Void, any Error> {
        do { return .success(try await get()) } catch { return .failure(error) }
    }
}
