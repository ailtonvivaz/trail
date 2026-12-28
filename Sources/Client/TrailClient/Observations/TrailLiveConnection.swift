import Foundation
import TrailLogging
import Synchronization
import TrailCoreAPI

/// One shared WebSocket to `/v0/observations` that multiplexes every observation of a `TrailClient`.
///
/// The socket opens with the first subscription and closes when the last one leaves. When it fails,
/// every stream is told it is stale and a supervisor reconnects with backoff, re-resolving the
/// endpoint through the client (the daemon may have restarted) and resubscribing with each
/// subscription's cursor.
actor TrailLiveConnection {
    struct Opening: Sendable {
        let socket: any ObservationSocket
        let endpoint: DaemonEndpoint
    }

    /// Opens a socket on the given path through the given factory, resolving the daemon endpoint.
    typealias Connector = @Sendable (any ObservationSocketFactory, String) async throws -> Opening
    /// Whether the daemon that refused the endpoint's protocol now speaks another one this client knows.
    typealias Renegotiator = @Sendable (DaemonEndpoint) async throws -> Bool
    typealias Sleeper = @Sendable (Duration) async throws -> Void
    typealias Jitter = @Sendable (Duration) -> Duration
    typealias NowProvider = @Sendable () -> ContinuousClock.Instant

    static let path = "/v0/observations"
    static let initialBackoff = Duration.milliseconds(100)
    static let maximumBackoff = Duration.seconds(5)
    /// A connection that stayed up this long counts as stable even if no subscription message came.
    static let stableAfter = Duration.seconds(5)
    /// The largest message the daemon sends on the channel (`observe.welcome` limits
    /// `maximumServerMessageBytes`): a large state value, such as an accessibility tree, comes whole.
    static let maximumServerMessageBytes = 16 * 1_024 * 1_024

    private static let logger = TrailLogger(.client, "live-connection")

    /// Type-erased delivery into one consumer's stream.
    struct Sink: Sendable {
        let value: @Sendable (Data, UInt64) throws -> Void
        let event: @Sendable (Data, UInt64) throws -> Void
        let dropped: @Sendable (Int) -> Void
        let resynchronized: @Sendable () -> Void
        let stale: @Sendable (TrailClientError) -> Void
        let current: @Sendable () -> Void
        let finish: @Sendable (TrailClientError?) -> Void
    }

    private enum Position {
        case state(revision: UInt64)
        case flow(offset: UInt64)
    }

    private struct Cursor {
        var epoch: String
        var position: Position
    }

    private struct Subscription {
        /// Order of creation on this connection; `wireID` is `"s\(wireNumber)"`.
        let wireNumber: Int
        let wireID: String
        let topic: String
        let deviceID: String?
        let parameters: [String: String]
        let sink: Sink
        var cursor: Cursor?
        var onWire = false
        /// The daemon answered `observe.subscribed` on the current connection.
        var acknowledged = false
        var stale = false
        var waiter: CheckedContinuation<Void, Never>?
        /// When the daemon acknowledged it on the current connection.
        var acknowledgedAt: ContinuousClock.Instant?
        /// A value or an event arrived since it was last (re)subscribed.
        var provedStable = false
        /// Resubscribes after the daemon ended it with a retryable reason (`sourceEnded`, a
        /// retryable error), with the connection's backoff schedule but counted per subscription.
        var retryAttempt = 0
        var retryTask: Task<Void, Never>?
    }

    private let clientKind: String
    private let clientInstanceID: String
    private let socketFactory: any ObservationSocketFactory
    private let connector: Connector
    private let renegotiate: Renegotiator
    private let sleep: Sleeper
    private let jitter: Jitter
    private let now: NowProvider

    private var subscriptions: [UUID: Subscription] = [:]
    private var tokensByWireID: [String: UUID] = [:]
    private var nextWireNumber = 1
    private var supervisor: Task<Void, Never>?
    private var exiting = false
    private var runCounter: UInt64 = 0
    private var socket: (any ObservationSocket)?
    private var connected = false
    /// Set once the current connection proved stable (a subscription message arrived).
    private var reachedStable = false
    private var connectedAt: ContinuousClock.Instant?

    init(
        clientKind: String,
        clientInstanceID: String,
        socketFactory: any ObservationSocketFactory = SystemObservationSocketFactory(),
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        jitter: @escaping Jitter = { $0 * Double.random(in: 0.5 ... 1.0) },
        now: @escaping NowProvider = { ContinuousClock.now },
        renegotiate: @escaping Renegotiator = { _ in false },
        connector: @escaping Connector
    ) {
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        self.socketFactory = socketFactory
        self.connector = connector
        self.renegotiate = renegotiate
        self.sleep = sleep
        self.jitter = jitter
        self.now = now
    }

    /// Backoff before reconnect attempt `attempt` (0-based), before jitter: 100 ms doubling to 5 s.
    static func backoff(attempt: Int) -> Duration {
        let doublings = min(max(attempt, 0), 10)
        return min(maximumBackoff, initialBackoff * (1 << doublings))
    }

    // MARK: - Consumers

    /// The consumer's stream reads from a `TrailObservedMailbox`: state values the consumer has not
    /// taken yet coalesce to the newest (latest-only, as on the daemon side), while flow events,
    /// `.dropped`, `.resynchronized`, `.stale` and `.current` keep their order and are never dropped.
    nonisolated func stream<Value: Sendable>(
        _ topic: TrailObservationTopic<Value>
    ) -> AsyncThrowingStream<TrailObserved<Value>, any Error> {
        let mailbox = TrailObservedMailbox<Value>()
        let sink = Sink(
            value: { data, revision in
                mailbox.push(.value(try topic.decode(data, .value), revision: revision))
            },
            event: { data, offset in
                mailbox.push(.event(try topic.decode(data, .event), offset: offset))
            },
            dropped: { mailbox.push(.dropped(count: $0)) },
            resynchronized: { mailbox.push(.resynchronized) },
            stale: { mailbox.push(.stale($0)) },
            current: { mailbox.push(.current) },
            finish: { mailbox.finish(throwing: $0) }
        )
        let token = UUID()
        let task = Task {
            await self.attach(
                token: token,
                topic: topic.name,
                deviceID: topic.deviceID,
                parameters: topic.parameters,
                sink: sink
            )
        }
        let consumer = TrailObservedConsumer(mailbox: mailbox) { task.cancel() }
        return AsyncThrowingStream(unfolding: { try await consumer.next() })
    }

    /// Registers the subscription and stays suspended until it ends (consumer cancelled, daemon
    /// ended it, or the connection failed for good).
    private func attach(
        token: UUID,
        topic: String,
        deviceID: String?,
        parameters: [String: String],
        sink: Sink
    ) async {
        await withTaskCancellationHandler {
            if exiting || Task.isCancelled {
                sink.finish(nil)
                return
            }
            let wireNumber = nextWireNumber
            let wireID = "s\(wireNumber)"
            nextWireNumber += 1
            subscriptions[token] = Subscription(
                wireNumber: wireNumber,
                wireID: wireID,
                topic: topic,
                deviceID: deviceID,
                parameters: parameters,
                sink: sink
            )
            tokensByWireID[wireID] = token
            startSupervisorIfNeeded()
            if connected { await sendSubscribe(token) }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if subscriptions[token] == nil {
                    continuation.resume()
                } else {
                    subscriptions[token]?.waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.detach(token) }
        }
    }

    /// The consumer left: tell the daemon and release the connection when nobody is left.
    private func detach(_ token: UUID) async {
        guard let subscription = remove(token) else { return }
        subscription.sink.finish(nil)
        if subscription.onWire, connected, let socket {
            do {
                try await socket.send(text: Self.encode(UnsubscribeMessage(id: subscription.wireID)))
            } catch {
                Self.logger.debug(
                    "Observation unsubscribe was not sent.",
                    [
                        "topic": .private(subscription.topic),
                        "errorType": .type(of: error),
                    ]
                )
            }
        }
        if subscriptions.isEmpty { await teardown() }
    }

    private func remove(_ token: UUID) -> Subscription? {
        guard let subscription = subscriptions.removeValue(forKey: token) else { return nil }
        tokensByWireID[subscription.wireID] = nil
        subscription.retryTask?.cancel()
        subscription.waiter?.resume()
        return subscription
    }

    /// Ends one subscription from the daemon's side (or a decode failure).
    private func finish(_ token: UUID, error: TrailClientError?) async {
        guard let subscription = remove(token) else { return }
        subscription.sink.finish(error)
        if subscriptions.isEmpty { await teardown() }
    }

    // MARK: - Supervisor

    /// A subscription can already hold this connection when the store closes. Reject late
    /// attaches here too, and wait for any in-flight connector so it cannot reopen the daemon.
    func finishForExit() async {
        exiting = true
        let pending = supervisor
        for token in Array(subscriptions.keys) {
            remove(token)?.sink.finish(nil)
        }
        await teardown()
        await pending?.value
    }

    private func startSupervisorIfNeeded() {
        guard supervisor == nil else { return }
        runCounter &+= 1
        let run = runCounter
        supervisor = Task { await self.supervise(run: run) }
    }

    private func teardown() async {
        supervisor?.cancel()
        supervisor = nil
        runCounter &+= 1
        let closing = socket
        socket = nil
        connected = false
        await closing?.close()
    }

    private func supervise(run: UInt64) async {
        var attempt = 0
        while run == runCounter, !Task.isCancelled {
            var endpoint: DaemonEndpoint?
            do {
                let opening = try await connector(socketFactory, Self.path)
                endpoint = opening.endpoint
                guard run == runCounter else {
                    await opening.socket.close()
                    return
                }
                try await serve(opening, run: run)
            } catch {
                guard run == runCounter, !Task.isCancelled else { return }
                let (mapped, ends) = await outcome(of: Self.normalize(error), on: endpoint)
                guard run == runCounter, !Task.isCancelled else { return }
                Self.logger.debug(
                    "Observation connection lost.",
                    [
                        "code": .public(mapped.code),
                        "attempt": .public(attempt),
                        "subscriptions": .public(subscriptions.count),
                    ]
                )
                if ends {
                    await failAll(mapped)
                    return
                }
                markStale(mapped)
            }
            guard run == runCounter else { return }
            // Back off from scratch only when the connection that just died proved stable: a daemon
            // that welcomes and then drops must not be retried every 100 ms.
            let aliveLongEnough = connectedAt.map { now() - $0 >= Self.stableAfter } ?? false
            if reachedStable || aliveLongEnough { attempt = 0 }
            reachedStable = false
            connectedAt = nil
            let delay = jitter(Self.backoff(attempt: attempt))
            attempt += 1
            do {
                try await sleep(delay)
            } catch {
                if Task.isCancelled { return }
                Self.logger.debug(
                    "Observation reconnect wait failed; retrying.",
                    ["errorType": .type(of: error)]
                )
            }
        }
    }

    /// What a lost connection means, and whether it ends every stream. Another Mac refuses the
    /// upgrade the same way for two reasons, so it is asked again: it changed version, and the next
    /// attempt speaks the new one, or it forgot this device, and no attempt will ever work. A Mac
    /// that cannot be asked right now is retried.
    private func outcome(
        of error: TrailClientError,
        on endpoint: DaemonEndpoint?
    ) async -> (error: TrailClientError, ends: Bool) {
        guard error.code == .protocolMismatch, let endpoint else { return (error, Self.isFatal(error)) }
        do {
            guard try await renegotiate(endpoint) else { return (error, true) }
            return (TrailClientError(
                code: .daemonUnavailable,
                message: "The computer's Trail version changed. Reconnecting.",
                retryable: true
            ), false)
        } catch {
            Self.logger.debug("The daemon's protocol could not be read again.", ["errorType": .type(of: error)])
            let failure = Self.normalize(error)
            return (failure, Self.isFatal(failure) || failure.code == .unauthenticated)
        }
    }

    /// Runs one connection until it fails. Only returns normally when superseded.
    private func serve(_ opening: Opening, run: UInt64) async throws {
        let socket = opening.socket
        let version = opening.endpoint.protocolVersion
        self.socket = socket
        connected = false
        reachedStable = false
        connectedAt = nil
        do {
            try await socket.send(text: Self.encode(HelloMessage(
                version: .init(major: Int(version.major), minor: Int(version.minor)),
                client: .init(
                    kind: clientKind,
                    instanceId: clientInstanceID,
                    name: TrailClientIdentity.sanitizedName(opening.endpoint.clientName ?? "")
                )
            )))
            try Self.validateWelcome(try await Self.receiveText(socket), version: version)
            connectedAt = now()
            connected = true
            let ordered = subscriptions.sorted { $0.value.wireNumber < $1.value.wireNumber }.map(\.key)
            for token in ordered {
                await sendSubscribe(token)
            }
            while true {
                let text = try await Self.receiveText(socket)
                guard run == runCounter else { return }
                try await handle(text)
            }
        } catch {
            // A superseded run must not clobber the state of the run that replaced it.
            if self.socket === socket {
                connected = false
                self.socket = nil
            }
            await socket.close()
            throw error
        }
    }

    private func markStale(_ error: TrailClientError) {
        for token in Array(subscriptions.keys) {
            guard var subscription = subscriptions[token] else { continue }
            subscription.onWire = false
            subscription.acknowledged = false
            if !subscription.stale {
                subscription.stale = true
                subscription.sink.stale(error)
            }
            subscriptions[token] = subscription
        }
    }

    /// The daemon ended one subscription but not for good (its source ended, or a retryable error
    /// such as the daemon shutting down): the stream goes stale once and the subscription is sent
    /// again after its own backoff, on the connection that is still up. If the connection dies
    /// meanwhile, the reconnect resubscribes it like every other subscription.
    private func resubscribeLater(_ token: UUID, after error: TrailClientError) {
        guard var subscription = subscriptions[token] else { return }
        let aliveLongEnough = subscription.acknowledgedAt.map { now() - $0 >= Self.stableAfter } ?? false
        // Back off from scratch only when the subscription that just ended proved healthy: a source
        // that opens and then ends at once must not be resubscribed every 100 ms.
        if subscription.provedStable || aliveLongEnough { subscription.retryAttempt = 0 }
        subscription.provedStable = false
        subscription.acknowledgedAt = nil
        subscription.onWire = false
        subscription.acknowledged = false
        if !subscription.stale {
            subscription.stale = true
            subscription.sink.stale(error)
        }
        let attempt = subscription.retryAttempt
        let delay = jitter(Self.backoff(attempt: attempt))
        subscription.retryAttempt += 1
        subscription.retryTask?.cancel()
        let sleep = self.sleep
        let topic = subscription.topic
        subscription.retryTask = Task {
            do {
                try await sleep(delay)
            } catch {
                Self.logger.debug(
                    "Observation resubscribe wait ended early.",
                    [
                        "topic": .private(topic),
                        "cancelled": .public(Task.isCancelled),
                        "errorType": .type(of: error),
                    ]
                )
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled else { return }
            await self.resubscribe(token)
        }
        subscriptions[token] = subscription
        Self.logger.debug(
            "Observation ended by the daemon; resubscribing.",
            [
                "topic": .private(topic),
                "code": .public(error.code),
                "attempt": .public(attempt),
            ]
        )
    }

    private func resubscribe(_ token: UUID) async {
        guard var subscription = subscriptions[token] else { return }
        subscription.retryTask = nil
        subscriptions[token] = subscription
        // Without a live connection this does nothing: the reconnect resubscribes it.
        await sendSubscribe(token)
    }

    private func failAll(_ error: TrailClientError) async {
        for token in Array(subscriptions.keys) {
            await finish(token, error: error)
        }
        await teardown()
    }

    // MARK: - Wire out

    private func sendSubscribe(_ token: UUID) async {
        guard connected, let socket, var subscription = subscriptions[token], !subscription.onWire else { return }
        subscription.onWire = true
        subscription.acknowledged = false
        subscriptions[token] = subscription
        let resume: ResumePayload?
        switch subscription.cursor {
        case let .some(cursor):
            switch cursor.position {
            case let .state(revision):
                resume = ResumePayload(epoch: cursor.epoch, revision: revision, offset: nil)
            case let .flow(offset):
                resume = ResumePayload(epoch: cursor.epoch, revision: nil, offset: offset)
            }
        case .none:
            resume = nil
        }
        do {
            try await socket.send(text: Self.encode(SubscribeMessage(
                id: subscription.wireID,
                topic: subscription.topic,
                deviceId: subscription.deviceID,
                params: subscription.parameters.isEmpty ? nil : subscription.parameters,
                resume: resume
            )))
        } catch {
            Self.logger.debug(
                "Observation subscribe was not sent; dropping the connection to retry.",
                [
                    "topic": .private(subscription.topic),
                    "errorType": .type(of: error),
                ]
            )
            // Closing makes the read loop fail, which reconnects and resubscribes.
            await socket.close()
        }
    }

    // MARK: - Wire in

    private func handle(_ text: String) async throws {
        guard let data = text.data(using: .utf8),
              let header = try? JSONDecoder().decode(Header.self, from: data)
        else {
            throw TrailObservationDecoding.error("envelope")
        }
        if header.type != "observe.error", token(in: header) != nil { reachedStable = true }
        switch header.type {
        case "observe.subscribed":
            await handleSubscribed(header, data)
        case "observe.state":
            guard let token = token(in: header), let revision = header.revision, header.hasValue else { return }
            await deliver(token, field: "state") { subscription in
                if var cursor = subscription.cursor {
                    cursor.position = .state(revision: revision)
                    subscription.cursor = cursor
                }
                subscription.stale = false
                subscription.provedStable = true
                try subscription.sink.value(data, revision)
            }
        case "observe.event":
            guard let token = token(in: header), let offset = header.offset, header.hasEvent else { return }
            await deliver(token, field: "event") { subscription in
                if var cursor = subscription.cursor {
                    cursor.position = .flow(offset: offset)
                    subscription.cursor = cursor
                }
                subscription.stale = false
                subscription.provedStable = true
                try subscription.sink.event(data, offset)
            }
        case "observe.dropped":
            guard let token = token(in: header), let subscription = subscriptions[token] else { return }
            subscription.sink.dropped(header.count ?? 0)
        case "observe.unsubscribed":
            guard let token = token(in: header) else { return }
            await handleUnsubscribed(token, header)
        case "observe.error":
            let mapped = header.error.map(GeneratedModelMapper.clientError) ?? TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon closed the observation connection.",
                retryable: true
            )
            // Without an id the error is about the connection itself: fatal for this connection.
            guard let id = header.id else { throw mapped }
            // With an id it rejects that one request. A pending subscribe ends that stream; any other
            // rejection (say, an unknown id on unsubscribe) is not worth a reconnect.
            if let token = tokensByWireID[id], let subscription = subscriptions[token],
               subscription.onWire, !subscription.acknowledged
            {
                await finish(token, error: mapped)
            } else {
                Self.logger.debug(
                    "The daemon rejected an observation request.",
                    ["id": .id(id), "code": .public(mapped.code)]
                )
            }
        case "observe.pong", "observe.welcome":
            return
        default:
            Self.logger.debug(
                "Ignoring an unknown observation message.",
                ["type": .private(header.type)]
            )
        }
    }

    /// Only `client`, `deviceGone` and a non-retryable `error` finish the stream. `sourceEnded`
    /// and a retryable `error` (the daemon shutting down, a source that failed for now) leave it
    /// open: it goes stale and resubscribes.
    private func handleUnsubscribed(_ token: UUID, _ header: Header) async {
        switch header.reason ?? "" {
        case "sourceEnded":
            resubscribeLater(token, after: TrailClientError(
                code: .observationStale,
                message: "The daemon ended the observation source; resubscribing.",
                retryable: true
            ))
        case "error":
            let error = header.error.map(GeneratedModelMapper.clientError) ?? TrailClientError(
                code: .internal,
                message: "The daemon ended the observation with an error."
            )
            if error.retryable {
                resubscribeLater(token, after: error)
            } else {
                await finish(token, error: error)
            }
        case "client", "deviceGone":
            await finish(token, error: nil)
        default:
            Self.logger.debug(
                "Observation ended for an unknown reason; finishing it.",
                ["reason": .private(header.reason ?? "-")]
            )
            await finish(token, error: nil)
        }
    }

    private func handleSubscribed(_ header: Header, _ data: Data) async {
        guard let token = token(in: header),
              var subscription = subscriptions[token],
              let epoch = header.epoch
        else { return }
        let wasStale = subscription.stale
        subscription.acknowledged = true
        subscription.acknowledgedAt = now()
        subscription.stale = false
        if header.topicClass == "flow" || header.offset != nil {
            subscription.cursor = Cursor(epoch: epoch, position: .flow(offset: header.offset ?? 0))
            subscriptions[token] = subscription
            if header.resync == true { subscription.sink.resynchronized() }
            return
        }
        let revision = header.revision ?? 0
        subscription.cursor = Cursor(epoch: epoch, position: .state(revision: revision))
        subscriptions[token] = subscription
        if header.unchanged == true {
            if wasStale { subscription.sink.current() }
            return
        }
        guard header.hasValue else {
            await finish(token, error: TrailObservationDecoding.error("value"))
            return
        }
        await deliver(token, field: "value") { try $0.sink.value(data, revision) }
    }

    /// Applies a state change to a subscription and delivers it; a payload that does not decode ends
    /// that stream only, and tells the daemon to stop sending it.
    private func deliver(
        _ token: UUID,
        field: String,
        _ body: (inout Subscription) throws -> Void
    ) async {
        guard var subscription = subscriptions[token] else { return }
        do {
            try body(&subscription)
            subscriptions[token] = subscription
        } catch {
            let wireID = subscription.wireID
            let mapped = Self.normalize(error)
            Self.logger.debug(
                "Observation payload could not be decoded; ending that subscription.",
                ["topic": .private(subscription.topic), "field": .private(field), "code": .public(mapped.code)]
            )
            await finish(token, error: mapped)
            if let socket, connected {
                do {
                    try await socket.send(text: Self.encode(UnsubscribeMessage(id: wireID)))
                } catch {
                    Self.logger.debug(
                        "Observation unsubscribe was not sent.",
                        ["errorType": .type(of: error)]
                    )
                }
            }
        }
    }

    private func token(in header: Header) -> UUID? {
        guard let id = header.id else { return nil }
        return tokensByWireID[id]
    }

    // MARK: - Helpers

    private static func isFatal(_ error: TrailClientError) -> Bool {
        switch error.code {
        case .protocolMismatch, .hostTransportUnavailable, .forbidden: true
        // This client's build was replaced on disk: no daemon will ever be its build again.
        case .daemonUnavailable:
            error.details.contains { $0.key == "reason" && $0.value == DaemonLifecycle.clientBuildReplacedReason }
        default: false
        }
    }

    private static func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The observation was cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The observation connection failed.",
            retryable: true
        )
    }

    private static func validateWelcome(_ text: String, version: TrailProtocolVersion) throws {
        guard let data = text.data(using: .utf8),
              let header = try? JSONDecoder().decode(Header.self, from: data)
        else { throw TrailObservationDecoding.error("welcome") }
        if header.type == "observe.error" {
            throw header.error.map(GeneratedModelMapper.clientError) ?? TrailObservationDecoding.error("welcome")
        }
        guard header.type == "observe.welcome", header.version == version else {
            throw TrailObservationDecoding.error("welcome")
        }
    }

    private static func receiveText(_ socket: any ObservationSocket) async throws -> String {
        guard case let .text(text) = try await socket.receive() else {
            throw TrailObservationDecoding.error("frameType")
        }
        guard text.utf8.count <= maximumServerMessageBytes else { throw TrailObservationDecoding.error("frameSize") }
        return text
    }

    private static func encode<Message: Encodable>(_ message: Message) throws -> String {
        do {
            let data = try JSONEncoder().encode(message)
            guard let text = String(data: data, encoding: .utf8) else {
                throw TrailObservationDecoding.error("utf8")
            }
            return text
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw TrailClientError(code: .internal, message: "The observation request could not be encoded.")
        }
    }

    // MARK: - Incoming messages

    /// The members every incoming message may carry, decoded once. The topic payload (`value` /
    /// `event`) is never read here: topics decode it from the original bytes.
    struct Header: Decodable {
        let type: String
        let id: String?
        let epoch: String?
        let topicClass: String?
        let revision: UInt64?
        let offset: UInt64?
        let count: Int?
        let reason: String?
        let resync: Bool?
        let unchanged: Bool?
        let error: Components.Schemas.TrailError?
        let version: TrailProtocolVersion?
        let hasValue: Bool
        let hasEvent: Bool

        private enum CodingKeys: String, CodingKey {
            case type, id, epoch, revision, offset, count, reason, resync, unchanged, error, version, value, event
            case topicClass = "class"
        }

        private struct Version: Decodable {
            let major: UInt16
            let minor: UInt16
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            id = try container.decodeIfPresent(String.self, forKey: .id)
            epoch = try container.decodeIfPresent(String.self, forKey: .epoch)
            topicClass = try container.decodeIfPresent(String.self, forKey: .topicClass)
            revision = try container.decodeIfPresent(UInt64.self, forKey: .revision)
            offset = try container.decodeIfPresent(UInt64.self, forKey: .offset)
            count = try container.decodeIfPresent(Int.self, forKey: .count)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
            resync = try container.decodeIfPresent(Bool.self, forKey: .resync)
            unchanged = try container.decodeIfPresent(Bool.self, forKey: .unchanged)
            // A malformed error object degrades to nil; callers substitute a generic error.
            error = try? container.decodeIfPresent(Components.Schemas.TrailError.self, forKey: .error)
            version = (try? container.decodeIfPresent(Version.self, forKey: .version))
                .map { TrailProtocolVersion(major: $0.major, minor: $0.minor) }
            hasValue = container.contains(.value)
            hasEvent = container.contains(.event)
        }
    }

    // MARK: - Outgoing messages

    private struct HelloMessage: Encodable {
        struct Version: Encodable {
            let major: Int
            let minor: Int
        }

        struct Client: Encodable {
            let kind: String
            let instanceId: String
            /// Omitted when the client has no name.
            let name: String?
        }

        let type = "observe.hello"
        let version: Version
        let client: Client
    }

    private struct ResumePayload: Encodable {
        let epoch: String
        let revision: UInt64?
        let offset: UInt64?
    }

    private struct SubscribeMessage: Encodable {
        let type = "observe.subscribe"
        let id: String
        let topic: String
        let deviceId: String?
        let params: [String: String]?
        let resume: ResumePayload?
    }

    private struct UnsubscribeMessage: Encodable {
        let type = "observe.unsubscribe"
        let id: String
    }
}

