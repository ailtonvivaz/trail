import Foundation
import TrailLogging
import TrailRuntime
import TrailAPITypes

/// `GET /v0/observations`: one WebSocket multiplexing every observation topic.
enum DaemonObservationChannelProtocol {
    static let maximumSubscriptions = 64
    /// The largest message the daemon sends on the channel. Separate from the client's inbound
    /// limit (the transport's WebSocket message limit, 1 MiB): a state value such as a large
    /// accessibility tree goes out whole, as its REST read did, and the client sizes its receive
    /// buffer from `observe.welcome`.
    static let maximumServerMessageBytes = 16 * 1_024 * 1_024
    static let maximumIdentifierBytes = 64
    static let maximumParameters = 32
    static let maximumParameterBytes = 256

    static func validate(_ version: ProtocolVersion) throws {
        try DaemonWireProtocol.requireSpoken(version, by: "The observation channel")
    }
}

/// One text frame for the channel's writer; `terminal` closes the connection after it.
struct DaemonObservationChannelOutbound: Sendable, Hashable {
    let text: String
    let terminal: Bool
}

/// The connection's single serialized writer queue. Connection messages (welcome, pong, errors)
/// go first; every subscription has its own small ordered lane, and the writer serves the lanes in
/// rotation so a large value on one topic cannot hold the small ones behind it. A lane holds one
/// message: its forwarder waits for room, which pushes back into the hub's per-subscriber mailbox
/// (latest-only for state, counted drops for flow) instead of growing a queue here.
actor DaemonObservationChannelOutbox {
    typealias Lane = UInt64

    private struct LaneState {
        var pending: [String] = []
        /// No more sends: the lane drains what it holds and is then forgotten.
        var closing = false
        var spaceWaiter: CheckedContinuation<Bool, Never>?
    }

    private let laneCapacity = 1
    private var control: [DaemonObservationChannelOutbound] = []
    private var lanes: [Lane: LaneState] = [:]
    private var rotation: [Lane] = []
    private var reader: CheckedContinuation<DaemonObservationChannelOutbound?, Never>?
    /// A terminal message was queued: nothing else is accepted.
    private var sealed = false
    /// The connection is gone: the reader gets nil.
    private var finished = false

    func openLane(_ lane: Lane) {
        guard !sealed, !finished, lanes[lane] == nil else { return }
        lanes[lane] = LaneState()
    }

    /// Queues a subscription message, waiting while the lane is full. False when the lane or the
    /// connection was closed meanwhile: the caller stops forwarding.
    func send(_ text: String, lane: Lane) async -> Bool {
        while true {
            guard !sealed, !finished, let state = lanes[lane], !state.closing else { return false }
            if state.pending.count < laneCapacity {
                enqueue(text, lane: lane)
                return true
            }
            let hasRoom = await withCheckedContinuation { continuation in
                lanes[lane]?.spaceWaiter = continuation
            }
            guard hasRoom else { return false }
        }
    }

    /// Ends a lane with its last message. `dropPending` discards what the writer has not taken
    /// yet (the client unsubscribed: it no longer wants those values).
    func closeLane(_ lane: Lane, final: String?, dropPending: Bool) {
        guard var state = lanes[lane] else {
            if let final { sendControl(.init(text: final, terminal: false)) }
            return
        }
        if dropPending { state.pending.removeAll() }
        state.closing = true
        state.spaceWaiter?.resume(returning: false)
        state.spaceWaiter = nil
        lanes[lane] = state
        if let final, !sealed, !finished {
            enqueue(final, lane: lane)
        } else if state.pending.isEmpty {
            lanes[lane] = nil
        }
        wakeReader()
    }

    func sendControl(_ message: DaemonObservationChannelOutbound) {
        guard !sealed, !finished else { return }
        control.append(message)
        if message.terminal {
            sealed = true
            // The connection ends after this message: what the lanes hold is never written.
            for (_, state) in lanes { state.spaceWaiter?.resume(returning: false) }
            lanes.removeAll()
            rotation.removeAll()
        }
        wakeReader()
    }

    /// The writer's next frame; nil once the connection finished. Cancelling the writer ends it.
    func next() async -> DaemonObservationChannelOutbound? {
        if let message = take() { return message }
        guard !finished, !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let message = take() {
                    continuation.resume(returning: message)
                } else if finished {
                    continuation.resume(returning: nil)
                } else {
                    reader?.resume(returning: nil)
                    reader = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelReader() }
        }
    }

    func finish() {
        guard !finished else { return }
        finished = true
        control.removeAll()
        for (_, state) in lanes { state.spaceWaiter?.resume(returning: false) }
        lanes.removeAll()
        rotation.removeAll()
        reader?.resume(returning: nil)
        reader = nil
    }

    private func cancelReader() {
        reader?.resume(returning: nil)
        reader = nil
    }

    private func enqueue(_ text: String, lane: Lane) {
        guard var state = lanes[lane] else { return }
        let wasIdle = state.pending.isEmpty
        state.pending.append(text)
        lanes[lane] = state
        if wasIdle { rotation.append(lane) }
        wakeReader()
    }

    private func take() -> DaemonObservationChannelOutbound? {
        if !control.isEmpty { return control.removeFirst() }
        while !rotation.isEmpty {
            let lane = rotation.removeFirst()
            guard var state = lanes[lane], !state.pending.isEmpty else { continue }
            let text = state.pending.removeFirst()
            if state.pending.isEmpty {
                if state.closing {
                    lanes[lane] = nil
                    return .init(text: text, terminal: false)
                }
            } else {
                rotation.append(lane)
            }
            let waiter = state.spaceWaiter
            state.spaceWaiter = nil
            lanes[lane] = state
            waiter?.resume(returning: true)
            return .init(text: text, terminal: false)
        }
        return nil
    }

    private func wakeReader() {
        guard let reader else { return }
        if let message = take() {
            self.reader = nil
            reader.resume(returning: message)
        } else if finished {
            self.reader = nil
            reader.resume(returning: nil)
        }
    }
}

