import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import TrailRuntime
import TrailTools

typealias NetworkProxyEventSink = @Sendable (NetworkEvent) async -> Void

struct NetworkProxyServerEndpoint: Equatable, Sendable {
    let host: String
    let port: Int
    let certificateAuthorityPEM: String
}

struct NetworkProxyServerProbe: Equatable, Sendable {
    let running: Bool
    let host: String?
    let port: Int?
    let openConnectionCount: Int
}

/// Owns the host-side HTTP/HTTPS traffic proxy. NIO handlers own only one connection;
/// all process-level lifecycle remains serialized here.
actor NetworkProxyServer {
    static let maximumCapturedBodyBytes = NetworkTrafficLimits.maximumCapturedBodyBytes

    private enum State {
        case stopped
        case running(
            group: MultiThreadedEventLoopGroup,
            listener: Channel,
            endpoint: NetworkProxyServerEndpoint,
            eventPump: NetworkProxyEventPump
        )
    }

    private let bindHost: String
    private let requestedPort: Int
    private let upstreamTLSConfiguration: TLSConfiguration
    private let artifactStore: NetworkTrafficArtifactStore?
    private let conditionCoordinator: NetworkConditionCoordinator
    private let conditionWaitScheduler: NetworkConditionWaitScheduler
    private let directDNSNameservers: @Sendable () -> [NetworkDirectDNS.Nameserver]
    private let directDNSTimeout: TimeAmount
    private let eventSink: NetworkProxyEventSink
    private let droppedEventSink: NetworkProxyDroppedEventSink
    private let logger: TrailLogger
    private let certificateAuthority: NetworkProxyCertificateAuthority
    private let channels = NetworkProxyChannelRegistry()
    private var state: State = .stopped

    init(
        host: String = "127.0.0.1",
        port: Int = 0,
        certificateAuthorityDirectory: URL? = nil,
        certificateAuthority: NetworkProxyCertificateAuthority? = nil,
        upstreamTLSConfiguration: TLSConfiguration = .makeClientConfiguration(),
        logger: TrailLogger = TrailLogger(.daemon, "network-proxy"),
        artifactStore: NetworkTrafficArtifactStore? = nil,
        conditionCoordinator: NetworkConditionCoordinator = NetworkConditionCoordinator(),
        conditionWaitScheduler: NetworkConditionWaitScheduler = .nio,
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver] = {
            NetworkDirectDNS.systemNameservers()
        },
        directDNSTimeout: TimeAmount = NetworkDirectDNS.defaultTimeout,
        eventSink: @escaping NetworkProxyEventSink,
        droppedEventSink: @escaping NetworkProxyDroppedEventSink = { _ in }
    ) throws {
        guard host == "127.0.0.1", (0 ... 65_535).contains(port) else {
            throw NetworkProxyServerError.invalidBindAddress
        }
        self.bindHost = host
        self.requestedPort = port
        self.upstreamTLSConfiguration = upstreamTLSConfiguration
        self.artifactStore = artifactStore
        self.conditionCoordinator = conditionCoordinator
        self.conditionWaitScheduler = conditionWaitScheduler
        self.directDNSNameservers = directDNSNameservers
        self.directDNSTimeout = directDNSTimeout
        self.eventSink = eventSink
        self.droppedEventSink = droppedEventSink
        self.logger = logger
        self.certificateAuthority = try certificateAuthority
            ?? NetworkProxyCertificateAuthority(storageDirectory: certificateAuthorityDirectory)
    }

    func start() async throws -> NetworkProxyServerEndpoint {
        if case .running(_, let listener, let endpoint, _) = state, listener.isActive {
            return endpoint
        }

        // A prior listener may have gone inactive without an explicit stop. Tear its
        // resources down before replacing it so start remains idempotent.
        if case .running(let staleGroup, let staleListener, _, let stalePump) = state {
            do {
                try await staleListener.close()
            } catch {
                logger.debug(
                    "Inactive network proxy listener cleanup failed",
                    ["error.type": .type(of: error)]
                )
            }
            await closeRegisteredChannels()
            do {
                try await staleGroup.shutdownGracefully()
            } catch {
                logger.debug(
                    "Inactive network proxy event loop cleanup failed",
                    ["error.type": .type(of: error)]
                )
            }
            await stalePump.finish()
            state = .stopped
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        let eventPump = NetworkProxyEventPump(
            logger: logger,
            artifactStore: artifactStore,
            eventSink: eventSink,
            droppedSink: droppedEventSink
        )
        do {
            let authority = certificateAuthority
            let channels = channels
            let conditionCoordinator = conditionCoordinator
            let conditionWaitScheduler = conditionWaitScheduler
            let directDNSNameservers = directDNSNameservers
            let directDNSTimeout = directDNSTimeout
            let sink: NetworkProxyEventOffer = { event in eventPump.offer(event) }
            let handlerLogger = logger
            let clientTLSContext = try NIOSSLContext(
                configuration: upstreamTLSConfiguration
            )
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.autoRead, value: false)
                .childChannelInitializer { channel in
                    channels.insert(channel)
                    channel.closeFuture.whenComplete { _ in channels.remove(channel) }
                    return NetworkProxyPipeline.installHTTPServer(
                        on: channel,
                        group: group,
                        fixedTarget: nil,
                        certificateAuthority: authority,
                        clientTLSContext: clientTLSContext,
                        conditionCoordinator: conditionCoordinator,
                        conditionWaitScheduler: conditionWaitScheduler,
                        directDNSNameservers: directDNSNameservers,
                        directDNSTimeout: directDNSTimeout,
                        eventSink: sink,
                        logger: handlerLogger
                    )
                }

            let listener = try await bootstrap.bind(host: bindHost, port: requestedPort).get()
            guard let port = listener.localAddress?.port else {
                try await listener.close()
                throw NetworkProxyServerError.missingBoundPort
            }
            let endpoint = NetworkProxyServerEndpoint(
                host: bindHost,
                port: port,
                certificateAuthorityPEM: try certificateAuthority.rootCertificatePEM()
            )
            state = .running(
                group: group,
                listener: listener,
                endpoint: endpoint,
                eventPump: eventPump
            )
            return endpoint
        } catch {
            await closeRegisteredChannels()
            do {
                try await group.shutdownGracefully()
            } catch {
                logger.debug(
                    "Network proxy group cleanup failed after start failure",
                    ["error.type": .type(of: error)]
                )
            }
            await eventPump.finish()
            state = .stopped
            throw error
        }
    }

    func probe() -> NetworkProxyServerProbe {
        guard case .running(_, let listener, let endpoint, _) = state, listener.isActive else {
            return NetworkProxyServerProbe(
                running: false,
                host: nil,
                port: nil,
                openConnectionCount: channels.count
            )
        }
        return NetworkProxyServerProbe(
            running: true,
            host: endpoint.host,
            port: endpoint.port,
            openConnectionCount: channels.count
        )
    }

    func applyNetworkCondition(
        _ condition: NetworkCondition
    ) throws -> NetworkConditionRuntimeState {
        try requireRunningConditioner()
        return try conditionCoordinator.apply(condition)
    }

    func clearNetworkCondition() throws -> NetworkConditionRuntimeState {
        try requireRunningConditioner()
        return try conditionCoordinator.clear()
    }

    func currentNetworkCondition() throws -> NetworkConditionRuntimeState {
        try requireRunningConditioner()
        return conditionCoordinator.current()
    }

    func reconcileNetworkCondition() throws -> NetworkConditionRuntimeState {
        try requireRunningConditioner()
        return conditionCoordinator.current()
    }

    func stop() async {
        guard case .running(let group, let listener, _, let eventPump) = state else { return }
        // Publish stopped before awaiting any close so concurrent callers see one owner.
        state = .stopped
        do {
            try await listener.close()
        } catch {
            logger.debug(
                "Network proxy listener close failed",
                ["error.type": .type(of: error)]
            )
        }
        await closeRegisteredChannels()
        do {
            try await group.shutdownGracefully()
        } catch {
            logger.debug(
                "Network proxy event loop shutdown failed",
                ["error.type": .type(of: error)]
            )
        }
        await eventPump.finish()
    }

    private func closeRegisteredChannels() async {
        let openChannels = channels.removeAll()
        let logger = logger
        await withTaskGroup(of: Void.self) { group in
            for channel in openChannels where channel.isActive {
                group.addTask {
                    do {
                        try await channel.close()
                    } catch {
                        logger.debug(
                            "Network proxy child connection cleanup failed",
                            ["error.type": .type(of: error)]
                        )
                    }
                }
            }
        }
    }

    private func requireRunningConditioner() throws {
        guard case .running(_, let listener, _, _) = state, listener.isActive else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Network condition requires a running traffic proxy.",
                retryable: true
            )
        }
    }
}

enum NetworkProxyServerError: Error, Equatable {
    case invalidBindAddress
    case missingBoundPort
    case invalidRequestTarget
    case unsupportedScheme
    case invalidConnectAuthority
    case requestAlreadyInFlight
}

private final class NetworkProxyChannelRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: Channel] = [:]

    var count: Int {
        lock.withLock { channels.count }
    }

    func insert(_ channel: Channel) {
        lock.withLock { channels[ObjectIdentifier(channel)] = channel }
    }

    func remove(_ channel: Channel) {
        _ = lock.withLock { channels.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    func removeAll() -> [Channel] {
        lock.withLock {
            defer { channels.removeAll(keepingCapacity: false) }
            return Array(channels.values)
        }
    }
}
