import Foundation
import TrailLogging
import TrailTools

/// Network traffic read from a React Native app's JavaScript over its inspector (CDP via Metro).
///
/// Owned by the device's traffic entry from start to stop. Observations go through the
/// same pump as the proxy's, so storage, flows, bodies, HAR and the live stream are shared. When
/// the debugger socket ends (app killed, Metro restarted) it relocates the same app instance and
/// reconnects until stopped; a JS reload keeps the socket (`nativePageReloads`).
actor ReactNativeTrafficSource {
    typealias Connect = @Sendable (MetroTarget, MetroEndpoint) async throws -> any CDPSession
    typealias Relocate = @Sendable () async -> (MetroTarget, MetroEndpoint)?

    struct Status: Sendable, Equatable {
        let connected: Bool
        let endpoint: MetroEndpoint
        let targetID: String
        let reactNativeVersion: String?
    }

    private let pump: NetworkProxyEventPump
    private let connect: Connect
    private let relocate: Relocate
    private let logger: TrailLogger
    private let reconnectDelays: [Duration]

    private var target: MetroTarget
    private var endpoint: MetroEndpoint
    private var connection: (any CDPSession)?
    /// Subscribed before `Network.enable`, so no event between the answer and the read is lost.
    private var connectionEvents: AsyncStream<CDPEvent>?
    private var generation = 0
    private var reactNativeVersion: String?
    private var loop: Task<Void, Never>?
    private var stopped = false
    private var statusChangeHandler: (@Sendable () -> Void)?

    init(
        target: MetroTarget,
        endpoint: MetroEndpoint,
        artifactStore: NetworkTrafficArtifactStore?,
        eventSink: @escaping NetworkProxyEventSink,
        droppedSink: @escaping NetworkProxyDroppedEventSink,
        logger: TrailLogger,
        connect: @escaping Connect = { target, endpoint in
            try CDPConnection.open(target: target, origin: endpoint.origin)
        },
        relocate: @escaping Relocate,
        reconnectDelays: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)]
    ) {
        self.target = target
        self.endpoint = endpoint
        self.logger = logger
        self.connect = connect
        self.relocate = relocate
        self.reconnectDelays = reconnectDelays
        pump = NetworkProxyEventPump(
            logger: logger,
            artifactStore: artifactStore,
            eventSink: eventSink,
            droppedSink: droppedSink
        )
    }

    /// Attaches and enables the Network domain. Throws when the target refuses it (e.g. a React
    /// Native without network inspection), so the caller can fall back to the proxy.
    func start() async throws {
        try await attach()
        loop = Task { await self.run() }
    }

    /// `handler` runs whenever what `status()` answers may have changed: the socket attached or
    /// ended, or the React Native version arrived. It must not block.
    func observeStatusChanges(_ handler: @escaping @Sendable () -> Void) {
        statusChangeHandler = handler
    }

    func status() -> Status {
        Status(
            connected: connection.map { _ in true } ?? false,
            endpoint: endpoint,
            targetID: target.id,
            reactNativeVersion: reactNativeVersion
        )
    }

    func stop() async {
        stopped = true
        loop?.cancel()
        await connection?.close()
        connection = nil
        await pump.finish()
    }

    // MARK: Session

    private func attach() async throws {
        let cdp = try await connect(target, endpoint)
        generation += 1
        await cdp.start()
        let events = await cdp.subscribe()
        do {
            // Metadata (React Native version) is best effort: older targets lack the domain.
            do {
                try await cdp.call("ReactNativeApplication.enable")
            } catch {
                logger.debug("ReactNativeApplication domain unavailable", ["error.type": .type(of: error), "error": .private(error)])
            }
            try await cdp.call("Network.enable")
        } catch {
            await cdp.close()
            throw error
        }
        connection = cdp
        connectionEvents = events
        statusChangeHandler?()
        logger.debug(
            "React Native network attached",
            ["target": .id(target.id), "metro": .private(endpoint), "generation": .public(generation)]
        )
    }

    private func run() async {
        while !stopped, !Task.isCancelled {
            if let connection, let connectionEvents {
                await consume(connection, events: connectionEvents, generation: generation)
                self.connection = nil
                self.connectionEvents = nil
                statusChangeHandler?()
            }
            guard !stopped, !Task.isCancelled else { return }
            await reconnect()
        }
    }

    private func consume(_ cdp: any CDPSession, events: AsyncStream<CDPEvent>, generation: Int) async {
        var mapper = ReactNativeNetworkMapper(generation: generation)
        for await event in events {
            do {
                switch event.method {
                case "Network.requestWillBeSent":
                    if let observation = try mapper.request(event.params) { pump.offer(observation) }
                case "Network.responseReceived":
                    try mapper.response(event.params)
                case "Network.loadingFinished":
                    guard let finished = try mapper.finished(event.params) else { continue }
                    let body = await responseBody(cdp, requestID: finished.requestID)
                    for observation in try mapper.completion(
                        requestID: finished.requestID, finishedAt: finished.finishedAt, body: body
                    ) {
                        pump.offer(observation)
                    }
                case "Network.loadingFailed":
                    if let observation = try mapper.failed(event.params) { pump.offer(observation) }
                case "ReactNativeApplication.metadataUpdated":
                    reactNativeVersion = (try? JSONDecoder().decode(Metadata.self, from: event.params))?.reactNativeVersion
                    statusChangeHandler?()
                default:
                    continue
                }
            } catch {
                logger.debug(
                    "React Native network event could not be mapped",
                    ["method": .private(event.method), "error.type": .type(of: error)]
                )
            }
        }
    }

    private func responseBody(_ cdp: any CDPSession, requestID: String) async -> CDPResponseBody? {
        do {
            let data = try await cdp.call("Network.getResponseBody", params: ["requestId": requestID])
            return try JSONDecoder().decode(CDPResponseBody.self, from: data)
        } catch {
            // Bodies are not kept for every response (e.g. aborted or evicted); the flow still closes.
            logger.debug("React Native response body unavailable", ["request": .id(requestID), "error.type": .type(of: error), "error": .private(error)])
            return nil
        }
    }

    private func reconnect() async {
        var attempt = 0
        while !stopped, !Task.isCancelled {
            let delay = reconnectDelays[min(attempt, reconnectDelays.count - 1)]
            attempt += 1
            try? await Task.sleep(for: delay)
            guard !stopped, !Task.isCancelled else { return }
            guard let (target, endpoint) = await relocate() else { continue }
            self.target = target
            self.endpoint = endpoint
            do {
                try await attach()
                return
            } catch {
                logger.debug("React Native network reattach failed", ["attempt": .public(attempt), "error.type": .type(of: error), "error": .private(error)])
            }
        }
    }

    private struct Metadata: Decodable {
        let reactNativeVersion: String?
    }
}
