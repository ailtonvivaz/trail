#if !os(Windows)
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdWebSocket
import Logging
import OpenAPIHummingbird
import TrailRuntime

private enum DaemonHostTransportControlEvent: Sendable {
    case listening
    case startupFailed(TrailError)
    case shutdownRequested(Task<DaemonShutdownResult, Never>)
}

private enum DaemonHostTransportTaskOutcome: Sendable {
    case listenerStopped
    case shutdownComplete
}

private enum DaemonScreenStreamInboundControl: Sendable {
    case text(String)
    case binary
}

actor DaemonObservationTransportOpenGate {
    private enum State: Sendable {
        case waiting
        case opened
        case terminated
    }

    private var state: State = .waiting
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func waitUntilOpened() async -> Bool {
        switch state {
        case .opened:
            return true
        case .terminated:
            return false
        case .waiting:
            return await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    func open() {
        guard case .waiting = state else { return }
        state = .opened
        resumeWaiters(with: true)
    }

    func terminate() {
        guard case .terminated = state else {
            state = .terminated
            resumeWaiters(with: false)
            return
        }
    }

    private func resumeWaiters(with result: Bool) {
        let accepted = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in accepted { waiter.resume(returning: result) }
    }
}

extension DaemonHostTransport {
    /// What Trail's own WebSocket routes say. Hummingbird's logger carries its request metadata
    /// and no notion of a private value; these lines name their connection themselves.
    static let webSocketLogger = TrailLogger(.daemon, "transport.websocket")

    static func runAvailableHostTransport(
        application: DaemonApplication,
        token: DaemonBearerToken,
        port: Int,
        maximumWebSocketMessageBytes: Int,
        logger: TrailLogger,
        terminationRequests: AsyncStream<DaemonTerminationRequest>?,
        onListening: @escaping @Sendable (Int) async throws -> Void,
        onShutdownRequested: @escaping @Sendable () async -> Void,
        remoteAccess: RemoteAccessService? = nil
    ) async throws {
        let requestGuard = DaemonRequestGuard(
            bearerToken: token,
            logger: logger
        )
        let (controlEvents, controlContinuation) = AsyncStream<DaemonHostTransportControlEvent>
            .makeStream(bufferingPolicy: .bufferingNewest(8))
        let shutdownResponseBarrier = DaemonShutdownResponseBarrier { shutdownTask in
            controlContinuation.yield(.shutdownRequested(shutdownTask))
        }

        let handler = DaemonOpenAPIHandler(
            application: application,
            shutdownObserver: { shutdownTask in
                await shutdownResponseBarrier.register(shutdownTask)
            },
            remoteAccess: remoteAccess
        )
        let restRouter = Router(context: BasicRequestContext.self)
        restRouter.add(middleware: DaemonShutdownResponseMiddleware(
            barrier: shutdownResponseBarrier
        ))
        restRouter.add(middleware: DaemonCallerCancellationMiddleware())
        restRouter.add(middleware: DaemonCallConfirmationMiddleware())
        try handler.registerHandlers(on: restRouter, middlewares: [requestGuard])

        let webSocketRouter = Router(context: BasicWebSocketRequestContext.self)
        webSocketRouter.ws(
            "/v0/session-holds",
            shouldUpgrade: { request, context in
                do {
                    let selectedVersion = try await requestGuard.authorize(
                        request: request.head
                    )
                    var responseHeaders: HTTPFields = [:]
                    responseHeaders[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(
                        for: selectedVersion
                    )
                    return .upgrade(responseHeaders)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "WebSocket upgrade rejected at the daemon request guard",
                        [
                            "error.type": .type(of: error),
                        ]
                    )
                    return .dontUpgrade
                }
            },
            onUpgrade: { inbound, outbound, context in
                let connectionID = "ws-\(UUID().uuidString.lowercased())"
                let selectedVersion: ProtocolVersion
                do {
                    selectedVersion = try await requestGuard.authorize(
                        request: context.request.head
                    )
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Authorized WebSocket upgrade lost its request policy",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    return
                }

                let wireSession: DaemonSessionHoldWireSession
                do {
                    wireSession = try DaemonSessionHoldWireSession(
                        application: application,
                        connectionID: connectionID,
                        selectedProtocolVersion: selectedVersion,
                        clientName: DaemonWireHeaders.clientName(in: context.request.head),
                        maxMessageBytes: maximumWebSocketMessageBytes,
                        logger: DaemonHostTransport.webSocketLogger
                    )
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "WebSocket Session hold initialization failed",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    return
                }

                do {
                    for try await message in inbound.messages(
                        maxSize: maximumWebSocketMessageBytes
                    ) {
                        let response: DaemonSessionHoldWireResponse?
                        switch message {
                        case let .text(text):
                            response = try await wireSession.receiveText(text)
                        case .binary:
                            response = try await wireSession.receiveBinary()
                        }
                        guard let response else { return }
                        try await outbound.write(.text(response.text))
                        if response.terminal { return }
                    }
                    _ = await wireSession.disconnect()
                } catch is CancellationError {
                    _ = await wireSession.cancel()
                    DaemonHostTransport.webSocketLogger.debug(
                        "WebSocket Session hold handler was cancelled",
                        ["connection": .id(connectionID)]
                    )
                } catch {
                    _ = await wireSession.disconnect()
                    DaemonHostTransport.webSocketLogger.debug(
                        "WebSocket Session hold transport ended with an error",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                }
            }
        )

        webSocketRouter.ws(
            "/v0/log-follows",
            shouldUpgrade: { request, context in
                do {
                    let selectedVersion = try await requestGuard.authorize(request: request.head)
                    var responseHeaders: HTTPFields = [:]
                    responseHeaders[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(
                        for: selectedVersion
                    )
                    return .upgrade(responseHeaders)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Log follow WebSocket upgrade rejected at the daemon request guard",
                        ["error.type": .type(of: error)]
                    )
                    return .dontUpgrade
                }
            },
            onUpgrade: { inbound, outbound, context in
                let connectionID = "logs-ws-\(UUID().uuidString.lowercased())"
                let wire: DaemonLogFollowWireSession
                do {
                    let selectedVersion = try await requestGuard.authorize(
                        request: context.request.head
                    )
                    wire = try DaemonLogFollowWireSession(
                        application: application,
                        connectionID: connectionID,
                        selectedProtocolVersion: selectedVersion,
                        clientName: DaemonWireHeaders.clientName(in: context.request.head),
                        maximumMessageBytes: maximumWebSocketMessageBytes,
                        logger: DaemonHostTransport.webSocketLogger
                    )
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Log follow WebSocket initialization failed",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    return
                }

                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for try await message in inbound.messages(
                                maxSize: maximumWebSocketMessageBytes
                            ) {
                                switch message {
                                case let .text(text):
                                    await wire.receiveText(text)
                                case .binary:
                                    await wire.receiveBinary()
                                }
                            }
                            await wire.disconnect()
                        }
                        group.addTask {
                            for try await response in wire.outbound {
                                try await outbound.write(.text(response.text))
                                if response.terminal { return }
                            }
                        }
                        _ = try await group.next()
                        group.cancelAll()
                        while try await group.next() != nil {}
                    }
                    await wire.disconnect()
                } catch is CancellationError {
                    await wire.cancel()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Log follow WebSocket handler was cancelled",
                        ["connection": .id(connectionID)]
                    )
                } catch {
                    await wire.disconnect()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Log follow WebSocket transport ended with an error",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                }
            }
        )

        registerObservationChannelRoute(
            on: webSocketRouter,
            application: application,
            requestGuard: requestGuard,
            maximumWebSocketMessageBytes: maximumWebSocketMessageBytes
        )

        webSocketRouter.ws(
            "/v0/network-events",
            shouldUpgrade: { request, context in
                do {
                    let selectedVersion = try await requestGuard.authorize(request: request.head)
                    try DaemonNetworkEventWireProtocol.validate(selectedVersion)
                    var responseHeaders: HTTPFields = [:]
                    responseHeaders[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(
                        for: selectedVersion
                    )
                    return .upgrade(responseHeaders)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Network event WebSocket upgrade rejected",
                        ["error.type": .type(of: error)]
                    )
                    return .dontUpgrade
                }
            },
            onUpgrade: { inbound, outbound, context in
                let connectionID = "network-ws-\(UUID().uuidString.lowercased())"
                var wireSession: DaemonNetworkEventWireSession?
                do {
                    let selectedVersion = try await requestGuard.authorize(
                        request: context.request.head
                    )
                    let wire = try DaemonNetworkEventWireSession(
                        application: application,
                        connectionID: connectionID,
                        selectedVersion: selectedVersion,
                        clientName: DaemonWireHeaders.clientName(in: context.request.head),
                        maximumMessageBytes: maximumWebSocketMessageBytes,
                        logger: DaemonHostTransport.webSocketLogger
                    )
                    wireSession = wire
                    let sequencer = DaemonNetworkEventOutboundSequencer { text in
                        try await outbound.write(.text(text))
                    }
                    let openGate = DaemonObservationTransportOpenGate()
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            do {
                                for try await message in inbound.messages(
                                    maxSize: maximumWebSocketMessageBytes
                                ) {
                                    let response: DaemonNetworkEventWireResponse?
                                    switch message {
                                    case let .text(text):
                                        response = try await wire.receiveText(text)
                                    case .binary:
                                        response = try await wire.receiveBinary()
                                    }
                                    if let response {
                                        guard try await sequencer.send(response), !response.terminal else {
                                            await openGate.terminate()
                                            return
                                        }
                                        await openGate.open()
                                    }
                                }
                                await wire.disconnect()
                                await openGate.terminate()
                            } catch {
                                await openGate.terminate()
                                throw error
                            }
                        }
                        group.addTask {
                            guard await openGate.waitUntilOpened() else { return }
                            while let response = try await wire.nextEvent() {
                                guard try await sequencer.send(response), !response.terminal else {
                                    return
                                }
                            }
                        }
                        _ = try await group.next()
                        group.cancelAll()
                        try await group.waitForAll()
                    }
                    await sequencer.finish()
                } catch is CancellationError {
                    await wireSession?.cancel()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Network event WebSocket handler was cancelled",
                        ["connection": .id(connectionID)]
                    )
                } catch {
                    await wireSession?.disconnect()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Network event WebSocket transport ended with an error",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                }
            }
        )

        registerScreenStreamRoute(
            on: webSocketRouter,
            application: application,
            requestGuard: requestGuard,
            maximumWebSocketMessageBytes: maximumWebSocketMessageBytes,
            resolveCaller: { _ in nil },
            connections: nil
        )

        let hummingbirdApplication = Application(
            router: restRouter,
            server: .http1WebSocketUpgrade(
                webSocketRouter: webSocketRouter,
                configuration: .init(
                    ws: .init(
                        maxFrameSize: maximumWebSocketMessageBytes,
                        autoPing: .disabled,
                        validateUTF8: true
                    )
                )
            ),
            configuration: .init(
                address: .hostname("127.0.0.1", port: port),
                serverName: "Trail"
            ),
            onServerRunning: { channel in
                guard let listeningPort = channel.localAddress?.port else {
                    controlContinuation.yield(.startupFailed(TrailError(
                        code: .hostTransportUnavailable,
                        message: "The daemon listener did not expose its bound port.",
                        retryable: true
                    )))
                    return
                }
                do {
                    try await requestGuard.configure(listeningPort: listeningPort)
                    try await onListening(listeningPort)
                    controlContinuation.yield(.listening)
                } catch {
                    logger.error(
                        "Daemon listener setup failed after binding loopback",
                        [
                            "error.type": .type(of: error),
                        ]
                    )
                    controlContinuation.yield(.startupFailed(publicTransportError(error)))
                }
            },
            // swift-websocket includes the first payload bytes in trace descriptions.
            // Keep trace disabled for the stack even when a caller enables it globally.
            logger: daemonWebSocketSafeLogger(Logging.Logger(label: "hummingbird"))
        )

        defer { controlContinuation.finish() }
        // A process signal joins the endpoint's shutdown path; only the first one matters.
        let terminationRelay = terminationRequests.map { requests in
            Task {
                for await request in requests {
                    logger.info(
                        "Daemon termination requested by process signal",
                        ["signal": .private(request.signal)]
                    )
                    controlContinuation.yield(.shutdownRequested(await application.beginShutdown()))
                    return
                }
            }
        }
        defer { terminationRelay?.cancel() }
        do {
            try await withThrowingTaskGroup(of: DaemonHostTransportTaskOutcome.self) { group in
                group.addTask {
                    // Signals belong to `terminationRequests`: Hummingbird's own graceful
                    // shutdown would quiesce the listener before the Runtime drains.
                    try await hummingbirdApplication.runService(gracefulShutdownSignals: [])
                    return .listenerStopped
                }
                group.addTask {
                    for await event in controlEvents {
                        switch event {
                        case .listening:
                            continue
                        case let .startupFailed(error):
                            throw error
                        case let .shutdownRequested(shutdownTask):
                            _ = await shutdownTask.value
                            return .shutdownComplete
                        }
                    }
                    throw CancellationError()
                }

                guard let outcome = try await group.next() else {
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "The daemon host transport stopped unexpectedly.",
                        retryable: true
                    )
                }
                switch outcome {
                case .shutdownComplete:
                    group.cancelAll()
                case .listenerStopped:
                    group.cancelAll()
                    let shutdownTask = await application.beginShutdown()
                    _ = await shutdownTask.value
                }
            }
            // The structured group has now awaited the cancelled listener. Only after the
            // listener is gone may the composition root remove registry/token and release lock.
            await onShutdownRequested()
        } catch {
            logger.error(
                "Daemon host transport failed before orderly shutdown",
                [
                    "error.type": .type(of: error),
                    "error": .error(error),
                ]
            )
            let shutdownTask = await application.beginShutdown()
            _ = await shutdownTask.value
            // The throwing task-group scope has already drained its listener child here.
            await onShutdownRequested()
            throw publicTransportError(error)
        }
    }

    private static func publicTransportError(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The daemon host transport was cancelled."
            )
        }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "The daemon host transport stopped unexpectedly.",
            retryable: true,
            causes: [.internal]
        )
    }

}

