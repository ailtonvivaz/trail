import Foundation
import TrailCoreAPI

public final class SessionHold: Sendable {
    public let acquiredSession: SessionSnapshot
    public let events: AsyncThrowingStream<SessionHoldEvent, any Error>
    private let releaseOperation: @Sendable () async throws -> Void

    init(
        acquiredSession: SessionSnapshot,
        events: AsyncThrowingStream<SessionHoldEvent, any Error>,
        release: @escaping @Sendable () async throws -> Void
    ) {
        self.acquiredSession = acquiredSession
        self.events = events
        self.releaseOperation = release
    }

    /// Releases the connection-scoped lease. Repeated calls are idempotent.
    public func release() async throws {
        try await releaseOperation()
    }
}

enum SessionHoldProtocol {
    private struct Discriminator: Decodable {
        let type: String
    }

    static func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        factory: any SessionHoldSocketFactory = SystemSessionHoldSocketFactory(),
        requestID: String = UUID().uuidString.lowercased()
    ) async throws -> SessionHold {
        let socket = try await factory.connect(to: endpoint)
        do {
            let generatedKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown
            let acquire = Components.Schemas.SessionHoldAcquire(
                _type: .session_acquire,
                requestId: requestID,
                deviceId: deviceID,
                clientKind: generatedKind,
                clientInstanceId: clientInstanceID
            )
            let encoded = try JSONEncoder().encode(acquire)
            guard let text = String(data: encoded, encoding: .utf8) else {
                throw TrailClientError(code: .internal, message: "The Session acquire message could not be encoded.")
            }
            try await socket.send(text: text)
            let firstData = try await receiveTextData(from: socket)
            let discriminator = try decode(Discriminator.self, from: firstData, field: "first_frame")
            if discriminator.type == "error" {
                let event = try decode(
                    Components.Schemas.SessionErrorEvent.self,
                    from: firstData,
                    field: "first_error"
                )
                guard UInt64(exactly: event.sequence) == 1 else {
                    throw protocolError("first_sequence")
                }
                try validateVersion(event.version, against: endpoint.protocolVersion)
                throw GeneratedModelMapper.clientError(event.error)
            }
            guard discriminator.type == "session.acquired" else {
                throw protocolError("first_event")
            }
            let acquired = try decode(
                Components.Schemas.SessionAcquiredEvent.self,
                from: firstData,
                field: "first_acquired"
            )
            guard UInt64(exactly: acquired.sequence) == 1 else {
                throw protocolError("first_sequence")
            }
            try validateVersion(acquired.version, against: endpoint.protocolVersion)
            guard acquired.correlationId == requestID else {
                throw protocolError("acquired_correlation_id")
            }
            let session = try GeneratedModelMapper.session(acquired.session)
            guard session.daemonBootID == endpoint.daemonBootID else {
                throw protocolError("acquired_daemon_boot_id")
            }
            let initialEvent = SessionHoldEvent.acquired(
                sequence: 1,
                correlationID: acquired.correlationId,
                session: session
            )
            let (stream, continuation) = AsyncThrowingStream<SessionHoldEvent, any Error>
                .makeStream(bufferingPolicy: .bufferingNewest(64))
            continuation.yield(initialEvent)
            let state = SessionHoldState(
                socket: socket,
                endpointProtocol: endpoint.protocolVersion,
                initialSequence: 1,
                expectedDeviceID: session.deviceID,
                expectedSessionID: session.sessionID,
                continuation: continuation
            )
            await state.startReceiving()
            return SessionHold(
                acquiredSession: session,
                events: stream,
                release: { try await state.release() }
            )
        } catch {
            await socket.close()
            throw normalize(error)
        }
    }

    fileprivate static func decodeEvent(
        _ data: Data,
        expectedSequence: UInt64,
        protocolVersion: TrailProtocolVersion,
        expectedDeviceID: String,
        expectedSessionID: String,
        expectedReleaseCorrelationID: String?
    ) throws -> SessionHoldEvent {
        let discriminator = try decode(Discriminator.self, from: data, field: "event_frame")
        switch discriminator.type {
        case "session.released":
            let source = try decode(
                Components.Schemas.SessionReleasedEvent.self,
                from: data,
                field: "released_event"
            )
            guard UInt64(exactly: source.sequence) == expectedSequence else {
                throw protocolError("sequence")
            }
            try validateVersion(source.version, against: protocolVersion)
            if let expectedReleaseCorrelationID,
               source.correlationId != expectedReleaseCorrelationID
            {
                throw protocolError("released_correlation_id")
            }
            guard source.deviceId == expectedDeviceID else {
                throw protocolError("released_device_id")
            }
            guard source.sessionId == expectedSessionID else {
                throw protocolError("released_session_id")
            }
            guard let reason = SessionHoldReleaseReason(rawValue: source.reason.rawValue) else {
                throw protocolError("release_reason")
            }
            return .released(
                sequence: expectedSequence,
                correlationID: source.correlationId,
                deviceID: source.deviceId,
                sessionID: source.sessionId,
                reason: reason
            )
        case "error":
            let source = try decode(
                Components.Schemas.SessionErrorEvent.self,
                from: data,
                field: "error_event"
            )
            guard UInt64(exactly: source.sequence) == expectedSequence else {
                throw protocolError("sequence")
            }
            try validateVersion(source.version, against: protocolVersion)
            throw GeneratedModelMapper.clientError(source.error)
        default:
            throw protocolError("event_type")
        }
    }

    fileprivate static func receiveTextData(from socket: any SessionHoldSocket) async throws -> Data {
        switch try await socket.receive() {
        case let .text(text):
            guard let data = text.data(using: .utf8), data.count <= 1_048_576 else {
                throw protocolError("frame_size")
            }
            return data
        case .binary:
            throw protocolError("binary_frame")
        }
    }

    private static func validateVersion(
        _ source: Components.Schemas.ProtocolVersion,
        against expected: TrailProtocolVersion
    ) throws {
        let received = try GeneratedModelMapper.protocolVersion(source)
        guard received == expected else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The Session hold selected an incompatible protocol version."
            )
        }
    }

    private static func decode<Value: Decodable>(
        _ type: Value.Type,
        from data: Data,
        field: String
    ) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw protocolError(field)
        }
    }

    private static func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The Session hold was cancelled.")
        }
        if let urlError = error as? URLError,
           urlError.code == .userAuthenticationRequired
        {
            return TrailClientError(
                code: .unauthenticated,
                message: "The daemon rejected the current credential."
            )
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Session hold connection could not be established.",
            retryable: true
        )
    }

    private static func protocolError(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid Session hold event.",
            details: [.init(key: "field", value: field)]
        )
    }
}

