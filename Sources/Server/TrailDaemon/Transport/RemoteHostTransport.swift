#if !os(Windows)
import Foundation
import TrailLogging
import HTTPTypes
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import HummingbirdWebSocket
import Logging
import NIOCore
import NIOSSL
import OpenAPIHummingbird
import TrailRuntime

/// A request on Trail Remote's listener keeps its connection, whose TLS layer holds the client
/// certificate (if the device sent one).
struct RemoteRequestContext: RequestContext {
    var coreContext: CoreRequestContextStorage
    let channel: any Channel

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        channel = source.channel
    }
}

struct RemoteWebSocketRequestContext: RequestContext, WebSocketRequestContext {
    var coreContext: CoreRequestContextStorage
    let webSocket: WebSocketHandlerReference<Self>
    let channel: any Channel

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        webSocket = .init()
        channel = source.channel
    }
}

/// Names the paired client of every REST request before the OpenAPI guard runs, and reads its
/// body under a cap first: the OpenAPI layer would otherwise buffer whatever arrives, and the
/// pairing operations answer devices nobody has paired yet.
struct RemoteCallerMiddleware: RouterMiddleware {
    typealias Context = RemoteRequestContext
    /// A pairing submission is a CSR and a few short strings.
    static let unpairedBodyLimit = 16 * 1024
    /// Every operation a paired device may call takes a small JSON body.
    static let pairedBodyLimit = 256 * 1024

    let resolve: @Sendable (any Channel) async -> DaemonRemoteRequest.Caller
    var bodyReadDeadline: Duration = RemoteConnectionLimits().bodyReadDeadline

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        let caller = await resolve(context.channel)
        var request = request
        let limit = caller.client == nil ? Self.unpairedBodyLimit : Self.pairedBodyLimit
        // A body trickled in slowly must not hold the connection: its read has a deadline.
        let body = request.body
        let deadline = bodyReadDeadline
        let collected = try await withThrowingTaskGroup(of: ByteBuffer.self) { group in
            // Throws 413 past the cap, before anything is decoded.
            group.addTask { try await body.collect(upTo: limit) }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw HTTPError(.requestTimeout)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw HTTPError(.requestTimeout) }
            return first
        }
        request.body = .init(buffer: collected)
        RemoteRequestReceived.mark(context.channel)
        return try await DaemonRemoteRequest.$caller.withValue(caller) {
            try await next(request, context)
        }
    }
}