/// Prevents the WebSocket dependency's frame trace from logging H.264 payload bytes.
func daemonWebSocketSafeLogger(_ logger: Logging.Logger) -> Logging.Logger {
    var logger = logger
    if logger.logLevel == .trace {
        logger.logLevel = .debug
    }
    return logger
}

extension DaemonHostTransport {
    /// `/v0/observations`: every observation topic multiplexed on one connection, on the loopback
    /// listener and on Trail Remote's listener alike. The daemon sends `observe.welcome` right
    /// after the upgrade; one task reads client messages and one writes the connection's single
    /// outbound queue. `resolveCaller` names the remote client a connection belongs to (nil on
    /// loopback): a remote connection only sees the topics the remote policy allows and is always
    /// the `remote` client kind; `connections` lets a revocation close it.
    static func registerObservationChannelRoute<Context: WebSocketRequestContext>(
        on router: Router<Context>,
        application: DaemonApplication,
        requestGuard: DaemonRequestGuard,
        resolveCaller: @escaping @Sendable (Context) async -> DaemonRemoteRequest.Caller? = { _ in nil },
        connections: RemoteConnectionRegistry? = nil,
        maximumWebSocketMessageBytes: Int
    ) {
        router.ws(
            "/v0/observations",
            shouldUpgrade: { request, context in
                let caller = await resolveCaller(context)
                return await DaemonRemoteRequest.$caller.withValue(caller) {
                do {
                    let selected = try await requestGuard.authorize(request: request.head)
                    try DaemonObservationChannelProtocol.validate(selected)
                    var headers: HTTPFields = [:]
                    headers[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(for: selected)
                    return .upgrade(headers)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Observation channel WebSocket upgrade rejected",
                        ["error.type": .type(of: error)]
                    )
                    return .dontUpgrade
                }
                }
            },
            onUpgrade: { inbound, outbound, context in
                let caller = await resolveCaller(context.requestContext)
                try await DaemonRemoteRequest.$caller.withValue(caller) {
                try await RemoteConnectionRegistry.track(connections, caller: caller) {
                let connectionID = "observations-ws-\(UUID().uuidString.lowercased())"
                var wire: DaemonObservationChannelWireSession?
                do {
                    let selected = try await requestGuard.authorize(request: context.request.head)
                    let channel = application.observationChannel()
                    let session = try DaemonObservationChannelWireSession(
                        context: caller == nil
                            ? channel
                            : channel.restricted(to: RemoteRequestSecurityPolicy.pairedObservationTopics),
                        selectedVersion: selected,
                        maximumMessageBytes: maximumWebSocketMessageBytes,
                        connectionID: connectionID,
                        // Through Trail Remote's listener the daemon names the client itself.
                        forcedClientKind: caller == nil ? nil : SessionClientKind.remote.rawValue,
                        // A per-device topic outlives the device's power state (a stopped device is an
                        // `unavailable` reading, not a refused subscription), so a canonical id is
                        // taken as is. Any other selector (`@started`, a name, a reference) resolves
                        // as on the REST routes, so every spelling lands on one shared observation.
                        resolveDevice: { selector in
                            if let canonical = DeviceID(rawValue: selector) { return canonical }
                            return try await application.resolveDeviceSelector(selector)
                        },
                        logger: DaemonHostTransport.webSocketLogger
                    )
                    wire = session
                    await session.start()
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for try await message in inbound.messages(
                                maxSize: maximumWebSocketMessageBytes
                            ) {
                                switch message {
                                case let .text(text): await session.receiveText(text)
                                case .binary: await session.receiveBinary()
                                }
                            }
                            await session.disconnect()
                        }
                        group.addTask {
                            while let message = await session.outbox.next() {
                                try await outbound.write(.text(message.text))
                                if message.terminal { return }
                            }
                        }
                        _ = try await group.next()
                        group.cancelAll()
                        // Wakes the writer if it waits on an empty queue.
                        await session.disconnect()
                        try await group.waitForAll()
                    }
                    await session.disconnect()
                } catch is CancellationError {
                    await wire?.disconnect()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Observation channel WebSocket handler was cancelled",
                        ["connection": .id(connectionID)]
                    )
                } catch {
                    await wire?.disconnect()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Observation channel WebSocket transport failed",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                }
                }
                }
            }
        )
    }
}

