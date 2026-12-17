import Foundation
import TrailLogging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS
import TrailTools

enum NetworkProxyPipeline {
    static let requestDecoderName = "trail.proxy.http.request-decoder"
    static let responseEncoderName = "trail.proxy.http.response-encoder"
    static let requestHandlerName = "trail.proxy.http.request-handler"
    static let upstreamRequestEncoderName = "trail.proxy.http.upstream-request-encoder"
    static let upstreamResponseDecoderName = "trail.proxy.http.upstream-response-decoder"
    static let upstreamResponseHandlerName = "trail.proxy.http.upstream-response-handler"
    static let downstreamTunnelName = "trail.proxy.raw.downstream"
    static let upstreamTunnelName = "trail.proxy.raw.upstream"

    static func installHTTPServer(
        on channel: Channel,
        group: EventLoopGroup,
        fixedTarget: NetworkProxyTarget?,
        certificateAuthority: NetworkProxyCertificateAuthority,
        clientTLSContext: NIOSSLContext,
        conditionCoordinator: NetworkConditionCoordinator,
        conditionWaitScheduler: NetworkConditionWaitScheduler,
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver] = {
            NetworkDirectDNS.systemNameservers()
        },
        directDNSTimeout: TimeAmount = NetworkDirectDNS.defaultTimeout,
        eventSink: @escaping NetworkProxyEventOffer,
        logger: TrailLogger
    ) -> EventLoopFuture<Void> {
        channel.pipeline.addHandler(
            ByteToMessageHandler(
                HTTPRequestDecoder(
                    leftOverBytesStrategy: .forwardBytes,
                    informationalResponseStrategy: .forward
                )
            ),
            name: requestDecoderName
        ).flatMap {
            channel.pipeline.addHandler(HTTPResponseEncoder(), name: responseEncoderName)
        }.flatMap {
            channel.pipeline.addHandler(
                NetworkProxyRequestHandler(
                    group: group,
                    fixedTarget: fixedTarget,
                    certificateAuthority: certificateAuthority,
                    clientTLSContext: clientTLSContext,
                    conditionCoordinator: conditionCoordinator,
                    conditionWaitScheduler: conditionWaitScheduler,
                    directDNSNameservers: directDNSNameservers,
                    directDNSTimeout: directDNSTimeout,
                    eventSink: eventSink,
                    logger: logger
                ),
                name: requestHandlerName
            )
        }
    }

    static func upgradeCONNECTToTLS(
        context: ChannelHandlerContext,
        target: NetworkProxyTarget,
        group: EventLoopGroup,
        certificateAuthority: NetworkProxyCertificateAuthority,
        clientTLSContext: NIOSSLContext,
        conditionCoordinator: NetworkConditionCoordinator,
        conditionWaitScheduler: NetworkConditionWaitScheduler,
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver],
        directDNSTimeout: TimeAmount,
        eventSink: @escaping NetworkProxyEventOffer,
        logger: TrailLogger,
        flowID: String
    ) {
        do {
            let identity = try certificateAuthority.identity(for: target.host)
            var tlsConfiguration = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(identity.certificate)],
                privateKey: .privateKey(identity.privateKey)
            )
            tlsConfiguration.applicationProtocols = ["http/1.1"]
            let tlsContext = try NIOSSLContext(configuration: tlsConfiguration)
            let tlsHandler = NIOSSLServerHandler(context: tlsContext)
            let pipeline = context.pipeline
            let channel = context.channel

            pipeline.removeHandler(name: requestHandlerName).flatMap {
                pipeline.removeHandler(name: requestDecoderName)
            }.flatMap {
                pipeline.removeHandler(name: responseEncoderName)
            }.flatMap {
                pipeline.addHandler(tlsHandler, name: "trail.proxy.tls.server")
            }.flatMap {
                installHTTPServer(
                    on: channel,
                    group: group,
                    fixedTarget: target,
                    certificateAuthority: certificateAuthority,
                    clientTLSContext: clientTLSContext,
                    conditionCoordinator: conditionCoordinator,
                    conditionWaitScheduler: conditionWaitScheduler,
                    directDNSNameservers: directDNSNameservers,
                    directDNSTimeout: directDNSTimeout,
                    eventSink: eventSink,
                    logger: logger
                )
            }.whenComplete { result in
                switch result {
                case .success:
                    logger.debug("Network proxy installed TLS for a tunnel", ["flow": .id(flowID), "host": .private(target.host)])
                    channel.read()
                case .failure(let error):
                    logger.debug(
                        "Failed to install TLS interception pipeline",
                        ["error.type": .type(of: error)]
                    )
                    emitTLSFailure(
                        error,
                        flowID: flowID,
                        eventSink: eventSink,
                        logger: logger
                    )
                    channel.close(promise: nil)
                }
            }
        } catch {
            logger.debug(
                "Failed to prepare TLS interception identity",
                ["error.type": .type(of: error)]
            )
            emitTLSFailure(error, flowID: flowID, eventSink: eventSink, logger: logger)
            context.channel.close(promise: nil)
        }
    }

    private static func emitTLSFailure(
        _ error: any Error,
        flowID: String,
        eventSink: @escaping NetworkProxyEventOffer,
        logger: TrailLogger
    ) {
        do {
            let event = try NetworkEvent.failure(
                flowID: flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                stage: .tls,
                failureKind: .tls,
                code: String(reflecting: type(of: error)),
                message: String(describing: error)
            )
            eventSink(NetworkProxyObservation(event: event))
        } catch {
            logger.debug(
                "Failed to form TLS interception failure event",
                ["error.type": .type(of: error)]
            )
        }
    }

    static func upgradeHTTPToRawTunnel(
        downstream: Channel,
        upstream: Channel,
        logger: TrailLogger
    ) {
        let downstreamTunnel = NetworkRawTunnelHandler(peer: upstream, logger: logger)
        let upstreamTunnel = NetworkRawTunnelHandler(peer: downstream, logger: logger)

        // Both relays exist before either decoder is removed. A decoder configured with
        // `.forwardBytes` may immediately emit bytes that followed the upgrade handshake,
        // so its peer must already accept raw ByteBuffers and have no HTTP encoder left.
        Task {
            do {
                try await downstream.eventLoop.flatSubmit {
                    downstream.pipeline.addHandler(
                        downstreamTunnel,
                        name: downstreamTunnelName
                    )
                }.get()
                try await upstream.eventLoop.flatSubmit {
                    upstream.pipeline.addHandler(
                        upstreamTunnel,
                        name: upstreamTunnelName
                    )
                }.get()

                try await downstream.eventLoop.flatSubmit {
                    downstream.pipeline.removeHandler(name: responseEncoderName)
                }.get()
                try await upstream.eventLoop.flatSubmit {
                    upstream.pipeline.removeHandler(name: upstreamRequestEncoderName)
                }.get()
                try await downstream.eventLoop.flatSubmit {
                    downstream.pipeline.removeHandler(name: requestHandlerName)
                }.get()
                try await upstream.eventLoop.flatSubmit {
                    upstream.pipeline.removeHandler(name: upstreamResponseHandlerName)
                }.get()

                try await upstream.eventLoop.flatSubmit {
                    upstream.pipeline.removeHandler(name: upstreamResponseDecoderName)
                }.get()
                try await downstream.eventLoop.flatSubmit {
                    downstream.pipeline.removeHandler(name: requestDecoderName)
                }.get()

                try await upstream.eventLoop.submit {
                    upstream.pipeline.fireUserInboundEventTriggered(NetworkRawTunnelStart())
                }.get()
                try await downstream.eventLoop.submit {
                    downstream.pipeline.fireUserInboundEventTriggered(NetworkRawTunnelStart())
                }.get()
            } catch {
                logger.debug(
                    "Failed to install upgraded network proxy tunnel",
                    ["error.type": .type(of: error)]
                )
                upstream.close(promise: nil)
                downstream.close(promise: nil)
            }
        }
    }
}

