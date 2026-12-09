import Foundation

public final class NetworkEventStream: Sendable {
    public let opened: NetworkEventStreamOpened
    public let events: AsyncThrowingStream<NetworkEventStreamEvent, any Error>

    private let state: NetworkEventStreamState

    init(
        opened: NetworkEventStreamOpened,
        events: AsyncThrowingStream<NetworkEventStreamEvent, any Error>,
        state: NetworkEventStreamState
    ) {
        self.opened = opened
        self.events = events
        self.state = state
    }

    /// Requests a terminal close and releases the connection-scoped Session. Idempotent.
    public func close() async throws {
        try await state.close()
    }

    deinit {
        let state = self.state
        Task { await state.cancelFromDeinit() }
    }
}

enum NetworkEventStreamProtocol {
    private static let maximumTextFrameBytes = 1_048_576
    private static let maximumDiscriminatorBytes = 64

    private struct Discriminator: Decodable {
        let type: String
    }

    private struct OpenRequest: Encodable {
        let type = "network.events.open"
        let requestId: String
        let deviceId: String
        let trafficId: String
        let clientKind: TrailClientKind
        let clientInstanceId: String
    }

    fileprivate struct CloseRequest: Encodable {
        let type = "network.events.close"
        let requestId: String
    }

    private struct OpenedMessage: Decodable {
        let type: String
        let version: TrailProtocolVersion
        let sequence: UInt64
        let correlationId: String
        let streamId: String
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let trafficId: String
    }

    private struct EventMessage: Decodable {
        let type: String
        let version: TrailProtocolVersion
        let sequence: UInt64
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let event: NetworkEvent
    }

    private struct DroppedMessage: Decodable {
        let type: String
        let version: TrailProtocolVersion
        let sequence: UInt64
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let count: UInt64
    }

    private struct ClosedMessage: Decodable {
        let type: String
        let version: TrailProtocolVersion
        let sequence: UInt64
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let reason: NetworkEventStreamCloseReason
    }

    private struct ErrorMessage: Decodable {
        let type: String
        let version: TrailProtocolVersion
        let sequence: UInt64
        let correlationId: String
        let streamId: String?
        let deviceId: String?
        let trafficId: String?
        let error: ErrorPayload
    }

    private struct ErrorPayload: Decodable {
        let code: String
        let message: String
        let retryable: Bool
        let correlationId: String?
        let details: [TrailErrorDetail]?
        let causes: [String]?

        func clientError(fallbackCorrelationID: String) -> TrailClientError {
            TrailClientError(
                code: TrailClientErrorCode(rawValue: code) ?? .internal,
                message: message,
                retryable: retryable,
                correlationID: correlationId ?? fallbackCorrelationID,
                details: details ?? [],
                causes: causes?.map { TrailClientErrorCode(rawValue: $0) ?? .internal } ?? []
            )
        }
    }