#endif

extension DaemonHostTransport {
    /// The live screen stream, on the loopback listener and on Trail Remote's listener alike.
    /// `resolveCaller` names the remote client a connection belongs to (nil on loopback);
    /// `connections` lets a revocation close a remote client's open streams.
    static func registerScreenStreamRoute<Context: WebSocketRequestContext>(
        on webSocketRouter: Router<Context>,
        application: DaemonApplication,
        requestGuard: DaemonRequestGuard,
        maximumWebSocketMessageBytes: Int,
        resolveCaller: @escaping @Sendable (Context) async -> DaemonRemoteRequest.Caller?,
        connections: RemoteConnectionRegistry?
    ) {
        webSocketRouter.ws(
            "/v0/screen-streams",
            shouldUpgrade: { request, context in
                let caller = await resolveCaller(context)
                return await DaemonRemoteRequest.$caller.withValue(caller) {
                do {
                    let selectedVersion = try await requestGuard.authorize(
                        request: request.head
                    )
                    try DaemonScreenStreamWireProtocol.validate(selectedVersion)
                    var responseHeaders: HTTPFields = [:]
                    responseHeaders[DaemonWireHeaders.protocolVersion] = DaemonWireProtocol.text(
                        for: selectedVersion
                    )
                    return .upgrade(responseHeaders)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Screen stream WebSocket upgrade rejected at the daemon request guard",
                        [
                            "error.type": .type(of: error),
                        ]
                    )
                    return .dontUpgrade
                }
                }
            },
            onUpgrade: { inbound, outbound, context in
                let caller = await resolveCaller(context.requestContext)
                try await DaemonRemoteRequest.$caller.withValue(caller) {
                    try await RemoteConnectionRegistry.track(connections, caller: caller) {
                let connectionID = "stream-ws-\(UUID().uuidString.lowercased())"
                let selectedVersion: ProtocolVersion
                do {
                    selectedVersion = try await requestGuard.authorize(
                        request: context.request.head
                    )
                    try DaemonScreenStreamWireProtocol.validate(selectedVersion)
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Authorized screen stream WebSocket upgrade lost its request policy",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    return
                }

                let mailbox = DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>(
                    capacity: 1,
                    maximumBufferedBytes: ScreenStreamLimits.maximumMailboxBytes,
                    maximumElementBytes: 2 * (
                        ScreenStreamLimits.maximumPayloadBytes
                            + ScreenStreamWireCodec.headerLength
                    ),
                    byteCount: { message in
                        switch message {
                        case let .text(text, _): return text.utf8.count
                        case let .binary(segments): return segments.byteCount
                        case let .binarySynchronizationPoint(configuration, keyframe):
                            let total = configuration.byteCount.addingReportingOverflow(
                                keyframe.byteCount
                            )
                            return total.overflow ? Int.max : total.partialValue
                        }
                    },
                    mediaCount: { message in
                        switch message {
                        case .text: 0
                        case .binary: 1
                        case .binarySynchronizationPoint: 2
                        }
                    },
                    clock: application.screenStreamClock
                )

                let wireSession: DaemonScreenStreamWireSession
                do {
                    wireSession = try DaemonScreenStreamWireSession(
                        application: application,
                        connectionID: connectionID,
                        selectedProtocolVersion: selectedVersion,
                        clientName: DaemonWireHeaders.clientName(in: context.request.head),
                        maxMessageBytes: maximumWebSocketMessageBytes,
                        logger: DaemonHostTransport.webSocketLogger,
                        clock: application.screenStreamClock,
                        transportStatistics: {
                            await mailbox.statisticsSnapshot()
                        }
                    )
                } catch {
                    DaemonHostTransport.webSocketLogger.debug(
                        "Screen stream WebSocket initialization failed",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    return
                }

                let outboundSequencer = DaemonScreenStreamOutboundSequencer(mailbox: mailbox)
                let (controlMessages, controlContinuation) = AsyncStream<
                    DaemonScreenStreamInboundControl
                >.makeStream(bufferingPolicy: .bufferingNewest(2))

                await mailbox.setActiveStreamTaskCount(5)
                do {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            defer { controlContinuation.finish() }
                            do {
                                for try await message in inbound.messages(
                                    maxSize: maximumWebSocketMessageBytes
                                ) {
                                    let control: DaemonScreenStreamInboundControl = switch message {
                                    case let .text(text):
                                        .text(text)
                                    case .binary:
                                        .binary
                                    }
                                    switch controlContinuation.yield(control) {
                                    case .enqueued:
                                        continue
                                    case .dropped:
                                        if let terminal = try await wireSession.controlsOverloaded() {
                                            guard await outboundSequencer.send(terminal) else {
                                                _ = await wireSession.disconnect()
                                                await outboundSequencer.abort()
                                                return
                                            }
                                            await mailbox.finishAndWait()
                                        }
                                        return
                                    case .terminated:
                                        return
                                    @unknown default:
                                        throw TrailError(
                                            code: .internal,
                                            message: "The screen stream control channel failed."
                                        )
                                    }
                                }
                                // This task remains able to observe peer close even while the
                                // command processor is awaiting Session/stream bootstrap.
                                _ = await wireSession.disconnect()
                                await outboundSequencer.abort()
                            } catch {
                                if Task.isCancelled {
                                    _ = await wireSession.cancel()
                                } else {
                                    _ = await wireSession.disconnect()
                                }
                                await outboundSequencer.abort()
                                if !Task.isCancelled { throw error }
                            }
                        }

                        group.addTask {
                            for await control in controlMessages {
                                let response: DaemonScreenStreamOutbound?
                                switch control {
                                case let .text(text):
                                    response = try await wireSession.receiveText(text)
                                case .binary:
                                    response = try await wireSession.receiveBinary()
                                }
                                if let response {
                                    guard await outboundSequencer.send(response) else {
                                        _ = await wireSession.disconnect()
                                        await outboundSequencer.abort()
                                        return
                                    }
                                    // Media must never overtake the protocol event that gives
                                    // the client its stream/session identity.
                                    await wireSession.markOpenedEventEnqueued()
                                    if response.isTerminal {
                                        await mailbox.finishAndWait()
                                        return
                                    }
                                }
                            }
                            await mailbox.waitUntilDrained()
                        }

                        group.addTask {
                            // `stream.touch`: the device's touches from anyone but this
                            // stream's lease, through the same ordered writer as the media. The
                            // first task to return cancels the group, so this one never ends
                            // the stream: without touches (an open that failed) and once they
                            // end (the stream closed), it waits like the
                            // media task until the terminal response is flushed.
                            guard let touches = await wireSession.touches() else {
                                await mailbox.waitUntilDrained()
                                return
                            }
                            for await touch in touches {
                                let message: DaemonScreenStreamOutbound?
                                do {
                                    message = try await wireSession.touchMessage(touch)
                                } catch {
                                    DaemonHostTransport.webSocketLogger.debug(
                                        "Screen stream touch event encoding failed",
                                        [
                                            "connection": .id(connectionID),
                                            "error.type": .type(of: error),
                                        ]
                                    )
                                    continue
                                }
                                // The stream stopped streaming: its terminal is the others'.
                                guard let message else { break }
                                guard await outboundSequencer.send(message) else {
                                    _ = await wireSession.disconnect()
                                    await outboundSequencer.abort()
                                    return
                                }
                            }
                            await mailbox.waitUntilDrained()
                        }

                        group.addTask {
                            do {
                                while let message = try await wireSession.nextMedia() {
                                    guard await outboundSequencer.send(message) else {
                                        let pendingSends = await mailbox.statisticsSnapshot().pendingSendCount
                                        DaemonHostTransport.webSocketLogger.debug(
                                            "Screen stream media could not reach the writer; closing",
                                            [
                                                "connection": .id(connectionID),
                                                "pendingSends": .public(pendingSends),
                                            ]
                                        )
                                        _ = await wireSession.disconnect()
                                        await outboundSequencer.abort()
                                        return
                                    }
                                    if message.isTerminal {
                                        await mailbox.finishAndWait()
                                        return
                                    }
                                }
                                // A control-side close owns the terminal text response. Wait until
                                // that response is flushed instead of racing it by finishing here.
                                await mailbox.waitUntilDrained()
                            } catch let terminal as ScreenStreamTerminal {
                                do {
                                    if let terminalMessage = try await wireSession.mediaFailed(terminal) {
                                        guard await outboundSequencer.send(terminalMessage) else {
                                            _ = await wireSession.disconnect()
                                            await outboundSequencer.abort()
                                            return
                                        }
                                    }
                                    await mailbox.finishAndWait()
                                } catch {
                                    _ = await wireSession.disconnect()
                                    await outboundSequencer.abort()
                                    DaemonHostTransport.webSocketLogger.debug(
                                        "Screen stream terminal event encoding failed",
                                        [
                                            "connection": .id(connectionID),
                                            "error.type": .type(of: error),
                                        ]
                                    )
                                }
                            } catch {
                                if Task.isCancelled {
                                    _ = await wireSession.cancel()
                                    await outboundSequencer.abort()
                                    return
                                }
                                _ = await wireSession.disconnect()
                                await outboundSequencer.abort()
                                throw error
                            }
                        }

                        group.addTask {
                            do {
                                while let message = await mailbox.next() {
                                    switch message {
                                    case let .text(text, terminal):
                                        try await outbound.writeTextMessage(text)
                                        if terminal {
                                            let disposition = await wireSession.closeDisposition()
                                            switch disposition {
                                            case .normal:
                                                try await outbound.close(.normalClosure, reason: nil)
                                            case .goingAway:
                                                try await outbound.close(.goingAway, reason: nil)
                                            case .protocolError:
                                                try await outbound.close(.protocolError, reason: nil)
                                            case .policyViolation:
                                                try await outbound.close(.policyViolation, reason: nil)
                                            case .messageTooLarge:
                                                try await outbound.close(.messageTooLarge, reason: nil)
                                            case .unexpectedServerError:
                                                try await outbound.close(.unexpectedServerError, reason: nil)
                                            }
                                            await mailbox.didWrite()
                                            return
                                        }
                                    case let .binary(segments):
                                        var buffer = ByteBufferAllocator().buffer(
                                            capacity: segments.byteCount
                                        )
                                        buffer.writeBytes(segments.header)
                                        buffer.writeBytes(segments.payload)
                                        try await outbound.writeBinaryMessage(buffer)
                                    case let .binarySynchronizationPoint(configuration, keyframe):
                                        for segments in [configuration, keyframe] {
                                            var buffer = ByteBufferAllocator().buffer(
                                                capacity: segments.byteCount
                                            )
                                            buffer.writeBytes(segments.header)
                                            buffer.writeBytes(segments.payload)
                                            try await outbound.writeBinaryMessage(buffer)
                                        }
                                    }
                                    await mailbox.didWrite()
                                }
                            } catch {
                                if Task.isCancelled {
                                    _ = await wireSession.cancel()
                                } else {
                                    _ = await wireSession.disconnect()
                                }
                                await outboundSequencer.abort()
                                if !Task.isCancelled { throw error }
                            }
                        }

                        _ = try await group.next()
                        group.cancelAll()
                        try await group.waitForAll()
                    }
                    await mailbox.setActiveStreamTaskCount(0)
                } catch is CancellationError {
                    await mailbox.setActiveStreamTaskCount(0)
                    _ = await wireSession.cancel()
                    await outboundSequencer.abort()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Screen stream WebSocket handler was cancelled",
                        ["connection": .id(connectionID)]
                    )
                } catch {
                    await mailbox.setActiveStreamTaskCount(0)
                    _ = await wireSession.disconnect()
                    await outboundSequencer.abort()
                    DaemonHostTransport.webSocketLogger.debug(
                        "Screen stream WebSocket transport ended with an error",
                        [
                            "connection": .id(connectionID),
                            "error.type": .type(of: error),
                        ]
                    )
                    throw error
                }
                    }
                }
            }
        )
    }
}