struct NetworkProxyTarget: Equatable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    var authority: String {
        let defaultPort = scheme == "https" ? 443 : 80
        let renderedHost = host.contains(":") ? "[\(host)]" : host
        return port == defaultPort ? renderedHost : "\(renderedHost):\(port)"
    }

    static func connectAuthority(_ authority: String) throws -> Self {
        let host: String
        let rawPort: Substring?
        if authority.hasPrefix("["), let closing = authority.firstIndex(of: "]") {
            host = String(authority[authority.index(after: authority.startIndex) ..< closing])
            let suffix = authority[authority.index(after: closing)...]
            if suffix.isEmpty {
                rawPort = nil
            } else if suffix.first == ":" {
                rawPort = suffix.dropFirst()
            } else {
                throw NetworkProxyServerError.invalidConnectAuthority
            }
        } else {
            let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw NetworkProxyServerError.invalidConnectAuthority }
            host = String(parts[0])
            rawPort = parts.count == 2 ? parts[1] : nil
        }
        guard validHost(host) else {
            throw NetworkProxyServerError.invalidConnectAuthority
        }
        let port: Int
        if let rawPort {
            guard let parsed = Int(rawPort), (1 ... 65_535).contains(parsed) else {
                throw NetworkProxyServerError.invalidConnectAuthority
            }
            port = parsed
        } else {
            port = 443
        }
        return Self(scheme: "https", host: host, port: port)
    }

    static func absoluteRequest(_ uri: String) throws -> (Self, String, String) {
        guard let components = URLComponents(string: uri),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            throw NetworkProxyServerError.invalidRequestTarget
        }
        guard rawScheme == "http" || rawScheme == "https" else {
            throw NetworkProxyServerError.unsupportedScheme
        }
        let port = components.port ?? (rawScheme == "https" ? 443 : 80)
        var origin = components.percentEncodedPath
        if origin.isEmpty { origin = "/" }
        if let query = components.percentEncodedQuery { origin += "?\(query)" }
        return (
            Self(scheme: rawScheme, host: host, port: port),
            origin,
            uri
        )
    }

    func request(originURI: String) -> String {
        let normalized = originURI.hasPrefix("/") ? originURI : "/\(originURI)"
        return "\(scheme)://\(authority)\(normalized)"
    }

    private static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 255
            && host == host.trimmingCharacters(in: .whitespacesAndNewlines)
            && !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

