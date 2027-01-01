import Foundation
import TrailCoreAPI

protocol ScreenStreamReconnectClock: Sendable {
    func nowNanoseconds() async -> UInt64
    func sleep(nanoseconds: UInt64) async throws
}

struct ContinuousScreenStreamReconnectClock: ScreenStreamReconnectClock {
    private let clock: ContinuousClock

    init() {
        self.clock = ContinuousClock()
    }

    func nowNanoseconds() -> UInt64 {
        ScreenStreamProcessTimebase.nowNanoseconds()
    }

    func sleep(nanoseconds: UInt64) async throws {
        guard nanoseconds > 0 else { return }
        let bounded = min(nanoseconds, UInt64(Int64.max))
        try await clock.sleep(for: .nanoseconds(Int64(bounded)))
    }
}

private enum ScreenStreamProcessTimebase {
    static let clock = ContinuousClock()
    static let origin = clock.now

    static func nowNanoseconds() -> UInt64 {
        let components = origin.duration(to: clock.now).components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let nanoseconds = UInt64(components.attoseconds / 1_000_000_000)
        let (whole, multiplicationOverflow) = seconds.multipliedReportingOverflow(
            by: 1_000_000_000
        )
        guard !multiplicationOverflow else { return UInt64.max }
        let (value, additionOverflow) = whole.addingReportingOverflow(nanoseconds)
        return additionOverflow ? UInt64.max : value
    }
}

enum ScreenStreamProtocol {
    static let reconnectWindowNanoseconds: UInt64 = 3_000_000_000
    static let reconnectDelaysNanoseconds: [UInt64] = [
        0,
        100_000_000,
        300_000_000,
        800_000_000,
    ]

    static let maximumTextFrameBytes = 1_048_576
    private static let maximumDiscriminatorBytes = 64