    static func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        trafficID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        factory: any NetworkEventSocketFactory = SystemNetworkEventSocketFactory(),
        requestID: String = UUID().uuidString.lowercased()
    ) async throws -> NetworkEventStream {
        try validateIdentity(deviceID, field: "deviceId", maximumBytes: 1_024)
        try validateIdentity(trafficID, field: "trafficId", maximumBytes: 255)
        try validateIdentity(clientInstanceID, field: "clientInstanceId", maximumBytes: 255)

        let socket = try await factory.connect(to: endpoint)
        do {
            let open = OpenRequest(
                requestId: requestID,
                deviceId: deviceID,
                trafficId: trafficID,
                clientKind: clientKind,
                clientInstanceId: clientInstanceID
            )
            try await socket.send(text: try encode(open))
            let first = try await receiveText(from: socket)
            let discriminator = try decode(Discriminator.self, from: first, field: "firstFrame")
            if discriminator.type == "network.events.error" {
                let failure = try decode(ErrorMessage.self, from: first, field: "firstError")
                try validateCommon(
                    version: failure.version,
                    sequence: failure.sequence,
                    expectedSequence: 1,
                    protocolVersion: endpoint.protocolVersion
                )
                guard failure.correlationId == requestID,
                      failure.streamId == nil,
                      failure.deviceId == nil,
                      failure.trafficId == nil
                else { throw protocolError("firstErrorIdentity") }
                throw failure.error.clientError(fallbackCorrelationID: failure.correlationId)
            }
            guard discriminator.type == "network.events.opened" else {
                throw protocolError("firstEvent")
            }
            let source = try decode(OpenedMessage.self, from: first, field: "opened")
            try validateCommon(
                version: source.version,
                sequence: source.sequence,
                expectedSequence: 1,
                protocolVersion: endpoint.protocolVersion
            )
            guard source.correlationId == requestID,
                  source.trafficId == trafficID
            else { throw protocolError("openedIdentity") }
            try validateResolvedDeviceID(source.deviceId, context: "network.events")
            try validateIdentity(source.streamId, field: "streamId", maximumBytes: 255)
            try validateIdentity(source.sessionId, field: "sessionId", maximumBytes: 255)

            let opened = NetworkEventStreamOpened(
                streamID: source.streamId,
                deviceID: source.deviceId,
                sessionID: source.sessionId,
                generation: source.generation,
                trafficID: source.trafficId
            )
            let (events, continuation) = AsyncThrowingStream<NetworkEventStreamEvent, any Error>
                .makeStream(bufferingPolicy: .bufferingNewest(512))
            let state = NetworkEventStreamState(
                socket: socket,
                opened: opened,
                protocolVersion: endpoint.protocolVersion,
                nextSequence: 2,
                continuation: continuation
            )
            await state.startReceiving()
            return NetworkEventStream(opened: opened, events: events, state: state)
        } catch {
            await socket.close()
            throw normalize(error)
        }
    }

    fileprivate static func decodeActive(
        _ text: String,
        opened: NetworkEventStreamOpened,
        protocolVersion: TrailProtocolVersion,
        expectedSequence: UInt64
    ) throws -> NetworkEventStreamEvent {
        guard let data = text.data(using: .utf8), data.count <= maximumTextFrameBytes else {
            throw protocolError("frameSize")
        }
        let discriminator = try decode(Discriminator.self, from: data, field: "eventDiscriminator")
        guard !discriminator.type.isEmpty,
              discriminator.type.utf8.count <= maximumDiscriminatorBytes
        else { throw protocolError("eventType") }

        switch discriminator.type {
        case "network.events.event":
            let source = try decode(EventMessage.self, from: data, field: "event")
            try validateCommon(
                version: source.version,
                sequence: source.sequence,
                expectedSequence: expectedSequence,
                protocolVersion: protocolVersion
            )
            try validateActiveIdentity(
                streamID: source.streamId,
                deviceID: source.deviceId,
                trafficID: source.trafficId,
                opened: opened
            )
            return .event(sequence: source.sequence, networkEvent: source.event)
        case "network.events.dropped":
            let source = try decode(DroppedMessage.self, from: data, field: "dropped")
            try validateCommon(
                version: source.version,
                sequence: source.sequence,
                expectedSequence: expectedSequence,
                protocolVersion: protocolVersion
            )
            try validateActiveIdentity(
                streamID: source.streamId,
                deviceID: source.deviceId,
                trafficID: source.trafficId,
                opened: opened
            )
            guard source.count > 0 else { throw protocolError("droppedCount") }
            return .dropped(sequence: source.sequence, count: source.count)
        case "network.events.closed":
            let source = try decode(ClosedMessage.self, from: data, field: "closed")
            try validateCommon(
                version: source.version,
                sequence: source.sequence,
                expectedSequence: expectedSequence,
                protocolVersion: protocolVersion
            )
            try validateActiveIdentity(
                streamID: source.streamId,
                deviceID: source.deviceId,
                trafficID: source.trafficId,
                opened: opened
            )
            return .closed(sequence: source.sequence, reason: source.reason)
        case "network.events.error":
            let source = try decode(ErrorMessage.self, from: data, field: "error")
            try validateCommon(
                version: source.version,
                sequence: source.sequence,
                expectedSequence: expectedSequence,
                protocolVersion: protocolVersion
            )
            guard let streamID = source.streamId,
                  let deviceID = source.deviceId,
                  let trafficID = source.trafficId
            else { throw protocolError("activeErrorIdentity") }
            try validateActiveIdentity(
                streamID: streamID,
                deviceID: deviceID,
                trafficID: trafficID,
                opened: opened
            )
            throw source.error.clientError(fallbackCorrelationID: source.correlationId)
        default:
            throw protocolError("eventType")
        }
    }

    fileprivate static func encode<Value: Encodable>(_ value: Value) throws -> String {
        do {
            let data = try JSONEncoder().encode(value)
            guard let text = String(data: data, encoding: .utf8) else {
                throw TrailClientError(
                    code: .internal,
                    message: "The Network live event request could not be encoded."
                )
            }
            return text
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw TrailClientError(
                code: .internal,
                message: "The Network live event request could not be encoded."
            )
        }
    }

    fileprivate static func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "Network live events were cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Network live event connection ended unexpectedly.",
            retryable: true
        )
    }

    fileprivate static func protocolError(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid Network live event.",
            details: [.init(key: "field", value: field)]
        )
    }

    private static func receiveText(from socket: any NetworkEventSocket) async throws -> Data {
        switch try await socket.receive() {
        case let .text(text):
            guard let data = text.data(using: .utf8), data.count <= maximumTextFrameBytes else {
                throw protocolError("frameSize")
            }
            return data
        case .binary:
            throw protocolError("binaryFrame")
        }
    }

    private static func decode<Value: Decodable>(
        _ type: Value.Type,
        from data: Data,
        field: String
    ) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as TrailClientError {
            throw error
        } catch {
            throw protocolError(field)
        }
    }

    private static func validateCommon(
        version: TrailProtocolVersion,
        sequence: UInt64,
        expectedSequence: UInt64,
        protocolVersion: TrailProtocolVersion
    ) throws {
        guard sequence == expectedSequence, version == protocolVersion else {
            throw protocolError("versionOrSequence")
        }
    }

    private static func validateActiveIdentity(
        streamID: String,
        deviceID: String,
        trafficID: String,
        opened: NetworkEventStreamOpened
    ) throws {
        guard streamID == opened.streamID,
              deviceID == opened.deviceID,
              trafficID == opened.trafficID
        else { throw protocolError("streamIdentity") }
    }

    private static func validateIdentity(
        _ value: String,
        field: String,
        maximumBytes: Int
    ) throws {
        guard !value.isEmpty,
              value.utf8.count <= maximumBytes,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The Network live event identity is invalid.",
                details: [.init(key: "field", value: field)]
            )
        }
    }
}