private final class NetworkProxyRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let group: EventLoopGroup
    private let fixedTarget: NetworkProxyTarget?
    private let certificateAuthority: NetworkProxyCertificateAuthority
    private let clientTLSContext: NIOSSLContext
    private let conditionCoordinator: NetworkConditionCoordinator
    private let conditionWaitScheduler: NetworkConditionWaitScheduler
    private let directDNSNameservers: @Sendable () -> [NetworkDirectDNS.Nameserver]
    private let directDNSTimeout: TimeAmount
    private let eventSink: NetworkProxyEventOffer
    private let logger: TrailLogger

    private var request: PendingRequest?
    private var upstream: Channel?
    private var pendingParts: [HTTPClientRequestPart] = []
    private var pendingConditionWait: NetworkConditionWait?
    /// For an intercepted CONNECT: whether the app finished the TLS handshake with the proxy.
    private var tlsHandshakeCompleted = false

    init(
        group: EventLoopGroup,
        fixedTarget: NetworkProxyTarget?,
        certificateAuthority: NetworkProxyCertificateAuthority,
        clientTLSContext: NIOSSLContext,
        conditionCoordinator: NetworkConditionCoordinator,
        conditionWaitScheduler: NetworkConditionWaitScheduler,
        directDNSNameservers: @escaping @Sendable () -> [NetworkDirectDNS.Nameserver],
        directDNSTimeout: TimeAmount,
        eventSink: @escaping NetworkProxyEventOffer,
        logger: TrailLogger
    ) {
        self.group = group
        self.fixedTarget = fixedTarget
        self.certificateAuthority = certificateAuthority
        self.clientTLSContext = clientTLSContext
        self.conditionCoordinator = conditionCoordinator
        self.conditionWaitScheduler = conditionWaitScheduler
        self.directDNSNameservers = directDNSNameservers
        self.directDNSTimeout = directDNSTimeout
        self.eventSink = eventSink
        self.logger = logger
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { context.read() }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.read()
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            tlsHandshakeCompleted = true
            logger.debug("Network proxy finished the app's TLS handshake", ["flow": .id(fixedTarget == nil ? "plain" : (request?.flowID ?? "tunnel")), "host": .private(fixedTarget?.host ?? "-")])
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        do {
            switch part {
            case .head(let head):
                try receiveHead(head, context: context)
            case .body(let body):
                try receiveBody(body, context: context)
            case .end(let trailers):
                try receiveEnd(trailers, context: context)
            }
        } catch {
            fail(error, stage: .request, context: context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if fixedTarget != nil, request == nil {
            logger.debug(
                "Network proxy tunnel closed with no request",
                ["handshake": .public(tlsHandshakeCompleted), "host": .private(fixedTarget?.host ?? "-")]
            )
        }
        pendingConditionWait?.cancel()
        pendingConditionWait = nil
        if let request, !request.isCONNECT, !request.outcome.isComplete {
            // The app closed its connection before the whole response reached the proxy. Decided
            // on the upstream's loop: the last body part and the end arrive there in one read, so
            // an app closing on its last byte is never taken for a hang-up.
            appHungUp(request, upstream: upstream)
        } else {
            upstream?.close(promise: nil)
        }
        upstream = nil
        context.fireChannelInactive()
    }

    /// Errors of the app's own connection. With a request in flight, the app hung up on it.
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        fail(error, stage: .proxy, appSide: true, context: context)
    }

    private func receiveHead(_ head: HTTPRequestHead, context: ChannelHandlerContext) throws {
        guard request == nil else { throw NetworkProxyServerError.requestAlreadyInFlight }
        if head.method == .CONNECT {
            let target = try NetworkProxyTarget.connectAuthority(head.uri)
            request = PendingRequest.connect(target: target)
            context.read()
            return
        }

        let target: NetworkProxyTarget
        let originURI: String
        let absoluteURL: String
        if let fixedTarget {
            target = fixedTarget
            originURI = head.uri
            absoluteURL = fixedTarget.request(originURI: head.uri)
        } else {
            (target, originURI, absoluteURL) = try NetworkProxyTarget.absoluteRequest(head.uri)
        }
        let flow = PendingRequest.http(
            target: target,
            head: head,
            originURI: originURI,
            absoluteURL: absoluteURL,
            conditioner: conditionCoordinator.admitFlow()
        )
        request = flow
        logger.debug(
            "Network proxy read a request head",
            [
                "flow": .id(flow.flowID),
                "host": .private(target.host),
            ]
        )
        if flow.conditioner?.rejection == nil {
            pendingParts.append(.head(flow.upstreamHead))
            connectUpstream(target: target, context: context)
        } else {
            // Read the request to completion so the immutable request event and any captured body
            // are persisted before this flow is closed by Offline/loss.
            context.read()
        }
    }

    private func receiveBody(_ body: ByteBuffer, context: ChannelHandlerContext) throws {
        guard var request, !request.isCONNECT else {
            throw NetworkProxyServerError.invalidRequestTarget
        }
        request.requestBody.observe(body)
        self.request = request
        if request.conditioner?.rejection != nil {
            context.read()
            return
        }
        let delay = request.conditioner?.reserveUpload(byteCount: body.readableBytes) ?? 0
        request.conditionTiming?.record(.upload, delayNanoseconds: delay)
        forwardOrQueue(
            .body(.byteBuffer(body)),
            afterNanoseconds: delay,
            context: context
        )
    }

    private func receiveEnd(_ trailers: HTTPHeaders?, context: ChannelHandlerContext) throws {
        guard var request else { throw NetworkProxyServerError.invalidRequestTarget }
        if request.isCONNECT {
            logger.debug(
                "Network proxy accepted a tunnel",
                ["flow": .id(request.flowID), "host": .private(request.target.host)]
            )
            var response = HTTPResponseHead(version: .http1_1, status: .ok)
            response.headers.add(name: "content-length", value: "0")
            context.write(wrapOutboundOut(.head(response)), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { result in
                switch result {
                case .success:
                    NetworkProxyPipeline.upgradeCONNECTToTLS(
                        context: context,
                        target: request.target,
                        group: self.group,
                        certificateAuthority: self.certificateAuthority,
                        clientTLSContext: self.clientTLSContext,
                        conditionCoordinator: self.conditionCoordinator,
                        conditionWaitScheduler: self.conditionWaitScheduler,
                        directDNSNameservers: self.directDNSNameservers,
                        directDNSTimeout: self.directDNSTimeout,
                        eventSink: self.eventSink,
                        logger: self.logger,
                        flowID: request.flowID
                    )
                case .failure(let error):
                    self.fail(error, stage: .tls, context: context)
                }
            }
            return
        }

        request.requestEndedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        self.request = request
        logger.debug("Network proxy read a request end", ["flow": .id(request.flowID)])
        emitRequest(request)
        if let rejection = request.conditioner?.rejection {
            emitConditionRejection(rejection, flowID: request.flowID)
            self.request = nil
            context.close(promise: nil)
            return
        }
        // Keep reading after the request: that is how a hang-up (a plain FIN, no error) is seen
        // while the response is still on its way.
        forwardOrQueue(.end(trailers), context: context)
    }

    private func connectUpstream(target: NetworkProxyTarget, context: ChannelHandlerContext) {
        let clientTLSContext = clientTLSContext
        let eventSink = eventSink
        let logger = logger
        let downstream = context.channel
        let flowID = request?.flowID ?? UUID().uuidString.lowercased()
        let startedAtNanoseconds = request?.startedAtNanoseconds
            ?? DispatchTime.now().uptimeNanoseconds
        let allowsUpgrade = request?.allowsUpgrade == true
        let flowConditioner = request?.conditioner
        let conditionTiming = request?.conditionTiming
        let requestURL = request?.absoluteURL
        let outcome = request?.outcome ?? NetworkFlowOutcome()
        let conditionWaitScheduler = conditionWaitScheduler
        // The upstream reads on its own; the response handler pauses it by the volume queued for
        // the app (see `NetworkProxyResponseHandler.enqueue`).
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                let installTLS: EventLoopFuture<Void>
                if target.scheme == "https" {
                    do {
                        let serverHostname = (try? SocketAddress(
                            ipAddress: target.host,
                            port: target.port
                        )) == nil ? target.host : nil
                        let tls = try NIOSSLClientHandler(
                            context: clientTLSContext,
                            serverHostname: serverHostname
                        )
                        installTLS = channel.pipeline.addHandler(tls)
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                } else {
                    installTLS = channel.eventLoop.makeSucceededFuture(())
                }
                return installTLS.flatMap {
                    channel.pipeline.addHandler(
                        HTTPRequestEncoder(),
                        name: NetworkProxyPipeline.upstreamRequestEncoderName
                    )
                }.flatMap {
                    channel.pipeline.addHandler(
                        ByteToMessageHandler(
                            HTTPResponseDecoder(
                                leftOverBytesStrategy: .forwardBytes,
                                informationalResponseStrategy: .forward
                            )
                        ),
                        name: NetworkProxyPipeline.upstreamResponseDecoderName
                    )
                }.flatMap {
                    channel.pipeline.addHandler(
                        NetworkProxyResponseHandler(
                            downstream: downstream,
                            flowID: flowID,
                            startedAtNanoseconds: startedAtNanoseconds,
                            usesTLS: target.scheme == "https",
                            allowsUpgrade: allowsUpgrade,
                            requestURL: requestURL,
                            conditioner: flowConditioner,
                            conditionTiming: conditionTiming,
                            outcome: outcome,
                            conditionWaitScheduler: conditionWaitScheduler,
                            eventSink: eventSink,
                            logger: logger
                        ),
                        name: NetworkProxyPipeline.upstreamResponseHandlerName
                    )
                }
            }

        let connectStartedAt = DispatchTime.now().uptimeNanoseconds
        if NetworkDirectDNS.isLocalOrLiteral(target.host) {
            dialUpstreamHosts(
                bootstrap: bootstrap, hosts: [target.host], index: 0, port: target.port,
                flowID: flowID, connectStartedAt: connectStartedAt, context: context
            )
            return
        }
        let nameservers = directDNSNameservers()
        if nameservers.isEmpty {
            dialUpstreamHosts(
                bootstrap: bootstrap, hosts: [target.host], index: 0, port: target.port,
                flowID: flowID, connectStartedAt: connectStartedAt, context: context
            )
            return
        }
        let eventLoop = context.eventLoop
        let timeout = directDNSTimeout
        let loopBound = NIOLoopBound((context: context, bootstrap: bootstrap), eventLoop: eventLoop)
        Task {
            let addresses = await NetworkDirectDNS.resolveDirectA(
                host: target.host,
                nameservers: nameservers,
                timeout: timeout,
                eventLoop: eventLoop,
                logger: logger
            )
            eventLoop.execute {
                let bound = loopBound.value
                guard bound.context.channel.isActive else { return }
                let hosts = addresses.isEmpty ? [target.host] : addresses
                self.dialUpstreamHosts(
                    bootstrap: bound.bootstrap, hosts: hosts, index: 0, port: target.port,
                    flowID: flowID, connectStartedAt: connectStartedAt, context: bound.context
                )
            }
        }
    }

    private func dialUpstreamHosts(
        bootstrap: ClientBootstrap,
        hosts: [String],
        index: Int,
        port: Int,
        flowID: String,
        connectStartedAt: UInt64,
        context: ChannelHandlerContext
    ) {
        let logger = logger
        let eventLoop = context.eventLoop
        let loopBound = NIOLoopBound((context: context, bootstrap: bootstrap), eventLoop: eventLoop)
        bootstrap.connect(host: hosts[index], port: port).whenComplete { result in
            eventLoop.execute {
                let bound = loopBound.value
                let elapsedMilliseconds = (DispatchTime.now().uptimeNanoseconds - connectStartedAt) / 1_000_000
                switch result {
                case .success(let channel):
                    guard bound.context.channel.isActive else {
                        channel.close(promise: nil)
                        return
                    }
                    logger.debug(
                        "Network proxy connected upstream",
                        ["flow": .id(flowID), "elapsed.ms": .public(Int(elapsedMilliseconds))]
                    )
                    self.upstream = channel
                    let queued = self.pendingParts
                    self.pendingParts.removeAll(keepingCapacity: false)
                    for (index, part) in queued.enumerated() {
                        if index == queued.count - 1 {
                            // Completes on the upstream's loop; the client context is
                            // only touched from its own.
                            channel.writeAndFlush(part).whenComplete { writeResult in
                                eventLoop.execute {
                                    switch writeResult {
                                    case .success:
                                        if self.readsApp { loopBound.value.context.read() }
                                    case .failure(let error):
                                        self.fail(error, stage: .connect, context: loopBound.value.context)
                                    }
                                }
                            }
                        } else {
                            channel.write(part, promise: nil)
                        }
                    }
                    if queued.isEmpty { bound.context.read() }
                case .failure(let error):
                    if index + 1 < hosts.count, bound.context.channel.isActive {
                        self.dialUpstreamHosts(
                            bootstrap: bound.bootstrap, hosts: hosts, index: index + 1, port: port,
                            flowID: flowID, connectStartedAt: connectStartedAt, context: bound.context
                        )
                        return
                    }
                    logger.debug(
                        "Network proxy upstream connect failed",
                        NetworkPOSIXErrno.fields(for: error, base: ["flow": .id(flowID)])
                    )
                    self.fail(error, stage: .connect, context: bound.context)
                }
            }
        }
    }

    /// The app side is read for the request, then on for a hang-up; an upgrade's tunnel instead
    /// requests its own reads once installed, so nothing is read past its request.
    private var readsApp: Bool {
        guard let request else { return true }
        return request.requestEndedAtNanoseconds == nil || !request.allowsUpgrade
    }

    private func forwardOrQueue(
        _ part: HTTPClientRequestPart,
        afterNanoseconds: UInt64 = 0,
        context: ChannelHandlerContext
    ) {
        guard afterNanoseconds > 0 else {
            forwardOrQueueNow(part, context: context)
            return
        }
        let wait = conditionWaitScheduler.schedule(afterNanoseconds, context.eventLoop)
        pendingConditionWait = wait
        wait.future.whenComplete { result in
            self.pendingConditionWait = nil
            guard context.channel.isActive else { return }
            switch result {
            case .success:
                self.forwardOrQueueNow(part, context: context)
            case let .failure(error):
                self.logger.debug(
                    "Network upload pacing failed",
                    [
                        "flow": .private(self.request?.flowID ?? "unknown"),
                        "error.type": .type(of: error),
                    ]
                )
                self.fail(error, stage: .request, context: context)
            }
        }
    }

    private func forwardOrQueueNow(
        _ part: HTTPClientRequestPart,
        context: ChannelHandlerContext
    ) {
        guard let upstream else {
            pendingParts.append(part)
            return
        }
        upstream.writeAndFlush(part).whenComplete { result in
            context.eventLoop.execute {
                switch result {
                case .success:
                    if self.readsApp { context.read() }
                case .failure(let error):
                    self.fail(error, stage: .request, context: context)
                }
            }
        }
    }

    private func emitConditionRejection(
        _ rejection: NetworkConditionRejection,
        flowID: String
    ) {
        do {
            emit(
                try NetworkEvent.failure(
                    flowID: flowID,
                    observedAt: NetworkProxyClock.wallClock(),
                    monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                    stage: .proxy,
                    failureKind: .proxy,
                    code: rejection.code,
                    message: rejection.message
                )
            )
        } catch {
            logger.debug(
                "Failed to form Network condition rejection event",
                [
                    "flow": .id(flowID),
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    private func emitRequest(_ request: PendingRequest) {
        do {
            let capturedBody = request.requestBody.capturedBody(
                contentType: request.contentType,
                contentEncoding: request.headers["content-encoding"]?.first,
                contentDisposition: request.headers["content-disposition"]?.first,
                url: request.absoluteURL
            )
            let event = try NetworkEvent.request(
                flowID: request.flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: request.startedAtNanoseconds,
                method: request.method,
                url: request.absoluteURL,
                headers: request.headers,
                body: try capturedBody?.summary()
            )
            emit(NetworkProxyObservation(event: event, capturedBody: capturedBody))
        } catch {
            logger.debug(
                "Failed to form network request event",
                ["error.type": .type(of: error)]
            )
        }
    }

    private func fail(
        _ error: any Error,
        stage: NetworkFailureStage,
        appSide: Bool = false,
        context: ChannelHandlerContext
    ) {
        defer {
            upstream?.close(promise: nil)
            context.close(promise: nil)
        }
        guard let request, !request.isCONNECT else {
            // No request reached the proxy on this connection. A tunnel the app opened and
            // dropped unused is not a request; a TLS refusal is shown as the app's CONNECT.
            if let fixedTarget, !tlsHandshakeCompleted {
                emitRefusedTunnel(target: fixedTarget, error: error)
            } else {
                logger.debug(
                    "Connection closed before any Network request",
                    [
                        "error.type": .type(of: error),
                        "error": .private(error),
                    ]
                )
            }
            return
        }
        guard request.outcome.claimFailure() else {
            // The response is out, or the flow already reported its failure.
            logger.debug(
                "Connection error after the Network flow ended",
                [
                    "flow": .id(request.flowID),
                    "error.type": .type(of: error),
                    "error": .private(error),
                ]
            )
            return
        }
        let cancelled = appSide
        let stageKind: NetworkFailureKind = switch stage {
        case .tls: .tls
        case .connect: .connection
        case .request, .response: .connection
        case .proxy, .unknown: .proxy
        }
        let kind: NetworkFailureKind = cancelled ? .cancelled : stageKind
        do {
            emit(
                try NetworkEvent.failure(
                    flowID: request.flowID,
                    observedAt: NetworkProxyClock.wallClock(),
                    monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                    stage: cancelled ? .response : stage,
                    failureKind: kind,
                    code: String(reflecting: type(of: error)),
                    message: String(describing: error)
                )
            )
        } catch {
            logger.debug(
                "Failed to form network proxy failure event",
                ["error.type": .type(of: error)]
            )
        }
    }

    private func appHungUp(_ request: PendingRequest, upstream: Channel?) {
        let cancel = {
            defer { upstream?.close(promise: nil) }
            guard request.outcome.claimFailure() else { return }
            do {
                self.emit(
                    try NetworkEvent.failure(
                        flowID: request.flowID,
                        observedAt: NetworkProxyClock.wallClock(),
                        monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                        stage: .response,
                        failureKind: .cancelled,
                        code: String(reflecting: ChannelError.self),
                        message: "The app closed its connection before the response arrived"
                    )
                )
            } catch {
                self.logger.debug(
                    "Failed to form network hang-up event",
                    ["error.type": .type(of: error)]
                )
            }
        }
        if let upstream { upstream.eventLoop.execute(cancel) } else { cancel() }
    }

    /// A handshake the app ended with a TLS alert (as certificate pinning does), not a hang-up.
    private static func isTLSRefusal(_ error: any Error) -> Bool {
        guard case .handshakeFailed = error as? NIOSSLError else { return false }
        return !String(describing: error).contains("EOF")
    }

    /// The handshake ended before a request: the CONNECT the app sent is the only request there
    /// is, so that is what shows. A refusal (a TLS alert, as from certificate pinning) is a TLS
    /// failure; the app closing or resetting mid-handshake (as when a screen drops its image
    /// loads) is a cancellation.
    private func emitRefusedTunnel(target: NetworkProxyTarget, error: any Error) {
        let flowID = UUID().uuidString.lowercased()
        let abandoned = !Self.isTLSRefusal(error)
        do {
            let request = try NetworkEvent.request(
                flowID: flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                method: "CONNECT",
                url: "https://\(target.authority)",
                headers: [:],
                body: nil
            )
            let failure = try NetworkEvent.failure(
                flowID: flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                stage: .tls,
                failureKind: abandoned ? .cancelled : .tls,
                code: String(reflecting: type(of: error)),
                message: String(describing: error)
            )
            emit(request)
            emit(failure)
        } catch {
            logger.debug(
                "Failed to form refused tunnel events",
                ["error.type": .type(of: error)]
            )
        }
    }

    private func emit(_ event: NetworkEvent) {
        eventSink(NetworkProxyObservation(event: event))
    }

    private func emit(_ observation: NetworkProxyObservation) {
        eventSink(observation)
    }
}

private struct PendingRequest {
    let flowID: String
    let target: NetworkProxyTarget
    let isCONNECT: Bool
    let startedAtNanoseconds: UInt64
    let method: String
    let absoluteURL: String
    let headers: [String: [String]]
    let contentType: String?
    let allowsUpgrade: Bool
    let upstreamHead: HTTPRequestHead
    let conditioner: NetworkFlowConditioner?
    let conditionTiming: NetworkConditionTimingRecorder?
    /// Shared with the flow's response handler, which marks it once the response is emitted.
    let outcome = NetworkFlowOutcome()
    var requestBody = NetworkBodyCapture()
    var requestEndedAtNanoseconds: UInt64?

    static func connect(target: NetworkProxyTarget) -> Self {
        Self(
            flowID: UUID().uuidString.lowercased(),
            target: target,
            isCONNECT: true,
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
            method: "CONNECT",
            absoluteURL: "https://\(target.authority)",
            headers: [:],
            contentType: nil,
            allowsUpgrade: false,
            upstreamHead: HTTPRequestHead(version: .http1_1, method: .CONNECT, uri: target.authority),
            conditioner: nil,
            conditionTiming: nil
        )
    }

    static func http(
        target: NetworkProxyTarget,
        head: HTTPRequestHead,
        originURI: String,
        absoluteURL: String,
        conditioner: NetworkFlowConditioner
    ) -> Self {
        var upstreamHead = head
        upstreamHead.uri = originURI
        upstreamHead.headers.remove(name: "proxy-authorization")
        upstreamHead.headers.remove(name: "proxy-connection")
        upstreamHead.headers.replaceOrAdd(name: "host", value: target.authority)
        let allowsUpgrade = head.headers.containsToken(name: "connection", token: "upgrade")
            && head.headers.first(name: "upgrade")?.isEmpty == false
        if !allowsUpgrade {
            upstreamHead.headers.replaceOrAdd(name: "connection", value: "close")
        }
        let startedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        return Self(
            flowID: UUID().uuidString.lowercased(),
            target: target,
            isCONNECT: false,
            startedAtNanoseconds: startedAtNanoseconds,
            method: head.method.rawValue,
            absoluteURL: absoluteURL,
            headers: head.headers.networkEventHeaders,
            contentType: head.headers.first(name: "content-type"),
            allowsUpgrade: allowsUpgrade,
            upstreamHead: upstreamHead,
            conditioner: conditioner,
            conditionTiming: NetworkConditionTimingRecorder(
                startedAtNanoseconds: startedAtNanoseconds
            )
        )
    }
}

private final class NetworkProxyResponseHandler: ChannelInboundHandler, RemovableChannelHandler,
    @unchecked Sendable
{
    typealias InboundIn = HTTPClientResponsePart

    private let downstream: Channel
    private let flowID: String
    private let startedAtNanoseconds: UInt64
    private let usesTLS: Bool
    private let allowsUpgrade: Bool
    private let requestURL: String?
    private let conditioner: NetworkFlowConditioner?
    private let conditionTiming: NetworkConditionTimingRecorder?
    private let conditionWaitScheduler: NetworkConditionWaitScheduler
    private let eventSink: NetworkProxyEventOffer
    private let logger: TrailLogger
    private var head: HTTPResponseHead?
    private var body = NetworkBodyCapture()
    private var pendingConditionWait: NetworkConditionWait?
    private let outcome: NetworkFlowOutcome
    /// Parts on their way to the app, written one at a time and in order: a paced body part
    /// never lets the end overtake it.
    private var outbox: [NetworkProxyOutgoing] = []
    private var waiting = false
    private var queuedBytes = 0
    private var readingPaused = false
    /// Backpressure: the upstream stops reading while this much waits for the app (an app slower
    /// than the server, or a response paced by a network condition).
    static let pauseReadingAtBytes = 512 * 1_024
    static let resumeReadingAtBytes = 128 * 1_024

    init(
        downstream: Channel,
        flowID: String,
        startedAtNanoseconds: UInt64,
        usesTLS: Bool,
        allowsUpgrade: Bool,
        requestURL: String?,
        conditioner: NetworkFlowConditioner?,
        conditionTiming: NetworkConditionTimingRecorder?,
        outcome: NetworkFlowOutcome,
        conditionWaitScheduler: NetworkConditionWaitScheduler,
        eventSink: @escaping NetworkProxyEventOffer,
        logger: TrailLogger
    ) {
        self.outcome = outcome
        self.downstream = downstream
        self.flowID = flowID
        self.startedAtNanoseconds = startedAtNanoseconds
        self.usesTLS = usesTLS
        self.allowsUpgrade = allowsUpgrade
        self.requestURL = requestURL
        self.conditioner = conditioner
        self.conditionTiming = conditionTiming
        self.conditionWaitScheduler = conditionWaitScheduler
        self.eventSink = eventSink
        self.logger = logger
    }

    func channelInactive(context: ChannelHandlerContext) {
        // Once the whole response is here, a paced tail keeps its schedule after the server left.
        if !outcome.isComplete {
            pendingConditionWait?.cancel()
            pendingConditionWait = nil
        }
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(var responseHead):
            head = responseHead
            let upgrading = responseHead.status == .switchingProtocols && allowsUpgrade
            if upgrading {
                // The raw tunnel takes over after the end and expects reads it requests itself;
                // bytes read before it is installed would reach the HTTP decoder.
                setReading(false, context: context)
            } else {
                responseHead.headers.replaceOrAdd(name: "connection", value: "close")
            }
            let roundTripDelay = conditioner?.reserveRoundTrip() ?? 0
            conditionTiming?.record(.wait, delayNanoseconds: roundTripDelay)
            enqueue(.part(.head(responseHead), delay: roundTripDelay, bytes: 0), context: context)
        case .body(let buffer):
            body.observe(buffer)
            let downloadDelay = conditioner?.reserveDownload(byteCount: buffer.readableBytes) ?? 0
            conditionTiming?.record(.download, delayNanoseconds: downloadDelay)
            enqueue(
                .part(.body(.byteBuffer(buffer)), delay: downloadDelay, bytes: buffer.readableBytes),
                context: context
            )
        case .end(let trailers):
            // Complete once the whole response is here, before its tail reaches the app: an app
            // closes as soon as its last byte arrives, and that must not race the flow into a
            // cancellation.
            emitCompletion()
            let upgrading = head?.status == .switchingProtocols && allowsUpgrade
            enqueue(upgrading ? .upgrade(trailers) : .finish(trailers), context: context)
        }
    }

    private func enqueue(_ outgoing: NetworkProxyOutgoing, context: ChannelHandlerContext) {
        outbox.append(outgoing)
        queuedBytes += outgoing.bytes
        if !readingPaused, queuedBytes >= Self.pauseReadingAtBytes {
            setReading(false, context: context)
        }
        pump(context: context)
    }

    /// Writes queued parts in order. Parts without a condition delay go out back to back (the
    /// channel keeps their order); a delayed part holds everything behind it until its time.
    private func pump(context: ChannelHandlerContext) {
        while !waiting, let outgoing = outbox.first {
            switch outgoing {
            case let .part(part, delay, bytes):
                if delay > 0 {
                    waiting = true
                    outbox[0] = .part(part, delay: 0, bytes: bytes)
                    after(delay, context: context) {
                        self.waiting = false
                        self.pump(context: context)
                    }
                    return
                }
                outbox.removeFirst()
                downstream.writeAndFlush(part).whenComplete { result in
                    context.eventLoop.execute {
                        switch result {
                        case .success:
                            self.queuedBytes -= bytes
                            if self.readingPaused, self.queuedBytes <= Self.resumeReadingAtBytes,
                               self.head?.status != .switchingProtocols || !self.allowsUpgrade
                            {
                                self.setReading(true, context: context)
                            }
                        case let .failure(error):
                            self.fail(error, appGone: true, context: context)
                        }
                    }
                }
            case let .finish(trailers):
                outbox.removeFirst()
                downstream.writeAndFlush(HTTPServerResponsePart.end(trailers)).whenComplete { _ in
                    self.downstream.close(promise: nil)
                }
                context.close(promise: nil)
                return
            case let .upgrade(trailers):
                outbox.removeFirst()
                let upstreamChannel = context.channel
                downstream.writeAndFlush(HTTPServerResponsePart.end(trailers)).whenComplete { result in
                    switch result {
                    case .success:
                        NetworkProxyPipeline.upgradeHTTPToRawTunnel(
                            downstream: self.downstream,
                            upstream: upstreamChannel,
                            logger: self.logger
                        )
                    case .failure(let error):
                        upstreamChannel.eventLoop.execute {
                            self.errorCaught(context: context, error: error)
                        }
                    }
                }
                return
            }
        }
    }

    private func setReading(_ reading: Bool, context: ChannelHandlerContext) {
        readingPaused = !reading
        do {
            try context.channel.syncOptions?.setOption(ChannelOptions.autoRead, value: reading)
        } catch {
            logger.debug(
                "Failed to change upstream reading",
                [
                    "flow": .id(flowID),
                    "reading": .public(reading),
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        fail(error, appGone: false, context: context)
    }

    /// `appGone`: writing the response to the app failed, so the app left mid-response.
    private func fail(_ error: any Error, appGone: Bool, context: ChannelHandlerContext) {
        // A server closing after the whole response arrived (often without close_notify) ends
        // only the upstream: the queued tail still goes to the app, which `.finish` then closes.
        let tailStillOwed = !appGone && outcome.isComplete
        defer {
            if !tailStillOwed { downstream.close(promise: nil) }
            context.close(promise: nil)
        }
        guard outcome.claimFailure() else {
            logger.debug(
                "Upstream error after the Network flow ended",
                [
                    "flow": .id(flowID),
                    "error.type": .type(of: error),
                    "error": .private(error),
                ]
            )
            return
        }
        let tlsFailure = usesTLS && head == nil
        do {
            emit(
                try NetworkEvent.failure(
                    flowID: flowID,
                    observedAt: NetworkProxyClock.wallClock(),
                    monotonicNanoseconds: DispatchTime.now().uptimeNanoseconds,
                    stage: tlsFailure && !appGone ? .tls : .response,
                    failureKind: appGone ? .cancelled : tlsFailure ? .tls : .connection,
                    code: String(reflecting: type(of: error)),
                    message: String(describing: error)
                )
            )
        } catch {
            logger.debug(
                "Failed to form network response failure event",
                ["error.type": .type(of: error)]
            )
        }
    }

    /// Runs `body` once the condition's delay has passed, unless either side is gone by then.
    private func after(_ delay: UInt64, context: ChannelHandlerContext, _ body: @escaping () -> Void) {
        guard delay > 0 else {
            body()
            return
        }
        let wait = conditionWaitScheduler.schedule(delay, context.eventLoop)
        pendingConditionWait = wait
        wait.future.whenComplete { result in
            self.pendingConditionWait = nil
            guard self.downstream.isActive else { return }
            switch result {
            case .success:
                body()
            case let .failure(error):
                self.logger.debug(
                    "Network response pacing failed",
                    [
                        "flow": .id(self.flowID),
                        "error.type": .type(of: error),
                    ]
                )
                self.errorCaught(context: context, error: error)
            }
        }
    }

    private func emitCompletion() {
        guard let head else { return }
        let endedAt = DispatchTime.now().uptimeNanoseconds
        do {
            let capturedBody = body.capturedBody(
                contentType: head.headers.first(name: "content-type"),
                contentEncoding: head.headers.first(name: "content-encoding"),
                contentDisposition: head.headers.first(name: "content-disposition"),
                url: requestURL
            )
            let response = try NetworkEvent.response(
                flowID: flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: endedAt,
                status: Int(head.status.code),
                statusText: head.status.reasonPhrase,
                headers: head.headers.networkEventHeaders,
                body: try capturedBody?.summary()
            )
            let totalMilliseconds = Double(endedAt - startedAtNanoseconds) / 1_000_000
            let timing = try NetworkEvent.timing(
                flowID: flowID,
                observedAt: NetworkProxyClock.wallClock(),
                monotonicNanoseconds: endedAt,
                timing: try NetworkTiming(
                    totalMilliseconds: totalMilliseconds,
                    phases: try conditionTiming?.phases() ?? []
                )
            )
            outcome.markComplete()
            emit(NetworkProxyObservation(event: response, capturedBody: capturedBody))
            emit(timing)
        } catch {
            logger.debug(
                "Failed to form network response events",
                ["error.type": .type(of: error)]
            )
        }
    }

    private func emit(_ event: NetworkEvent) {
        eventSink(NetworkProxyObservation(event: event))
    }

    private func emit(_ observation: NetworkProxyObservation) {
        eventSink(observation)
    }
}

private enum NetworkProxyOutgoing {
    case part(HTTPServerResponsePart, delay: UInt64, bytes: Int)
    case finish(HTTPHeaders?)
    case upgrade(HTTPHeaders?)

    var bytes: Int {
        if case let .part(_, _, bytes) = self { bytes } else { 0 }
    }
}

/// How a flow ended, shared by its app side and its upstream side (each runs on its own event
/// loop). After the response and timing are emitted, connection errors (an app or server closing
/// TLS without close_notify) belong to the connection, not the flow: reported as failures they
/// marked finished requests as failed. Before that, only the first failure is the flow's; the
/// echoes of the same teardown on the other side go to the debug log.
final class NetworkFlowOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var complete = false
    private var failed = false

    var isComplete: Bool { lock.withLock { complete } }

    func markComplete() { lock.withLock { complete = true } }

    /// True for the one failure the flow reports.
    func claimFailure() -> Bool {
        lock.withLock {
            guard !complete, !failed else { return false }
            failed = true
            return true
        }
    }
}

private enum NetworkProxyClock {
    static func wallClock() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

private extension HTTPHeaders {
    func containsToken(name: String, token: String) -> Bool {
        self[name].contains { value in
            value.split(separator: ",").contains { candidate in
                candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(token) == .orderedSame
            }
        }
    }

    var networkEventHeaders: [String: [String]] {
        var result: [String: [String]] = [:]
        for (name, value) in self {
            result[name.lowercased(), default: []].append(value)
        }
        return result
    }
}