    static func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        watch: Bool = false,
        socketFactory: any ScreenStreamSocketFactory = SystemScreenStreamSocketFactory(),
        clock: any ScreenStreamReconnectClock = ContinuousScreenStreamReconnectClock()
    ) async throws -> ScreenStream {
        let connected = try await connect(
            endpoint: endpoint,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            watch: watch,
            reconnected: false,
            timeoutNanoseconds: reconnectWindowNanoseconds,
            socketFactory: socketFactory
        )
        let state = ScreenStreamConnectionState(
            endpoint: endpoint,
            deviceID: connected.opened.deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            watch: watch,
            socketFactory: socketFactory,
            clock: clock,
            socket: connected.socket,
            opened: connected.opened
        )
        return ScreenStream(opened: connected.opened, state: state)
    }

    fileprivate static func connect(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        watch: Bool = false,
        reconnected: Bool,
        timeoutNanoseconds: UInt64,
        socketFactory: any ScreenStreamSocketFactory
    ) async throws -> (socket: any ScreenStreamSocket, opened: ScreenStreamOpened) {
        let socket = try await socketFactory.connect(
            to: endpoint,
            timeoutNanoseconds: timeoutNanoseconds
        )
        do {
            try Task.checkCancellation()
            // A watch can wait for the holder's Session indefinitely. Interrupt the socket
            // even before an event consumer exists to handle cancellation.
            let opened = try await withTaskCancellationHandler {
                try await handshake(
                    socket: socket,
                    endpoint: endpoint,
                    deviceID: deviceID,
                    clientKind: clientKind,
                    clientInstanceID: clientInstanceID,
                    watch: watch,
                    reconnected: reconnected
                )
            } onCancel: {
                Task { await socket.close() }
            }
            try Task.checkCancellation()
            return (socket, opened)
        } catch {
            await socket.close()
            throw normalize(error)
        }
    }

    fileprivate static func decodeActiveEvent(
        _ text: String,
        endpoint: DaemonEndpoint
    ) throws -> ScreenStreamWireEvent {
        try decodeEvent(text, endpoint: endpoint, phase: .active)
    }

    fileprivate static func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The screen stream was cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The screen stream connection failed.",
            retryable: true
        )
    }

    fileprivate static func canReconnect(after error: TrailClientError) -> Bool {
        guard error.retryable else { return false }
        switch error.code {
        case .daemonUnavailable, .hostTransportUnavailable, .timeout:
            return true
        default:
            return false
        }
    }

    fileprivate static func protocolError(field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid screen stream event.",
            details: [.init(key: "field", value: field)]
        )
    }

    fileprivate static func encode<Value: Encodable>(_ value: Value) throws -> String {
        do {
            let data = try JSONEncoder().encode(value)
            guard let text = String(data: data, encoding: .utf8) else {
                throw TrailClientError(
                    code: .internal,
                    message: "The screen stream request could not be encoded."
                )
            }
            return text
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw TrailClientError(
                code: .internal,
                message: "The screen stream request could not be encoded."
            )
        }
    }

    private enum DecodePhase {
        case preOpen
        case active
    }

    private static func decodeEvent(
        _ text: String,
        endpoint: DaemonEndpoint,
        phase: DecodePhase
    ) throws -> ScreenStreamWireEvent {
        guard let data = text.data(using: .utf8),
              data.count <= maximumTextFrameBytes
        else {
            throw protocolError(field: "frame_size")
        }

        let decoder = JSONDecoder()
        let discriminator: ScreenStreamEventDiscriminator
        do {
            discriminator = try decoder.decode(ScreenStreamEventDiscriminator.self, from: data)
        } catch {
            throw protocolError(field: "event_discriminator")
        }
        guard !discriminator.type.isEmpty,
              discriminator.type.utf8.count <= maximumDiscriminatorBytes
        else {
            throw protocolError(field: "event_type")
        }

        do {
            switch (phase, discriminator.type) {
            case (.preOpen, "stream.opened"):
                return .opened(try decoder.decode(
                    Components.Schemas.ScreenStreamOpenedEvent.self,
                    from: data
                ))
            case (.preOpen, "stream.error"):
                if let preOpen = try? decoder.decode(
                    Components.Schemas.ScreenStreamPreOpenErrorEvent.self,
                    from: data
                ) {
                    return .preOpenError(preOpen)
                }
                return .activeError(try decoder.decode(
                    Components.Schemas.ScreenStreamActiveErrorEvent.self,
                    from: data
                ))
            case (.active, "stream.keyframeRequested"):
                return .keyframeRequested(try decoder.decode(
                    Components.Schemas.ScreenStreamKeyframeRequestedEvent.self,
                    from: data
                ))
            case (.active, "stream.pong"):
                return .pong(try decoder.decode(
                    Components.Schemas.ScreenStreamPongEvent.self,
                    from: data
                ))
            case (.active, "stream.pointerAccepted"):
                return .pointerAccepted(try decoder.decode(
                    Components.Schemas.ScreenStreamPointerAcceptedEvent.self,
                    from: data
                ))
            case (.active, "stream.pointerRejected"):
                return .pointerRejected(try decoder.decode(
                    Components.Schemas.ScreenStreamPointerRejectedEvent.self,
                    from: data
                ))
            case (.active, "stream.commandAccepted"):
                return .commandAccepted(try decoder.decode(
                    Components.Schemas.ScreenStreamCommandAcceptedEvent.self,
                    from: data
                ))
            case (.active, "stream.commandRejected"):
                return .commandRejected(try decoder.decode(
                    Components.Schemas.ScreenStreamCommandRejectedEvent.self,
                    from: data
                ))
            case (.active, "stream.statistics"):
                return .statistics(try decoder.decode(
                    Components.Schemas.ScreenStreamStatisticsEvent.self,
                    from: data
                ))
            case (.active, "stream.touch"):
                return .touch(try decoder.decode(
                    Components.Schemas.ScreenStreamTouchEvent.self,
                    from: data
                ))
            case (.active, "stream.closed"):
                return .closed(try decoder.decode(
                    Components.Schemas.ScreenStreamClosedEvent.self,
                    from: data
                ))
            case (.active, "stream.error"):
                // A pre-open error is missing the fenced identity and therefore cannot decode as
                // this exact active DTO.
                return .activeError(try decoder.decode(
                    Components.Schemas.ScreenStreamActiveErrorEvent.self,
                    from: data
                ))
            default:
                throw protocolError(field: "event_phase_or_type")
            }
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw protocolError(field: "event")
        }
    }

    private static func handshake(
        socket: any ScreenStreamSocket,
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        watch: Bool,
        reconnected: Bool
    ) async throws -> ScreenStreamOpened {
        let requestID = UUID().uuidString.lowercased()
        let request = try GeneratedModelMapper.wireScreenStreamOpen(
            requestID: requestID,
            deviceID: deviceID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            watch: watch
        )
        try await socket.send(text: try encode(request))
        try Task.checkCancellation()
        let message = try await socket.receive()
        try Task.checkCancellation()
        guard case let .text(text) = message else {
            throw protocolError(field: "first_frame_type")
        }
        let event = try decodeEvent(text, endpoint: endpoint, phase: .preOpen)
        switch event {
        case let .opened(source):
            return try GeneratedModelMapper.screenStreamOpened(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedCorrelationID: requestID,
                reconnected: reconnected
            )
        case let .preOpenError(source):
            throw try GeneratedModelMapper.screenStreamPreOpenError(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedCorrelationID: requestID
            )
        case let .activeError(source):
            throw try GeneratedModelMapper.screenStreamAdmissionError(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedCorrelationID: requestID
            )
        default:
            throw protocolError(field: "first_event")
        }
    }
}

private struct ScreenStreamEventDiscriminator: Decodable {
    let type: String
}