/// Trail Remote's listener: TLS on the local network (port fixed, default 7321), only while
/// remote access is on. It serves the same handlers and streams as the loopback listener, behind
/// the remote policy (`RemoteRequestSecurityPolicy`): paired clients by their certificate.
///
/// It listens on each local-network address of the Mac (`RemoteListenAddresses`), one server
/// per address, never on every interface. On an address from a public range it only admits peers
/// of that address's subnet. It follows the network: an address that appears gets a server, one
/// that goes loses it. With no local network it stays on and waits.
actor RemoteHostTransport: RemoteListenerControlling {
    /// What `start` prepared once and every address's server shares.
    private struct Blueprint {
        let identity: DaemonRemoteIdentity
        let port: Int
        /// Builds the server for one address; the returned closure runs it until cancelled.
        let makeServer: (_ address: RemoteListenAddress, _ onRunning: @escaping @Sendable () -> Void) throws
            -> @Sendable () async throws -> Void
    }

    private let application: DaemonApplication
    private let maximumWebSocketMessageBytes: Int
    private let logger: TrailLogger
    private let connections = RemoteConnectionRegistry()
    private let limits: RemoteConnectionLimits
    private let limiter: RemoteConnectionLimiter
    private let listenAddresses: @Sendable () -> [RemoteListenAddress]
    private let networkChanges: @Sendable () -> AsyncStream<Void>
    private weak var service: RemoteAccessService?
    private var blueprint: Blueprint?
    private var servers: [RemoteListenAddress: Task<Void, Never>] = [:]
    private var monitorTask: Task<Void, Never>?
    private var reconciling = false
    private var reconcileAgain = false
    private var advertised = false
    private var nearbyPairingAvailable = false
    private var announcement: RemoteBonjourAdvertiser.Announcement?
    private let advertiser: RemoteBonjourAdvertiser
    private let serviceName: String

    init(
        application: DaemonApplication,
        maximumWebSocketMessageBytes: Int,
        logger: TrailLogger,
        serviceName: String = Host.current().localizedName ?? "Mac",
        limits: RemoteConnectionLimits = .init(),
        listenAddresses: @escaping @Sendable () -> [RemoteListenAddress] = { RemoteListenAddresses.current() },
        networkChanges: @escaping @Sendable () -> AsyncStream<Void> = { RemoteListenAddresses.networkChanges() }
    ) {
        self.application = application
        self.maximumWebSocketMessageBytes = maximumWebSocketMessageBytes
        self.logger = logger
        self.serviceName = serviceName
        self.limits = limits
        limiter = RemoteConnectionLimiter(limits: limits)
        self.listenAddresses = listenAddresses
        self.networkChanges = networkChanges
        advertiser = RemoteBonjourAdvertiser(logger: logger)
    }

    /// The service the listener asks which client a certificate belongs to.
    func attach(_ service: RemoteAccessService) {
        self.service = service
    }

    var isListening: Bool { !servers.isEmpty }

    var boundAddresses: [String] { servers.keys.map(\.address).sorted() }

    var localNetworkDenied: Bool { advertiser.localNetworkDenied }

    /// Connections open right now, all addresses together.
    var openConnectionCount: Int { limiter.openConnectionCount }

    func start(identity: DaemonRemoteIdentity, port: Int) async throws {
        guard blueprint == nil else { return }
        guard let service else {
            throw TrailError(code: .internal, message: "The remote listener has no access service.")
        }
        let tls = try identity.serverTLSConfiguration()
        let resolve: @Sendable (any Channel) async -> DaemonRemoteRequest.Caller = { [logger] channel in
            await Self.caller(of: channel, service: service, logger: logger)
        }
        let requestGuard = DaemonRequestGuard(remotePolicy: RemoteRequestSecurityPolicy(), logger: logger)
        let handler = DaemonOpenAPIHandler(application: application, remoteAccess: service)

        let restRouter = Router(context: RemoteRequestContext.self)
        restRouter.add(middleware: RemoteCallerMiddleware(resolve: resolve, bodyReadDeadline: limits.bodyReadDeadline))
        try handler.registerHandlers(on: restRouter, middlewares: [requestGuard])

        let webSocketRouter = Router(context: RemoteWebSocketRequestContext.self)
        let resolveWebSocket: @Sendable (RemoteWebSocketRequestContext) async -> DaemonRemoteRequest.Caller? = {
            // An upgrade request was decoded: no body to wait for.
            RemoteRequestReceived.mark($0.channel)
            return await resolve($0.channel)
        }
        DaemonHostTransport.registerScreenStreamRoute(
            on: webSocketRouter,
            application: application,
            requestGuard: requestGuard,
            maximumWebSocketMessageBytes: maximumWebSocketMessageBytes,
            resolveCaller: resolveWebSocket,
            connections: connections
        )
        let maximumBytes = maximumWebSocketMessageBytes
        DaemonHostTransport.registerObservationChannelRoute(
            on: webSocketRouter,
            application: application,
            requestGuard: requestGuard,
            resolveCaller: resolveWebSocket,
            connections: connections,
            maximumWebSocketMessageBytes: maximumBytes
        )
        let webSocketResponder = webSocketRouter.buildResponder()
        let limiter = limiter, limits = limits

        blueprint = Blueprint(identity: identity, port: port) { address, onRunning in
            let app = Application(
                router: restRouter,
                server: HTTPServerBuilder { responder in
                    try TLSChannel(
                        RemoteAdmissionChannel(
                            base: HTTP1WebSocketUpgradeChannel(
                                responder: responder,
                                webSocketResponder: webSocketResponder,
                                configuration: .init(
                                    http1: .init(idleTimeout: limits.idleTimeout),
                                    ws: .init(maxFrameSize: maximumBytes, autoPing: .disabled, validateUTF8: true)
                                )
                            ),
                            limiter: limiter,
                            limits: limits,
                            allowedSources: address.allowedSources
                        ),
                        tlsConfiguration: tls
                    )
                },
                configuration: .init(address: .hostname(address.address, port: port), serverName: "Trail"),
                onServerRunning: { _ in onRunning() },
                logger: daemonWebSocketSafeLogger(Logging.Logger(label: "hummingbird"))
            )
            return { try await app.run() }
        }

        let wanted = listenAddresses()
        let failures = await reconcile()
        if !wanted.isEmpty, servers.isEmpty {
            blueprint = nil
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The remote listener could not start on port \(port).",
                retryable: true,
                details: [
                    .init(key: "port", value: String(port)),
                    // Port in use wins: it is the one failure the caller recovers from (next port).
                    .init(
                        key: "reason",
                        value: failures.first { $0 == Self.portInUseReason } ?? failures.first ?? "no_address_bound"
                    ),
                ]
            )
        }
        if wanted.isEmpty {
            logger.info("Remote listener is on with no local network to listen on; waiting for one")
        }
        let changes = networkChanges()
        monitorTask = Task { [weak self] in
            for await _ in changes {
                do {
                    // A network change arrives as a burst; the addresses settle a moment later.
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return // The listener stopped.
                }
                _ = await self?.reconcile()
            }
        }
    }

    func stop() async {
        guard blueprint != nil else { return }
        blueprint = nil
        monitorTask?.cancel()
        monitorTask = nil
        withdraw()
        await connections.disconnectAll()
        let running = servers
        servers = [:]
        for task in running.values { task.cancel() }
        for task in running.values { _ = await task.value }
    }

    func disconnect(clientID: String) async {
        await connections.disconnect(clientID: clientID)
    }

    /// Brings the servers in line with the addresses the Mac has now. Returns why each address
    /// that should have a server does not (empty when all came up).
    @discardableResult
    func reconcile() async -> [String] {
        guard !reconciling else {
            reconcileAgain = true
            return []
        }
        reconciling = true
        defer { reconciling = false }
        var failures: [String] = []
        repeat {
            reconcileAgain = false
            failures = []
            guard let blueprint else { break }
            let wanted = Set(listenAddresses())
            for address in servers.keys where !wanted.contains(address) {
                guard let task = servers.removeValue(forKey: address) else { continue }
                task.cancel()
                _ = await task.value
                logger.info("Remote listener left an address", ["address": .private(address.address)])
            }
            for address in wanted.sorted(by: { $0.address < $1.address }) where servers[address] == nil {
                do {
                    try await startServer(on: address, blueprint: blueprint)
                    logger.info(
                        "Remote listener started",
                        [
                            "address": .private(address.address),
                            "port": .public(blueprint.port),
                            "sources": .public(address.allowedSources == nil ? "any" : "subnet"),
                            "subnet.prefix": .public(address.allowedSources?.prefixLength ?? 0),
                        ]
                    )
                } catch {
                    failures.append(Self.failureReason(error))
                    logger.error(
                        "Remote listener could not start on an address",
                        ["address": .private(address.address), "port": .public(blueprint.port), "error.type": .type(of: error)]
                    )
                }
            }
            // `stop` ran while a server was starting: nothing it started may outlive it.
            if self.blueprint == nil {
                let running = servers
                servers = [:]
                for task in running.values { task.cancel() }
            }
        } while reconcileAgain
        if servers.isEmpty { withdraw() } else if let blueprint { advertise(identity: blueprint.identity, port: blueprint.port) }
        return failures
    }

    /// The start error's `reason` when another process (a second Trail on this Mac) holds the port.
    static let portInUseReason = "port_in_use"

    /// Why a server did not start on an address, for the start error's `reason`.
    static func failureReason(_ error: any Error) -> String {
        if let error = error as? IOError, error.errnoCode == EADDRINUSE { return portInUseReason }
        return String(describing: type(of: error))
    }

    private func startServer(on address: RemoteListenAddress, blueprint: Blueprint) async throws {
        let (started, continuation) = AsyncStream<Result<Void, any Error>>.makeStream()
        let run = try blueprint.makeServer(address) { continuation.yield(.success(())) }
        let logger = logger
        let task = Task {
            do {
                try await run()
            } catch is CancellationError {
                logger.debug("Remote listener stopped on an address", ["address": .private(address.address)])
            } catch {
                logger.error(
                    "Remote listener ended with an error",
                    ["address": .private(address.address), "error.type": .type(of: error)]
                )
                continuation.yield(.failure(error))
            }
            continuation.finish()
            await self.serverEnded(address)
        }
        for await result in started {
            switch result {
            case .success:
                servers[address] = task
                return
            case let .failure(error):
                throw error
            }
        }
        throw TrailError(code: .hostTransportUnavailable, message: "The remote listener did not start.", retryable: true)
    }

    /// A server that ended on its own (its address went away under it) leaves the table, so the
    /// next network change may start it again.
    private func serverEnded(_ address: RemoteListenAddress) {
        guard let task = servers[address], task.isCancelled == false else { return }
        servers.removeValue(forKey: address)
        if servers.isEmpty { withdraw() }
    }

    private func advertise(identity: DaemonRemoteIdentity, port: Int) {
        guard !advertised else { return }
        do {
            let version = ProtocolVersion.current
            let announcement = RemoteBonjourAdvertiser.Announcement(
                name: serviceName,
                port: port,
                daemonID: identity.daemonID,
                fingerprint: try identity.fingerprint,
                protocolVersion: "\(version.major).\(version.minor)",
                nearbyPairing: nearbyPairingAvailable
            )
            self.announcement = announcement
            advertiser.advertise(announcement)
            advertised = true
        } catch {
            // The listener still serves addresses typed in or from the QR; only discovery is lost.
            logger.error(
                "Remote listener could not be announced",
                ["error.type": .type(of: error)]
            )
        }
    }

    private func withdraw() {
        guard advertised else { return }
        advertiser.withdraw()
        advertised = false
        announcement = nil
    }

    /// Updates the `np` entry of the live announcement; the next one starts from the new value.
    func setNearbyPairingAvailable(_ available: Bool) {
        guard available != nearbyPairingAvailable else { return }
        nearbyPairingAvailable = available
        guard advertised, var current = announcement else { return }
        current.nearbyPairing = available
        announcement = current
        advertiser.update(current)
    }

    private static func caller(
        of channel: any Channel,
        service: RemoteAccessService,
        logger: TrailLogger
    ) async -> DaemonRemoteRequest.Caller {
        let source = channel.remoteAddress?.ipAddress
        do {
            guard let certificate = try await channel.nioSSL_peerCertificate().get() else {
                return .init(client: nil, sourceAddress: source)
            }
            // TLS already checked the dates; this refuses a certificate valid for longer than
            // the daemon issues (one from before certificates were short).
            guard DaemonRemoteIdentity.acceptsClientValidity(
                notBefore: Date(timeIntervalSince1970: TimeInterval(certificate.notValidBefore)),
                notAfter: Date(timeIntervalSince1970: TimeInterval(certificate.notValidAfter))
            ) else {
                logger.debug("Remote client certificate outlives the allowed validity; the device pairs again")
                return .init(client: nil, sourceAddress: source)
            }
            let keyInfo = try certificate.extractPublicKey().toSPKIBytes()
            return .init(client: await service.pairedClient(subjectPublicKeyInfoDER: keyInfo), sourceAddress: source)
        } catch {
            logger.debug(
                "Remote client certificate could not be read",
                ["error.type": .type(of: error)]
            )
            return .init(client: nil, sourceAddress: source)
        }
    }
}
#endif