actor NetworkEventStreamState {
    private enum Phase {
        case active
        case terminal(Result<Void, TrailClientError>)
    }

    private let socket: any NetworkEventSocket
    private let opened: NetworkEventStreamOpened
    private let protocolVersion: TrailProtocolVersion
    private let continuation: AsyncThrowingStream<NetworkEventStreamEvent, any Error>.Continuation
    private var nextSequence: UInt64
    private var phase: Phase = .active
    private var receiveTask: Task<Void, Never>?

    init(
        socket: any NetworkEventSocket,
        opened: NetworkEventStreamOpened,
        protocolVersion: TrailProtocolVersion,
        nextSequence: UInt64,
        continuation: AsyncThrowingStream<NetworkEventStreamEvent, any Error>.Continuation
    ) {
        self.socket = socket
        self.opened = opened
        self.protocolVersion = protocolVersion
        self.nextSequence = nextSequence
        self.continuation = continuation
    }

    func startReceiving() {
        guard receiveTask == nil else { return }
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    func close() async throws {
        if case let .terminal(result) = phase { return try result.get() }
        do {
            let close = NetworkEventStreamProtocol.CloseRequest(
                requestId: UUID().uuidString.lowercased()
            )
            try await socket.send(text: NetworkEventStreamProtocol.encode(close))
            await finish(.success(()))
        } catch {
            let failure = NetworkEventStreamProtocol.normalize(error)
            await finish(.failure(failure))
            throw failure
        }
    }

    func cancelFromDeinit() async {
        guard case .active = phase else { return }
        do {
            let close = NetworkEventStreamProtocol.CloseRequest(
                requestId: UUID().uuidString.lowercased()
            )
            try await socket.send(text: NetworkEventStreamProtocol.encode(close))
            await finish(.success(()))
        } catch {
            await finish(.failure(NetworkEventStreamProtocol.normalize(error)))
        }
    }

    private func receiveLoop() async {
        do {
            while case .active = phase {
                let message = try await socket.receive()
                guard case let .text(text) = message else {
                    throw NetworkEventStreamProtocol.protocolError("binaryFrame")
                }
                let event = try NetworkEventStreamProtocol.decodeActive(
                    text,
                    opened: opened,
                    protocolVersion: protocolVersion,
                    expectedSequence: nextSequence
                )
                let (following, overflow) = nextSequence.addingReportingOverflow(1)
                guard !overflow else {
                    throw NetworkEventStreamProtocol.protocolError("sequenceOverflow")
                }
                nextSequence = following
                switch continuation.yield(event) {
                case .enqueued:
                    break
                case .dropped:
                    throw TrailClientError(
                        code: .daemonUnavailable,
                        message: "The Network live event consumer fell behind.",
                        retryable: true
                    )
                case .terminated:
                    await finish(.success(()))
                    return
                @unknown default:
                    throw NetworkEventStreamProtocol.protocolError("continuationState")
                }
                if case .closed = event {
                    await finish(.success(()))
                    return
                }
            }
        } catch {
            if case .active = phase {
                await finish(.failure(NetworkEventStreamProtocol.normalize(error)))
            }
        }
    }

    private func finish(_ result: Result<Void, TrailClientError>) async {
        guard case .active = phase else { return }
        phase = .terminal(result)
        receiveTask?.cancel()
        receiveTask = nil
        await socket.close()
        switch result {
        case .success:
            continuation.finish()
        case let .failure(error):
            continuation.finish(throwing: error)
        }
    }
}