enum ScreenStreamWireEvent: Sendable {
    case opened(Components.Schemas.ScreenStreamOpenedEvent)
    case keyframeRequested(Components.Schemas.ScreenStreamKeyframeRequestedEvent)
    case pong(Components.Schemas.ScreenStreamPongEvent)
    case pointerAccepted(Components.Schemas.ScreenStreamPointerAcceptedEvent)
    case pointerRejected(Components.Schemas.ScreenStreamPointerRejectedEvent)
    case commandAccepted(Components.Schemas.ScreenStreamCommandAcceptedEvent)
    case commandRejected(Components.Schemas.ScreenStreamCommandRejectedEvent)
    case statistics(Components.Schemas.ScreenStreamStatisticsEvent)
    case touch(Components.Schemas.ScreenStreamTouchEvent)
    case closed(Components.Schemas.ScreenStreamClosedEvent)
    case preOpenError(Components.Schemas.ScreenStreamPreOpenErrorEvent)
    case activeError(Components.Schemas.ScreenStreamActiveErrorEvent)

    var sequence: UInt64 {
        switch self {
        case let .opened(value): value.sequence
        case let .keyframeRequested(value): value.sequence
        case let .pong(value): value.sequence
        case let .pointerAccepted(value): value.sequence
        case let .pointerRejected(value): value.sequence
        case let .commandAccepted(value): value.sequence
        case let .commandRejected(value): value.sequence
        case let .statistics(value): value.sequence
        case let .touch(value): value.sequence
        case let .closed(value): value.sequence
        case let .preOpenError(value): value.sequence
        case let .activeError(value): value.sequence
        }
    }
}

private actor ScreenStreamControlResult {
    private var result: Result<Void, TrailClientError>?
    private var waiter: CheckedContinuation<Result<Void, TrailClientError>, Never>?

    func wait() async -> Result<Void, TrailClientError> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }

    func resolve(_ result: Result<Void, TrailClientError>) {
        guard self.result == nil else { return }
        self.result = result
        let waiter = self.waiter
        self.waiter = nil
        waiter?.resume(returning: result)
    }
}