fileprivate actor SessionHoldState {
    private enum Phase {
        case active
        case releasing(requestID: String)
        case terminal(Result<Void, TrailClientError>)
    }

    private let socket: any SessionHoldSocket
    private let endpointProtocol: TrailProtocolVersion
    private let expectedDeviceID: String
    private let expectedSessionID: String
    private let continuation: AsyncThrowingStream<SessionHoldEvent, any Error>.Continuation
    private var nextSequence: UInt64
    private var phase: Phase = .active
    private var receiveTask: Task<Void, Never>?
    private var terminalWaiters: [CheckedContinuation<Result<Void, TrailClientError>, Never>] = []

    init(
        socket: any SessionHoldSocket,
        endpointProtocol: TrailProtocolVersion,
        initialSequence: UInt64,
        expectedDeviceID: String,
        expectedSessionID: String,
        continuation: AsyncThrowingStream<SessionHoldEvent, any Error>.Continuation
    ) {
        self.socket = socket
        self.endpointProtocol = endpointProtocol
        self.expectedDeviceID = expectedDeviceID
        self.expectedSessionID = expectedSessionID
        self.continuation = continuation
        nextSequence = initialSequence + 1
    }

    func startReceiving() {
        guard receiveTask == nil else { return }
        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop()
        }
    }

    func release() async throws {
        let releaseRequestID: String
        switch phase {
        case let .terminal(result):
            return try result.get()
        case .releasing:
            return try await waitForTerminalCancellationAware().get()
        case .active:
            releaseRequestID = UUID().uuidString.lowercased()
            phase = .releasing(requestID: releaseRequestID)
        }

        return try await withTaskCancellationHandler {
            if Task.isCancelled {
                await cancelRelease()
            } else {
                do {
                    let message = Components.Schemas.SessionHoldRelease(
                        _type: .session_release,
                        requestId: releaseRequestID
                    )
                    let data = try JSONEncoder().encode(message)
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw TrailClientError(code: .internal, message: "The Session release message could not be encoded.")
                    }
                    try await socket.send(text: text)
                } catch {
                    await finish(.failure(normalize(error)))
                }
            }
            return try await waitForTerminal().get()
        } onCancel: {
            Task { await self.cancelRelease() }
        }
    }

    private func receiveLoop() async {
        do {
            while true {
                let data = try await SessionHoldProtocol.receiveTextData(from: socket)
                let expectedReleaseCorrelationID: String?
                if case let .releasing(requestID) = phase {
                    expectedReleaseCorrelationID = requestID
                } else {
                    expectedReleaseCorrelationID = nil
                }
                let event = try SessionHoldProtocol.decodeEvent(
                    data,
                    expectedSequence: nextSequence,
                    protocolVersion: endpointProtocol,
                    expectedDeviceID: expectedDeviceID,
                    expectedSessionID: expectedSessionID,
                    expectedReleaseCorrelationID: expectedReleaseCorrelationID
                )
                let (followingSequence, overflow) = nextSequence.addingReportingOverflow(1)
                guard !overflow else {
                    throw TrailClientError(
                        code: .protocolMismatch,
                        message: "The Session hold event sequence overflowed."
                    )
                }
                nextSequence = followingSequence
                continuation.yield(event)
                if case .released = event {
                    await finish(.success(()))
                    return
                }
            }
        } catch {
            await finish(.failure(normalize(error)))
        }
    }

    private func waitForTerminal() async -> Result<Void, TrailClientError> {
        if case let .terminal(result) = phase { return result }
        return await withCheckedContinuation { continuation in
            terminalWaiters.append(continuation)
        }
    }

    private func waitForTerminalCancellationAware() async -> Result<Void, TrailClientError> {
        await withTaskCancellationHandler {
            if Task.isCancelled {
                await cancelRelease()
            }
            return await waitForTerminal()
        } onCancel: {
            Task { await self.cancelRelease() }
        }
    }

    private func cancelRelease() async {
        await finish(.failure(TrailClientError(
            code: .cancelled,
            message: "The Session hold release was cancelled."
        )))
    }

    private func finish(_ result: Result<Void, TrailClientError>) async {
        guard case .terminal = phase else {
            phase = .terminal(result)
            await socket.close()
            switch result {
            case .success:
                continuation.finish()
            case let .failure(error):
                continuation.finish(throwing: error)
            }
            let waiters = terminalWaiters
            terminalWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: result) }
            return
        }
    }

    private func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The Session hold was cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Session hold connection ended unexpectedly.",
            retryable: true
        )
    }
}