/// The text protocol of one `/v0/observations` connection. It parses the client's messages, owns
/// one forwarding task per subscription, and composes `observe.subscribed`/`observe.state`/
/// `observe.event` around the body the hub already encoded (the value is never re-encoded per
/// subscriber). A subscription's failure ends only that subscription; an unreadable message, a
/// binary frame or an incompatible version ends the connection with `observe.error`.
actor DaemonObservationChannelWireSession {
    typealias DeviceResolver = @Sendable (String) async throws -> DeviceID

    private struct Inbound: Decodable {
        struct Resume: Decodable {
            let epoch: String
            let revision: UInt64?
            let offset: UInt64?
        }

        struct Client: Decodable {
            let kind: String?
            let instanceId: String?
            let name: String?
        }

        let type: String
        let id: String?
        let topic: String?
        let deviceId: String?
        let params: [String: String]?
        let resume: Resume?
        let version: DaemonObservationVersion?
        let client: Client?
    }

    private struct WelcomeMessage: Encodable {
        struct Topic: Encodable {
            let name: String
            let topicClass: String
            let scope: String

            enum CodingKeys: String, CodingKey {
                case name
                case topicClass = "class"
                case scope
            }
        }

        struct Limits: Encodable {
            let maximumSubscriptions: Int
            /// Client → daemon.
            let maximumMessageBytes: Int
            /// Daemon → client.
            let maximumServerMessageBytes: Int
        }

        let type = "observe.welcome"
        let version: DaemonObservationVersion
        let daemonBootId: String
        let topics: [Topic]
        let limits: Limits
    }

    private struct UnchangedMessage: Encodable {
        let type = "observe.subscribed"
        let id: String
        let topic: String
        let topicClass = "state"
        let epoch: String
        let revision: UInt64
        let unchanged = true

        enum CodingKeys: String, CodingKey {
            case type, id, topic, epoch, revision, unchanged
            case topicClass = "class"
        }
    }

    private struct FlowSubscribedMessage: Encodable {
        let type = "observe.subscribed"
        let id: String
        let topic: String
        let topicClass = "flow"
        let epoch: String
        let offset: UInt64
        let resync: Bool

        enum CodingKeys: String, CodingKey {
            case type, id, topic, epoch, offset, resync
            case topicClass = "class"
        }
    }

    private struct DroppedMessage: Encodable {
        let type = "observe.dropped"
        let id: String
        let count: Int
        let reason = "subscriberBuffer"
    }

    private struct UnsubscribedMessage: Encodable {
        let type = "observe.unsubscribed"
        let id: String
        let reason: String
        let error: Components.Schemas.TrailError?
    }

    /// With `id`: that request was refused and the connection goes on. Without: fatal.
    private struct ErrorMessage: Encodable {
        let type = "observe.error"
        let id: String?
        let error: Components.Schemas.TrailError
    }

    private struct PongMessage: Encodable {
        let type = "observe.pong"
        let id: String
    }

    private struct Entry {
        let lane: DaemonObservationChannelOutbox.Lane
        let topic: String
        var task: Task<Void, Never>?
        var subscription: ObservationSubscription?
    }

    nonisolated let outbox = DaemonObservationChannelOutbox()

    private let context: DaemonObservationChannelContext
    private let selectedVersion: ProtocolVersion
    /// Inbound: the largest message the client may send.
    private let maximumMessageBytes: Int
    /// Outbound: the largest message the daemon composes for the client.
    private let maximumServerMessageBytes: Int
    private let maximumSubscriptions: Int
    private let connectionID: String
    private let resolveDevice: DeviceResolver
    private let logger: TrailLogger
    /// Set when the listener names the client itself (Trail Mobile): `observe.hello` cannot
    /// claim another kind.
    private let forcedClientKind: String?
    private var client: ObservationClientIdentity
    private var entries: [String: Entry] = [:]
    private var nextLane: DaemonObservationChannelOutbox.Lane = 0
    private var started = false
    private var receivedFirstMessage = false
    private var terminal = false

    init(
        context: DaemonObservationChannelContext,
        selectedVersion: ProtocolVersion,
        maximumMessageBytes: Int,
        maximumServerMessageBytes: Int = DaemonObservationChannelProtocol.maximumServerMessageBytes,
        maximumSubscriptions: Int = DaemonObservationChannelProtocol.maximumSubscriptions,
        connectionID: String,
        forcedClientKind: String? = nil,
        resolveDevice: @escaping DeviceResolver,
        logger: TrailLogger
    ) throws {
        try DaemonObservationChannelProtocol.validate(selectedVersion)
        guard maximumMessageBytes > 0,
              maximumServerMessageBytes > 0,
              maximumSubscriptions > 0,
              !connectionID.isEmpty
        else {
            throw TrailError(code: .invalidArgument, message: "Invalid observation channel limits.")
        }
        self.context = context
        self.selectedVersion = selectedVersion
        self.maximumMessageBytes = maximumMessageBytes
        self.maximumServerMessageBytes = maximumServerMessageBytes
        self.maximumSubscriptions = maximumSubscriptions
        self.connectionID = connectionID
        self.resolveDevice = resolveDevice
        self.logger = logger
        self.forcedClientKind = forcedClientKind
        client = ObservationClientIdentity(kind: forcedClientKind ?? "unknown", instanceID: connectionID)
    }

    /// Sends `observe.welcome`, before any client message is read.
    func start() async {
        guard !started, !terminal else { return }
        started = true
        let welcome = WelcomeMessage(
            version: wireVersion(selectedVersion),
            daemonBootId: context.daemonBootID,
            topics: context.registry.all.map { descriptor in
                .init(
                    name: descriptor.name,
                    topicClass: descriptor.topicClass.rawValue,
                    scope: descriptor.scope.rawValue
                )
            },
            limits: .init(
                maximumSubscriptions: maximumSubscriptions,
                maximumMessageBytes: maximumMessageBytes,
                maximumServerMessageBytes: maximumServerMessageBytes
            )
        )
        do {
            await outbox.sendControl(.init(text: try encode(welcome), terminal: false))
        } catch {
            await fail(error)
        }
    }

    func receiveText(_ text: String) async {
        guard !terminal else { return }
        let isFirst = !receivedFirstMessage
        receivedFirstMessage = true
        let data = Data(text.utf8)
        guard data.count <= maximumMessageBytes else {
            await fail(observationProtocolFailure("frameSize"))
            return
        }
        let message: Inbound
        do {
            message = try JSONDecoder().decode(Inbound.self, from: data)
        } catch {
            logger.debug(
                "Observation channel message could not be read",
                [
                    "connection_id": .private(connectionID),
                    "error.type": .type(of: error),
                ]
            )
            await fail(observationProtocolFailure("message"))
            return
        }
        switch message.type {
        case "observe.hello":
            guard isFirst else {
                await fail(observationProtocolFailure("hello"))
                return
            }
            await hello(message)
        case "observe.subscribe":
            await subscribe(message)
        case "observe.unsubscribe":
            guard let id = message.id, Self.isValidIdentifier(id) else {
                await fail(observationProtocolFailure("id"))
                return
            }
            await unsubscribe(id)
        case "observe.ping":
            guard let id = message.id, Self.isValidIdentifier(id) else {
                await fail(observationProtocolFailure("id"))
                return
            }
            await sendControl(PongMessage(id: id))
        default:
            await fail(observationProtocolFailure("type"))
        }
    }

    func receiveBinary() async {
        guard !terminal else { return }
        await fail(observationProtocolFailure("binary"))
    }

    /// The connection is gone: every subscription closes and the writer stops.
    func disconnect() async {
        terminal = true
        await outbox.finish()
        await closeAllSubscriptions()
    }

    // MARK: Client messages

    private func hello(_ message: Inbound) async {
        if let version = message.version {
            guard let major = UInt16(exactly: version.major),
                  let minor = UInt16(exactly: version.minor)
            else {
                await fail(observationProtocolFailure("version"))
                return
            }
            // The upgrade already chose the connection's version; the hello only repeats it.
            guard ProtocolVersion(major: major, minor: minor) == selectedVersion else {
                await fail(TrailError(
                    code: .protocolMismatch,
                    message: "The observation channel speaks another Trail protocol."
                ))
                return
            }
        }
        guard let announced = message.client else { return }
        if let instanceID = announced.instanceId {
            do {
                try validateObservationIdentity(instanceID, field: "client.instanceId")
            } catch {
                await fail(error)
                return
            }
            client = ObservationClientIdentity(
                kind: forcedClientKind ?? announced.kind ?? client.kind,
                instanceID: instanceID
            )
        } else if let kind = announced.kind {
            client = ObservationClientIdentity(kind: forcedClientKind ?? kind, instanceID: client.instanceID)
        }
    }

    private func subscribe(_ message: Inbound) async {
        guard let id = message.id, Self.isValidIdentifier(id) else {
            await fail(observationProtocolFailure("id"))
            return
        }
        guard entries[id] == nil else {
            // Not `observe.unsubscribed`: the live subscription with this id goes on.
            await refuse(id, subscribeFailure("duplicateId", message: "The subscription id is already in use."))
            return
        }
        guard entries.count < maximumSubscriptions else {
            await reject(id, subscribeFailure(
                "subscriptionLimit",
                message: "The connection reached its subscription limit."
            ))
            return
        }
        guard let topic = message.topic, let descriptor = context.registry.descriptor(named: topic) else {
            await reject(id, subscribeFailure("topic", message: "The observation topic is unknown."))
            return
        }
        let deviceSelector: String?
        switch descriptor.scope {
        case .global:
            guard message.deviceId == nil else {
                await reject(id, subscribeFailure("deviceId", message: "This topic does not take a device."))
                return
            }
            deviceSelector = nil
        case .device:
            guard let selector = message.deviceId, !selector.isEmpty else {
                await reject(id, subscribeFailure("deviceId", message: "This topic needs a device."))
                return
            }
            deviceSelector = selector
        }
        let parameters = message.params ?? [:]
        guard Self.areValidParameters(parameters) else {
            await reject(id, subscribeFailure("params", message: "The topic parameters are invalid."))
            return
        }
        var requestedResume: ObservationResume?
        if let requested = message.resume {
            guard let position = requested.revision ?? requested.offset,
                  !requested.epoch.isEmpty,
                  requested.epoch.utf8.count <= 1_024
            else {
                await reject(id, subscribeFailure("resume", message: "The resume cursor is invalid."))
                return
            }
            requestedResume = ObservationResume(epoch: requested.epoch, position: position)
        }
        let resume = requestedResume

        nextLane &+= 1
        let lane = nextLane
        await outbox.openLane(lane)
        // The open above may have let a disconnect or a second subscribe with this id in.
        guard !terminal, entries[id] == nil else {
            await outbox.closeLane(lane, final: nil, dropPending: true)
            return
        }
        entries[id] = Entry(lane: lane, topic: descriptor.name)
        let client = self.client
        entries[id]?.task = Task {
            await self.run(
                id: id,
                lane: lane,
                descriptor: descriptor,
                deviceSelector: deviceSelector,
                parameters: parameters,
                resume: resume,
                client: client
            )
        }
    }

    private func unsubscribe(_ id: String) async {
        guard let entry = entries.removeValue(forKey: id) else {
            await refuse(id, TrailError(
                code: .invalidArgument,
                message: "No live subscription has this id.",
                details: [.init(key: "field", value: "id")]
            ))
            return
        }
        let final: String?
        do {
            final = try encode(UnsubscribedMessage(id: id, reason: "client", error: nil))
        } catch {
            logger.debug(
                "Observation unsubscribed message could not be encoded",
                ["connection_id": .private(connectionID), "error": .type(of: error)]
            )
            final = nil
        }
        entry.task?.cancel()
        await outbox.closeLane(entry.lane, final: final, dropPending: true)
        await entry.subscription?.close()
    }

    // MARK: Forwarding

    private func run(
        id: String,
        lane: DaemonObservationChannelOutbox.Lane,
        descriptor: ObservationTopicDescriptor,
        deviceSelector: String?,
        parameters: [String: String],
        resume: ObservationResume?,
        client: ObservationClientIdentity
    ) async {
        let subscription: ObservationSubscription
        do {
            var deviceID: DeviceID?
            if let deviceSelector { deviceID = try await resolveDevice(deviceSelector) }
            let key = ObservationKey(topic: descriptor.name, deviceID: deviceID, parameters: parameters)
            subscription = try await context.hub.subscribe(
                key: key,
                topicClass: descriptor.topicClass,
                resume: resume,
                makeFeed: { try await descriptor.makeFeed(key, client) }
            )
        } catch {
            guard isCurrent(id, lane: lane), !Task.isCancelled else {
                logger.debug(
                    "Observation subscription open ended after the subscription was gone",
                    [
                        "connection_id": .private(connectionID),
                        "topic": .private(descriptor.name),
                        "error.type": .type(of: error),
                    ]
                )
                return
            }
            await end(id, lane: lane, reason: "error", error: observationPublicError(error))
            return
        }
        guard isCurrent(id, lane: lane), !Task.isCancelled else {
            await subscription.close()
            return
        }
        entries[id]?.subscription = subscription

        do {
            switch subscription.opening {
            case let .value(epoch, revision, body):
                guard try await deliver(
                    composeSubscribedValue(
                        id: id,
                        topic: descriptor.name,
                        epoch: epoch,
                        revision: revision,
                        body: body
                    ),
                    id: id,
                    lane: lane
                ) else { return await subscription.close() }
            case let .unchanged(epoch, revision):
                guard try await deliver(
                    encode(UnchangedMessage(id: id, topic: descriptor.name, epoch: epoch, revision: revision)),
                    id: id,
                    lane: lane
                ) else { return await subscription.close() }
            case let .position(epoch, offset, replay, resync):
                guard try await deliver(
                    encode(FlowSubscribedMessage(
                        id: id,
                        topic: descriptor.name,
                        epoch: epoch,
                        offset: offset,
                        resync: resync
                    )),
                    id: id,
                    lane: lane
                ) else { return await subscription.close() }
                for event in replay {
                    guard try await deliver(composeEvent(id: id, event: event), id: id, lane: lane) else {
                        return await subscription.close()
                    }
                }
            }

            for await message in subscription.messages {
                switch message {
                case let .state(revision, observedAt, body):
                    guard try await deliver(
                        composeState(id: id, revision: revision, observedAt: observedAt, body: body),
                        id: id,
                        lane: lane
                    ) else { return await subscription.close() }
                case let .event(event):
                    guard try await deliver(composeEvent(id: id, event: event), id: id, lane: lane) else {
                        return await subscription.close()
                    }
                case let .dropped(count):
                    guard try await deliver(
                        encode(DroppedMessage(id: id, count: count)),
                        id: id,
                        lane: lane
                    ) else { return await subscription.close() }
                case let .ended(reason, error):
                    await end(id, lane: lane, reason: reason.rawValue, error: error)
                    return
                }
            }
        } catch {
            await end(id, lane: lane, reason: "error", error: observationPublicError(error))
            return
        }
        // The messages ended without `.ended`: this connection closed the subscription itself.
        await subscription.close()
    }

    /// Queues one message of a live subscription. A message over the outbound limit ends the
    /// subscription (thrown); false means the subscription or the connection is gone.
    private func deliver(
        _ text: String,
        id: String,
        lane: DaemonObservationChannelOutbox.Lane
    ) async throws -> Bool {
        guard text.utf8.count <= maximumServerMessageBytes else {
            throw observationProtocolFailure("frameSize")
        }
        guard isCurrent(id, lane: lane) else { return false }
        return await outbox.send(text, lane: lane)
    }

    /// Ends one subscription from the daemon side: the client gets `observe.unsubscribed` after
    /// everything already queued for it.
    private func end(
        _ id: String,
        lane: DaemonObservationChannelOutbox.Lane,
        reason: String,
        error: TrailError?
    ) async {
        guard let entry = entries[id], entry.lane == lane else { return }
        entries[id] = nil
        if let error {
            logger.debug(
                "Observation subscription ended with an error",
                [
                    "connection_id": .private(connectionID),
                    "topic": .private(entry.topic),
                    "error.code": .public(error.code),
                ]
            )
        }
        let final: String?
        do {
            final = try encode(UnsubscribedMessage(
                id: id,
                reason: reason,
                error: error.map { DaemonWireMapper.errorModel($0, correlationID: id) }
            ))
        } catch {
            logger.debug(
                "Observation unsubscribed message could not be encoded",
                ["connection_id": .private(connectionID), "error": .type(of: error)]
            )
            final = nil
        }
        await outbox.closeLane(lane, final: final, dropPending: false)
        await entry.subscription?.close()
    }

    private func isCurrent(_ id: String, lane: DaemonObservationChannelOutbox.Lane) -> Bool {
        !terminal && entries[id]?.lane == lane
    }

    // MARK: Errors

    private func reject(_ id: String, _ error: TrailError) async {
        let field = error.details.first { $0.key == "field" }?.value ?? "unknown"
        logger.debug(
            "Observation subscribe rejected",
            [
                "connection_id": .private(connectionID),
                "error.code": .public(error.code),
                "field": .private(field),
            ]
        )
        await sendControl(UnsubscribedMessage(
            id: id,
            reason: "error",
            error: DaemonWireMapper.errorModel(error, correlationID: id)
        ))
    }

    /// A request the daemon refuses without ending anything: `observe.error` with the request's id.
    private func refuse(_ id: String, _ error: TrailError) async {
        let field = error.details.first { $0.key == "field" }?.value ?? "unknown"
        logger.debug(
            "Observation request refused",
            [
                "connection_id": .private(connectionID),
                "error.code": .public(error.code),
                "field": .private(field),
            ]
        )
        await sendControl(ErrorMessage(
            id: id,
            error: DaemonWireMapper.errorModel(error, correlationID: id)
        ))
    }

    /// A fatal protocol error: `observe.error` without an id, then the connection closes.
    private func fail(_ error: any Error) async {
        guard !terminal else { return }
        let failure = observationPublicError(error)
        logger.debug(
            "Observation channel ended with a protocol error",
            [
                "connection_id": .private(connectionID),
                "error.code": .public(failure.code),
            ]
        )
        // Terminal first: the error frame goes out before the subscriptions finish closing, and
        // no forwarder queues anything after it.
        terminal = true
        do {
            let text = try encode(ErrorMessage(
                id: nil,
                error: DaemonWireMapper.errorModel(failure, correlationID: connectionID)
            ))
            await outbox.sendControl(.init(text: text, terminal: true))
        } catch {
            logger.debug(
                "Observation error message could not be encoded",
                ["connection_id": .private(connectionID), "error": .type(of: error)]
            )
            await outbox.finish()
        }
        await closeAllSubscriptions()
    }

    private func closeAllSubscriptions() async {
        let closing = Array(entries.values)
        entries.removeAll()
        for entry in closing { entry.task?.cancel() }
        await withTaskGroup(of: Void.self) { group in
            for entry in closing {
                guard let subscription = entry.subscription else { continue }
                group.addTask { await subscription.close() }
            }
        }
    }

    private func subscribeFailure(_ field: String, message: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: message,
            details: [.init(key: "field", value: field)]
        )
    }

    // MARK: Encoding

    private func sendControl<Value: Encodable>(_ value: Value) async {
        do {
            await outbox.sendControl(.init(text: try encode(value), terminal: false))
        } catch {
            await fail(error)
        }
    }

    private func encode<Value: Encodable>(_ value: Value) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumServerMessageBytes else { throw observationProtocolFailure("frameSize") }
        return String(decoding: data, as: UTF8.self)
    }

    private func composeSubscribedValue(
        id: String,
        topic: String,
        epoch: String,
        revision: UInt64,
        body: Data
    ) -> String {
        Self.compose(
            head: "{\"type\":\"observe.subscribed\",\"id\":\(Self.jsonString(id)),"
                + "\"topic\":\(Self.jsonString(topic)),\"class\":\"state\","
                + "\"epoch\":\(Self.jsonString(epoch)),\"revision\":\(revision),\"value\":",
            body: body
        )
    }

    private func composeState(id: String, revision: UInt64, observedAt: UInt64, body: Data) -> String {
        Self.compose(
            head: "{\"type\":\"observe.state\",\"id\":\(Self.jsonString(id)),\"revision\":\(revision),"
                + "\"observedAtMonotonicNanoseconds\":\(observedAt),\"value\":",
            body: body
        )
    }

    private func composeEvent(id: String, event: ObservationFlowEvent) -> String {
        Self.compose(
            head: "{\"type\":\"observe.event\",\"id\":\(Self.jsonString(id)),"
                + "\"offset\":\(event.offset),\"event\":",
            body: event.body
        )
    }

    /// `head` + the already-encoded JSON body + `}`: one valid JSON object, body bytes untouched.
    static func compose(head: String, body: Data) -> String {
        var data = Data(head.utf8)
        data.reserveCapacity(data.count + body.count + 1)
        data.append(body)
        data.append(UInt8(ascii: "}"))
        return String(decoding: data, as: UTF8.self)
    }

    /// A JSON string literal (RFC 8259 escaping).
    static func jsonString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        result += "\""
        return result
    }

    static func isValidIdentifier(_ id: String) -> Bool {
        let bytes = id.utf8.count
        return bytes >= 1 && bytes <= DaemonObservationChannelProtocol.maximumIdentifierBytes
    }

    static func areValidParameters(_ parameters: [String: String]) -> Bool {
        guard parameters.count <= DaemonObservationChannelProtocol.maximumParameters else { return false }
        let limit = DaemonObservationChannelProtocol.maximumParameterBytes
        return parameters.allSatisfy { key, value in
            !key.isEmpty && key.utf8.count <= limit && value.utf8.count <= limit
        }
    }

    private func wireVersion(_ version: ProtocolVersion) -> DaemonObservationVersion {
        .init(major: Int(version.major), minor: Int(version.minor))
    }
}