actor ScreenStreamConnectionState {
    private struct ReconnectPlan: Sendable, Equatable {
        let attempt: Int
        let delayNanoseconds: UInt64
        let deadlineNanoseconds: UInt64
        let error: TrailClientError

        static func == (lhs: ReconnectPlan, rhs: ReconnectPlan) -> Bool {
            lhs.attempt == rhs.attempt
                && lhs.delayNanoseconds == rhs.delayNanoseconds
                && lhs.deadlineNanoseconds == rhs.deadlineNanoseconds
        }
    }

    private enum Phase: Sendable {
        case active
        case reconnecting(ReconnectPlan)
        case closing(requestID: String)
        case terminal(Result<Void, TrailClientError>)
    }

    private enum PendingControl: Sendable, Equatable {
        case keyframe
        case ping(clientSentAtMonotonicNanoseconds: UInt64)
        case pointer(ScreenPointerEvent)
        case command(ScreenStreamCommand)
    }

    private static let maximumPendingControls = 2
    private static let maximumPendingEvents = 8
    private static let maximumTerminalWaiters = 4

    private let endpoint: DaemonEndpoint
    private let deviceID: String
    private let clientKind: TrailClientKind
    private let clientInstanceID: String
    /// A watch-only stream ends with the Session it shows: it never reconnects, its viewer opens
    /// a new one.
    private let watch: Bool
    private let socketFactory: any ScreenStreamSocketFactory
    private let clock: any ScreenStreamReconnectClock
    private let fencedSessionID: String
    private let fencedGeneration: UInt64

    private var socket: (any ScreenStreamSocket)?
    private var connectionToken = UUID()
    private var currentOpened: ScreenStreamOpened
    private var phase: Phase = .active
    private var cleanupCompleted = false
    private var pendingEvents: [ScreenStreamEvent]
    private var consumerID: UUID?
    private var consumerNextInFlight = false
    private var controlSequence: UInt64 = 1
    private var pendingControlRequests: [String: PendingControl] = [:]
    private var controlResults: [String: ScreenStreamControlResult] = [:]
    private var mediaEpoch: ScreenStreamEpoch?
    private var mediaSequence: UInt64?
    private var mediaCapturedAtNanoseconds: UInt64?
    private var mediaKind: ScreenStreamChunkKind?
    private var mediaGeometry: ScreenStreamGeometry?
    private var configurationEpoch: ScreenStreamEpoch?
    private var readyEpoch: ScreenStreamEpoch?
    private var receiveToken: UUID?
    private var terminalWaiters: [CheckedContinuation<Result<Void, TrailClientError>, Never>] = []

    init(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        watch: Bool = false,
        socketFactory: any ScreenStreamSocketFactory,
        clock: any ScreenStreamReconnectClock,
        socket: any ScreenStreamSocket,
        opened: ScreenStreamOpened
    ) {
        self.endpoint = endpoint
        self.deviceID = deviceID
        self.clientKind = clientKind
        self.clientInstanceID = clientInstanceID
        self.watch = watch
        self.socketFactory = socketFactory
        self.clock = clock
        self.socket = socket
        self.currentOpened = opened
        self.fencedSessionID = opened.sessionID
        self.fencedGeneration = opened.generation
        self.pendingEvents = [.opened(opened)]
    }

    func next(iteratorID: UUID) async throws -> ScreenStreamEvent? {
        if let consumerID, consumerID != iteratorID {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream supports exactly one event consumer."
            )
        }
        guard !consumerNextInFlight else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream event consumer may await only one event at a time."
            )
        }
        consumerID = iteratorID
        consumerNextInFlight = true
        defer { consumerNextInFlight = false }

        return try await withTaskCancellationHandler {
            if Task.isCancelled {
                await cancelFromConsumer()
            }
            return try await nextEvent()
        } onCancel: {
            Task { await self.cancelFromConsumer() }
        }
    }

    func requestKeyframe() async throws {
        try await sendControl(.keyframe)
    }

    /// The daemon sends no answer, so nothing stays pending. A failed send ends with the
    /// connection, which the event reader finds and handles.
    func setRate(maximumFramesPerSecond: Int?) async throws {
        guard case .active = phase, let socket else { throw terminalOrUnavailable() }
        try await socket.send(text: ScreenStreamProtocol.encode(
            GeneratedModelMapper.wireScreenStreamSetRate(
                requestID: UUID().uuidString.lowercased(),
                maximumFramesPerSecond: maximumFramesPerSecond
            )
        ))
    }

    func ping() async throws {
        try await sendControl(.ping(
            clientSentAtMonotonicNanoseconds: await clock.nowNanoseconds()
        ))
    }

    func sendPointer(_ event: ScreenPointerEvent) async throws {
        guard !pendingControlRequests.values.contains(where: { control in
            switch control {
            case .pointer, .command: true
            case .keyframe, .ping: false
            }
        }) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream allows only one pointer phase in flight."
            )
        }

        let result = ScreenStreamControlResult()
        try await sendControl(.pointer(event), controlResult: result)
        try await result.wait().get()
    }

    func sendCommand(_ command: ScreenStreamCommand) async throws {
        guard !pendingControlRequests.values.contains(where: { control in
            switch control {
            case .pointer, .command: true
            case .keyframe, .ping: false
            }
        }) else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream allows only one interactive command in flight."
            )
        }

        let result = ScreenStreamControlResult()
        try await sendControl(.command(command), controlResult: result)
        try await result.wait().get()
    }

    func close() async throws {
        try await withTaskCancellationHandler {
            try await closeConnection()
        } onCancel: {
            Task { await self.cancelClose() }
        }
    }

    private func sendControl(_ control: PendingControl) async throws {
        _ = try await sendControl(control, controlResult: nil)
    }

    @discardableResult
    private func sendControl(
        _ control: PendingControl,
        controlResult: ScreenStreamControlResult?
    ) async throws -> String {
        guard case .active = phase, let socket else {
            throw terminalOrUnavailable()
        }
        guard pendingControlRequests.count < Self.maximumPendingControls else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A screen stream allows at most two pending control requests."
            )
        }

        let requestID = UUID().uuidString.lowercased()
        let text: String
        switch control {
        case .keyframe:
            text = try ScreenStreamProtocol.encode(
                GeneratedModelMapper.wireScreenStreamRequestKeyframe(requestID: requestID)
            )
        case let .ping(clientSentAtMonotonicNanoseconds):
            text = try ScreenStreamProtocol.encode(
                GeneratedModelMapper.wireScreenStreamPing(
                    requestID: requestID,
                    clientSentAtMonotonicNanoseconds: clientSentAtMonotonicNanoseconds
                )
            )
        case let .pointer(event):
            text = try ScreenStreamProtocol.encode(
                GeneratedModelMapper.wireScreenStreamPointer(
                    requestID: requestID,
                    event: event
                )
            )
        case let .command(command):
            text = try ScreenStreamProtocol.encode(
                GeneratedModelMapper.wireScreenStreamCommand(
                    requestID: requestID,
                    command: command
                )
            )
        }

        let token = connectionToken
        pendingControlRequests[requestID] = control
        if let controlResult {
            controlResults[requestID] = controlResult
        }
        do {
            try await socket.send(text: text)
            guard isCurrentConnection(socket: socket, token: token), case .active = phase else {
                throw terminalOrUnavailable()
            }
        } catch {
            if isCurrentConnection(socket: socket, token: token), case .active = phase {
                pendingControlRequests.removeValue(forKey: requestID)
                if let result = controlResults.removeValue(forKey: requestID) {
                    await result.resolve(.failure(ScreenStreamProtocol.normalize(error)))
                }
                let normalized = ScreenStreamProtocol.normalize(error)
                if canReconnect(after: normalized) {
                    try enqueuePending(try await beginReconnect(after: normalized))
                } else {
                    await finish(.failure(normalized))
                }
                throw normalized
            }
            throw terminalOrUnavailable()
        }
        return requestID
    }

    private func nextEvent() async throws -> ScreenStreamEvent? {
        while true {
            if !pendingEvents.isEmpty {
                return pendingEvents.removeFirst()
            }

            switch phase {
            case .active:
                if let event = try await receiveOne() { return event }
            case let .reconnecting(plan):
                return try await reconnect(using: plan)
            case .closing:
                if receiveToken != nil {
                    try await waitForTerminalCancellationAware().get()
                    return nil
                }
                if let event = try await receiveOne() { return event }
            case let .terminal(result):
                if !cleanupCompleted {
                    try await waitForTerminalCancellationAware().get()
                } else {
                    try result.get()
                }
                return nil
            }
        }
    }

    private func receiveOne() async throws -> ScreenStreamEvent? {
        guard receiveToken == nil, let socket else {
            throw ScreenStreamProtocol.protocolError(field: "receive_state")
        }
        let token = connectionToken
        receiveToken = token
        let message: ScreenStreamSocketMessage
        do {
            message = try await socket.receive()
        } catch {
            completeReceive(token: token)
            guard isCurrentConnection(socket: socket, token: token) else { return nil }
            return try await handleConnectionFailure(error)
        }
        completeReceive(token: token)
        guard isCurrentConnection(socket: socket, token: token) else { return nil }

        do {
            switch message {
            case let .binary(data):
                // Media the daemon wrote before it read our `stream.close` is still in flight
                // while we wait for `stream.closed`: it is well-formed and owed to nobody, so it
                // is decoded (a malformed frame still fails) and dropped. Any other phase has no
                // business receiving media.
                let closing: Bool
                switch phase {
                case .active: closing = false
                case .closing: closing = true
                case .reconnecting, .terminal:
                    throw ScreenStreamProtocol.protocolError(field: "binary_event_phase")
                }
                let decoded = try ScreenStreamBinaryCodec.decodeTagged(data)
                if closing { return nil }
                guard !decoded.companion else {
                    guard decoded.chunk.codec == .h264,
                          decoded.chunk.format == .avcc
                    else {
                        throw ScreenStreamProtocol.protocolError(field: "companion_media_profile")
                    }
                    return .companion(decoded.chunk)
                }
                return try validateMedia(decoded.chunk)
            case let .text(text):
                return try await handleText(text)
            }
        } catch {
            return try await handleConnectionFailure(error)
        }
    }

    private func handleText(_ text: String) async throws -> ScreenStreamEvent? {
        let event = try ScreenStreamProtocol.decodeActiveEvent(text, endpoint: endpoint)
        let (expectedSequence, overflow) = controlSequence.addingReportingOverflow(1)
        guard !overflow, event.sequence == expectedSequence else {
            throw ScreenStreamProtocol.protocolError(field: "sequence")
        }
        controlSequence = expectedSequence

        switch event {
        case let .statistics(source):
            let statistics = try GeneratedModelMapper.screenStreamStatisticsEvent(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            if let mediaEpoch, statistics.epoch < mediaEpoch {
                throw ScreenStreamProtocol.protocolError(field: "statistics_epoch")
            }
            return .statistics(statistics)
        case let .touch(source):
            return .touch(try GeneratedModelMapper.screenStreamTouchEvent(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            ))
        case let .keyframeRequested(source):
            try GeneratedModelMapper.validateScreenStreamKeyframeRequested(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            guard pendingControlRequests.removeValue(forKey: source.correlationId) == .keyframe else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            return nil
        case let .pong(source):
            guard case let .ping(clientSentAtMonotonicNanoseconds)? =
                pendingControlRequests[source.correlationId]
            else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            try GeneratedModelMapper.validateScreenStreamPong(
                source,
                expectedClientSentAtMonotonicNanoseconds: clientSentAtMonotonicNanoseconds,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            guard pendingControlRequests.removeValue(forKey: source.correlationId) != nil else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            return nil
        case let .pointerAccepted(source):
            guard case let .pointer(expected)? = pendingControlRequests[source.correlationId],
                  let result = controlResults[source.correlationId]
            else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            try GeneratedModelMapper.validateScreenStreamPointerAccepted(
                source,
                expected: expected,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            pendingControlRequests.removeValue(forKey: source.correlationId)
            controlResults.removeValue(forKey: source.correlationId)
            await result.resolve(.success(()))
            return nil
        case let .pointerRejected(source):
            guard case let .pointer(expected)? = pendingControlRequests[source.correlationId],
                  let result = controlResults[source.correlationId]
            else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            let error = try GeneratedModelMapper.screenStreamPointerRejected(
                source,
                expected: expected,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            pendingControlRequests.removeValue(forKey: source.correlationId)
            controlResults.removeValue(forKey: source.correlationId)
            await result.resolve(.failure(error))
            return nil
        case let .commandAccepted(source):
            guard case let .command(expected)? = pendingControlRequests[source.correlationId],
                  let result = controlResults[source.correlationId]
            else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            try GeneratedModelMapper.validateScreenStreamCommandAccepted(
                source,
                expected: expected,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            pendingControlRequests.removeValue(forKey: source.correlationId)
            controlResults.removeValue(forKey: source.correlationId)
            await result.resolve(.success(()))
            return nil
        case let .commandRejected(source):
            guard case let .command(expected)? = pendingControlRequests[source.correlationId],
                  let result = controlResults[source.correlationId]
            else {
                throw ScreenStreamProtocol.protocolError(field: "control_correlation_id")
            }
            let error = try GeneratedModelMapper.screenStreamCommandRejected(
                source,
                expected: expected,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            pendingControlRequests.removeValue(forKey: source.correlationId)
            controlResults.removeValue(forKey: source.correlationId)
            await result.resolve(.failure(error))
            return nil
        case let .closed(source):
            let closed = try GeneratedModelMapper.screenStreamClosed(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            if case let .closing(requestID) = phase, source.correlationId != requestID {
                throw ScreenStreamProtocol.protocolError(field: "close_correlation_id")
            }
            await finish(.success(()))
            return .closed(closed)
        case let .activeError(source):
            let error = try GeneratedModelMapper.screenStreamActiveError(
                source,
                expectedVersion: endpoint.protocolVersion,
                expectedStreamID: currentOpened.streamID,
                expectedDeviceID: currentOpened.deviceID,
                expectedSessionID: currentOpened.sessionID,
                expectedGeneration: currentOpened.generation
            )
            await finish(.failure(error))
            throw error
        case .opened, .preOpenError:
            throw ScreenStreamProtocol.protocolError(field: "event_phase")
        }
    }

    private func validateMedia(_ chunk: EncodedScreenChunk) throws -> ScreenStreamEvent {
        // H.264 and HEVC both travel length-prefixed (AVCC framing); the configuration chunk
        // carries avcC or hvcC respectively. Annex B never reaches the client.
        guard chunk.codec == .h264 || chunk.codec == .hevc, chunk.format == .avcc else {
            throw ScreenStreamProtocol.protocolError(field: "media_profile")
        }

        if let mediaEpoch {
            guard chunk.epoch >= mediaEpoch else {
                throw ScreenStreamProtocol.protocolError(field: "media_epoch")
            }
            if chunk.epoch == mediaEpoch {
                guard let mediaSequence, chunk.sequence > mediaSequence else {
                    throw ScreenStreamProtocol.protocolError(field: "media_sequence")
                }
                guard let mediaCapturedAtNanoseconds, let mediaKind else {
                    throw ScreenStreamProtocol.protocolError(field: "media_timestamp")
                }
                let advancesTimestamp =
                    chunk.capturedAtMonotonicNanoseconds > mediaCapturedAtNanoseconds
                let isAssociatedKeyframe =
                    mediaKind == .configuration
                    && chunk.kind == .keyframe
                    && chunk.capturedAtMonotonicNanoseconds == mediaCapturedAtNanoseconds
                guard advancesTimestamp || isAssociatedKeyframe else {
                    throw ScreenStreamProtocol.protocolError(field: "media_timestamp")
                }
                guard chunk.geometry == mediaGeometry else {
                    throw ScreenStreamProtocol.protocolError(field: "media_geometry")
                }
            } else {
                guard chunk.kind == .configuration else {
                    throw ScreenStreamProtocol.protocolError(field: "epoch_configuration")
                }
                configurationEpoch = nil
                readyEpoch = nil
            }
        } else if chunk.kind != .configuration {
            throw ScreenStreamProtocol.protocolError(field: "initial_configuration")
        }

        mediaEpoch = chunk.epoch
        mediaSequence = chunk.sequence
        mediaCapturedAtNanoseconds = chunk.capturedAtMonotonicNanoseconds
        mediaKind = chunk.kind
        mediaGeometry = chunk.geometry
        switch chunk.kind {
        case .configuration:
            configurationEpoch = chunk.epoch
            readyEpoch = nil
        case .keyframe:
            guard configurationEpoch == chunk.epoch else {
                throw ScreenStreamProtocol.protocolError(field: "keyframe_configuration")
            }
            if readyEpoch != chunk.epoch {
                readyEpoch = chunk.epoch
                try enqueuePending(.ready(ScreenStreamReady(
                    epoch: chunk.epoch,
                    sequence: chunk.sequence,
                    geometry: chunk.geometry
                )))
            }
        case .delta:
            guard readyEpoch == chunk.epoch else {
                throw ScreenStreamProtocol.protocolError(field: "delta_readiness")
            }
        }
        return .chunk(chunk)
    }

    private func reconnect(using plan: ReconnectPlan) async throws -> ScreenStreamEvent? {
        let attemptToken = connectionToken
        do {
            try await clock.sleep(nanoseconds: plan.delayNanoseconds)
            try Task.checkCancellation()
            guard isCurrentReconnect(plan, token: attemptToken) else {
                throw terminalOrUnavailable()
            }
            let now = await clock.nowNanoseconds()
            guard isCurrentReconnect(plan, token: attemptToken) else {
                throw terminalOrUnavailable()
            }
            guard now <= plan.deadlineNanoseconds else {
                throw TrailClientError(
                    code: .timeout,
                    message: "The screen stream reconnect window expired."
                )
            }

            let connected = try await ScreenStreamProtocol.connect(
                endpoint: endpoint,
                deviceID: deviceID,
                clientKind: clientKind,
                clientInstanceID: clientInstanceID,
                reconnected: true,
                timeoutNanoseconds: plan.deadlineNanoseconds - now,
                socketFactory: socketFactory
            )
            guard isCurrentReconnect(plan, token: attemptToken) else {
                await connected.socket.close()
                throw terminalOrUnavailable()
            }
            let completedAt = await clock.nowNanoseconds()
            guard isCurrentReconnect(plan, token: attemptToken) else {
                await connected.socket.close()
                throw terminalOrUnavailable()
            }
            guard completedAt <= plan.deadlineNanoseconds else {
                await connected.socket.close()
                throw TrailClientError(
                    code: .timeout,
                    message: "The screen stream reconnect window expired."
                )
            }
            guard connected.opened.deviceID == deviceID,
                  connected.opened.sessionID == fencedSessionID,
                  connected.opened.generation == fencedGeneration
            else {
                await connected.socket.close()
                throw ScreenStreamProtocol.protocolError(field: "reconnect_identity")
            }

            socket = connected.socket
            connectionToken = UUID()
            currentOpened = connected.opened
            phase = .active
            resetConnectionValidation()
            return .opened(connected.opened)
        } catch {
            if case .terminal = phase {
                try await waitForTerminalCancellationAware().get()
                return nil
            }
            let normalized = ScreenStreamProtocol.normalize(error)
            guard isCurrentReconnect(plan, token: attemptToken),
                  canReconnect(after: normalized),
                  plan.attempt < ScreenStreamProtocol.reconnectDelaysNanoseconds.count
            else {
                await finish(.failure(normalized))
                throw normalized
            }
            let nextDelay = ScreenStreamProtocol.reconnectDelaysNanoseconds[plan.attempt]
            let now = await clock.nowNanoseconds()
            guard isCurrentReconnect(plan, token: attemptToken) else {
                throw terminalOrUnavailable()
            }
            let (nextStart, overflow) = now.addingReportingOverflow(nextDelay)
            guard !overflow, nextStart <= plan.deadlineNanoseconds else {
                let timeout = TrailClientError(
                    code: .timeout,
                    message: "The screen stream reconnect window expired."
                )
                await finish(.failure(timeout))
                throw timeout
            }
            let next = ReconnectPlan(
                attempt: plan.attempt + 1,
                delayNanoseconds: nextDelay,
                deadlineNanoseconds: plan.deadlineNanoseconds,
                error: normalized
            )
            phase = .reconnecting(next)
            return .reconnecting(reconnectEvent(next))
        }
    }

    private func handleConnectionFailure(_ error: any Error) async throws -> ScreenStreamEvent? {
        if case .terminal = phase {
            try await waitForTerminalCancellationAware().get()
            return nil
        }
        let normalized = ScreenStreamProtocol.normalize(error)
        guard case .active = phase, canReconnect(after: normalized) else {
            await finish(.failure(normalized))
            throw normalized
        }
        return try await beginReconnect(after: normalized)
    }

    private func canReconnect(after error: TrailClientError) -> Bool {
        !watch && ScreenStreamProtocol.canReconnect(after: error)
    }

    private func beginReconnect(after error: TrailClientError) async throws -> ScreenStreamEvent {
        guard case .active = phase,
              canReconnect(after: error),
              let currentSocket = socket
        else {
            throw terminalOrUnavailable()
        }
        let token = connectionToken
        let now = await clock.nowNanoseconds()
        guard isCurrentConnection(socket: currentSocket, token: token), case .active = phase else {
            throw terminalOrUnavailable()
        }
        let (deadline, overflow) = now.addingReportingOverflow(
            ScreenStreamProtocol.reconnectWindowNanoseconds
        )
        let plan = ReconnectPlan(
            attempt: 1,
            delayNanoseconds: ScreenStreamProtocol.reconnectDelaysNanoseconds[0],
            deadlineNanoseconds: overflow ? UInt64.max : deadline,
            error: error
        )
        socket = nil
        connectionToken = UUID()
        phase = .reconnecting(plan)
        await failPendingControlResults(with: error)
        resetConnectionValidation()
        await currentSocket.close()
        if case .terminal = phase {
            try await waitForTerminalCancellationAware().get()
            throw terminalOrUnavailable()
        }
        return .reconnecting(reconnectEvent(plan))
    }

    private func reconnectEvent(_ plan: ReconnectPlan) -> ScreenStreamReconnect {
        ScreenStreamReconnect(
            attempt: plan.attempt,
            delayMilliseconds: plan.delayNanoseconds / 1_000_000,
            cause: plan.error.code
        )
    }

    private func closeConnection() async throws {
        switch phase {
        case .terminal:
            return try await waitForTerminalCancellationAware().get()
        case .reconnecting:
            await finish(.success(()))
            return
        case .closing:
            return try await waitForTerminalCancellationAware().get()
        case .active:
            break
        }

        guard let socket else {
            await finish(.success(()))
            return
        }
        let token = connectionToken
        let requestID = UUID().uuidString.lowercased()
        let text = try ScreenStreamProtocol.encode(
            GeneratedModelMapper.wireScreenStreamClose(requestID: requestID)
        )
        phase = .closing(requestID: requestID)
        do {
            try await socket.send(text: text)
            guard isCurrentConnection(socket: socket, token: token) else {
                return try await waitForTerminalCancellationAware().get()
            }
        } catch {
            guard isCurrentConnection(socket: socket, token: token) else {
                return try await waitForTerminalCancellationAware().get()
            }
            let normalized = ScreenStreamProtocol.normalize(error)
            await finish(.failure(normalized))
            throw normalized
        }

        if receiveToken != nil {
            return try await waitForTerminalCancellationAware().get()
        }
        while true {
            if case .terminal = phase {
                return try await waitForTerminalCancellationAware().get()
            }
            if let event = try await receiveOne(), case .closed = event {
                try enqueuePending(event)
            }
        }
    }

    private func cancelClose() async {
        await finish(.failure(TrailClientError(
            code: .cancelled,
            message: "Closing the screen stream was cancelled."
        )))
    }

    private func cancelFromConsumer() async {
        await finish(.failure(TrailClientError(
            code: .cancelled,
            message: "The screen stream consumer was cancelled."
        )))
    }

    func cancelFromDeinit() async {
        await finish(.failure(TrailClientError(
            code: .cancelled,
            message: "The screen stream was released without an explicit close."
        )))
    }

    private func waitForTerminalCancellationAware() async -> Result<Void, TrailClientError> {
        await withTaskCancellationHandler {
            if Task.isCancelled { await cancelClose() }
            return await waitForTerminal()
        } onCancel: {
            Task { await self.cancelClose() }
        }
    }

    private func waitForTerminal() async -> Result<Void, TrailClientError> {
        if case let .terminal(result) = phase, cleanupCompleted { return result }
        guard terminalWaiters.count < Self.maximumTerminalWaiters else {
            return .failure(TrailClientError(
                code: .invalidArgument,
                message: "Too many concurrent screen stream close waiters."
            ))
        }
        return await withCheckedContinuation { continuation in
            terminalWaiters.append(continuation)
        }
    }

    private func completeReceive(token: UUID) {
        guard receiveToken == token else { return }
        receiveToken = nil
    }

    private func finish(_ result: Result<Void, TrailClientError>) async {
        guard case .terminal = phase else {
            phase = .terminal(result)
            cleanupCompleted = false
            let pointerError: TrailClientError
            switch result {
            case .success:
                pointerError = TrailClientError(
                    code: .cancelled,
                    message: "The screen stream closed before the pointer phase completed."
                )
            case let .failure(error):
                pointerError = error
            }
            await failPendingControlResults(with: pointerError)
            pendingControlRequests.removeAll(keepingCapacity: false)
            let socketToClose = socket
            socket = nil
            connectionToken = UUID()
            receiveToken = nil
            if let socketToClose {
                await socketToClose.close()
            }
            cleanupCompleted = true
            let waiters = terminalWaiters
            terminalWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters { waiter.resume(returning: result) }
            return
        }
    }

    private func enqueuePending(_ event: ScreenStreamEvent) throws {
        guard pendingEvents.count < Self.maximumPendingEvents else {
            throw ScreenStreamProtocol.protocolError(field: "client_event_buffer")
        }
        pendingEvents.append(event)
    }

    private func isCurrentConnection(socket: any ScreenStreamSocket, token: UUID) -> Bool {
        guard token == connectionToken, let current = self.socket else { return false }
        return ObjectIdentifier(current) == ObjectIdentifier(socket)
    }

    private func isCurrentReconnect(_ plan: ReconnectPlan, token: UUID) -> Bool {
        guard token == connectionToken, case let .reconnecting(current) = phase else {
            return false
        }
        return current == plan
    }

    private func resetConnectionValidation() {
        controlSequence = 1
        pendingControlRequests.removeAll(keepingCapacity: false)
        mediaEpoch = nil
        mediaSequence = nil
        mediaCapturedAtNanoseconds = nil
        mediaKind = nil
        mediaGeometry = nil
        configurationEpoch = nil
        readyEpoch = nil
        pendingEvents.removeAll { event in
            if case .ready = event { return true }
            return false
        }
    }

    private func failPendingControlResults(with error: TrailClientError) async {
        let results = Array(controlResults.values)
        controlResults.removeAll(keepingCapacity: false)
        for result in results {
            await result.resolve(.failure(error))
        }
    }

    private func terminalOrUnavailable() -> TrailClientError {
        if case let .terminal(result) = phase {
            switch result {
            case .success:
                return TrailClientError(code: .cancelled, message: "The screen stream is closed.")
            case let .failure(error):
                return error
            }
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The screen stream is reconnecting or closing.",
            retryable: true
        )
    }
}