/// One consumer's pending elements. The connection puts into it under a lock and never waits; the
/// consumer pulls through `AsyncThrowingStream(unfolding:)`.
///
/// A state value replaces a state value the consumer has not taken yet (latest-only), but only
/// when that value is the last pending element: a value is never moved across `.stale`/`.current`
/// (which speak about the value before them) nor across anything else. Flow elements are kept in
/// order without a bound here: the daemon already bounds them and counts its drops.
final class TrailObservedMailbox<Value: Sendable>: Sendable {
    private struct State {
        var queue: [TrailObserved<Value>] = []
        /// No more elements come in; the consumer drains what is queued, then gets `failure`.
        var finished = false
        var failure: TrailClientError?
        /// The consumer left.
        var closed = false
        var waiter: CheckedContinuation<TrailObserved<Value>?, any Error>?
    }

    private let state = Mutex(State())

    func push(_ element: TrailObserved<Value>) {
        let handOff = state.withLock { state -> (CheckedContinuation<TrailObserved<Value>?, any Error>, TrailObserved<Value>)? in
            guard !state.finished else { return nil }
            if case .value = element, let last = state.queue.indices.last, case .value = state.queue[last] {
                state.queue[last] = element
            } else {
                state.queue.append(element)
            }
            guard let waiter = state.waiter else { return nil }
            state.waiter = nil
            return (waiter, state.queue.removeFirst())
        }
        if let handOff {
            handOff.0.resume(returning: handOff.1)
        }
    }

    /// The stream ends after what is already queued: normally, or by throwing `error`.
    func finish(throwing error: TrailClientError?) {
        let waiter = state.withLock { state -> CheckedContinuation<TrailObserved<Value>?, any Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            state.failure = error
            guard state.queue.isEmpty, let waiter = state.waiter else { return nil }
            state.waiter = nil
            state.failure = nil
            return waiter
        }
        guard let waiter else { return }
        if let error {
            waiter.resume(throwing: error)
        } else {
            waiter.resume(returning: nil)
        }
    }

    /// The consumer left: what is pending is discarded and a parked `next` returns nil. True only
    /// the first time.
    func close() -> Bool {
        let (waiter, first) = state.withLock { state -> (CheckedContinuation<TrailObserved<Value>?, any Error>?, Bool) in
            let first = !state.closed
            state.closed = true
            state.finished = true
            state.failure = nil
            state.queue.removeAll()
            let waiter = state.waiter
            state.waiter = nil
            return (waiter, first)
        }
        waiter?.resume(returning: nil)
        return first
    }

    func next() async throws -> TrailObserved<Value>? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<TrailObserved<Value>?, any Error>) in
            let ready = state.withLock { state -> Result<TrailObserved<Value>?, TrailClientError>? in
                if !state.queue.isEmpty { return .success(state.queue.removeFirst()) }
                if state.finished {
                    // The failure is delivered once; the stream is over after it.
                    let failure = state.failure
                    state.failure = nil
                    if let failure { return .failure(failure) }
                    return .success(nil)
                }
                state.waiter = continuation
                return nil
            }
            guard let ready else { return }
            switch ready {
            case let .success(element): continuation.resume(returning: element)
            case let .failure(error): continuation.resume(throwing: error)
            }
        }
    }
}

/// What the consumer's stream holds on to. Cancelling the consuming task, or dropping the stream
/// (a `break` out of the loop releases it), closes the mailbox and ends the subscription.
final class TrailObservedConsumer<Value: Sendable>: Sendable {
    private let mailbox: TrailObservedMailbox<Value>
    private let onTermination: @Sendable () -> Void

    init(mailbox: TrailObservedMailbox<Value>, onTermination: @escaping @Sendable () -> Void) {
        self.mailbox = mailbox
        self.onTermination = onTermination
    }

    deinit {
        terminate()
    }

    func next() async throws -> TrailObserved<Value>? {
        try await withTaskCancellationHandler {
            try await mailbox.next()
        } onCancel: {
            self.terminate()
        }
    }

    private func terminate() {
        if mailbox.close() { onTermination() }
    }
}
