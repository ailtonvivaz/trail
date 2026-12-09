import Foundation
import TrailRuntime
import TrailAPITypes

struct DaemonSessionHoldWireResponse: Sendable, Hashable {
    let text: String
    let terminal: Bool
}

/// Transport-neutral implementation of the connection-scoped Session hold protocol.
actor DaemonSessionHoldWireSession {
    private struct Discriminator: Decodable, Sendable {
        let type: String
    }

    private enum Phase: Sendable {
        case awaitingAcquire
        case acquiring
        case held(SessionHoldController)
        case closing
        case terminal
    }

    private let application: DaemonApplication
    private let connectionID: String
    private let selectedProtocolVersion: ProtocolVersion
    private let maxMessageBytes: Int
    private let logger: TrailLogger

    private var phase: Phase = .awaitingAcquire
    private var sequence = 0
    private var lastCorrelationID: String
    private var pendingAcquireTermination: SessionHoldReleaseReason?
    /// `X-Trail-Client-Name` of the upgrade; the hold's owner carries it.
    private let clientName: String?

    init(
        application: DaemonApplication,
        connectionID: String,
        selectedProtocolVersion: ProtocolVersion,
        clientName: String? = nil,
        maxMessageBytes: Int = 1_048_576,
        logger: TrailLogger = TrailLogger(.daemon, "session-hold")
    ) throws {
        self.clientName = clientName
        guard !connectionID.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "The WebSocket connection ID must not be empty."
            )
        }
        guard maxMessageBytes > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The WebSocket message limit must be positive."
            )
        }
        guard selectedProtocolVersion == ProtocolVersion.current else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The selected WebSocket protocol version is not supported."
            )
        }

        self.application = application
        self.connectionID = connectionID
        self.selectedProtocolVersion = selectedProtocolVersion
        self.maxMessageBytes = maxMessageBytes
        self.logger = logger
        lastCorrelationID = connectionID
    }

    func receiveText(_ text: String) async throws -> DaemonSessionHoldWireResponse? {
        guard text.utf8.count <= maxMessageBytes else {
            return try await fail(
                TrailError(
                    code: .invalidArgument,
                    message: "The WebSocket message exceeds the allowed size.",
                    details: [.init(key: "field", value: "frame_size")]
                ),
                correlationID: lastCorrelationID
            )
        }

        let data = Data(text.utf8)
        do {
            let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
            switch phase {
            case .awaitingAcquire:
                guard discriminator.type == "session.acquire" else {
                    throw invalidMessage(field: "first_message")
                }
                return try await acquire(data)
            case let .held(hold):
                guard discriminator.type == "session.release" else {
                    throw invalidMessage(field: "message_type")
                }
                return try await release(data, hold: hold)
            case .acquiring, .closing, .terminal:
                throw invalidMessage(field: "connection_state")
            }
        } catch {
            return try await fail(error, correlationID: lastCorrelationID)
        }
    }

    func receiveBinary() async throws -> DaemonSessionHoldWireResponse? {
        try await fail(
            TrailError(
                code: .invalidArgument,
                message: "Binary WebSocket messages are not supported.",
                details: [.init(key: "field", value: "frame_type")]
            ),
            correlationID: lastCorrelationID
        )
    }

    @discardableResult
    func disconnect() async -> SessionHoldRelease? {
        await closeForTransport(reason: .disconnected)
    }

    @discardableResult
    func cancel() async -> SessionHoldRelease? {
        await closeForTransport(reason: .cancelled)
    }

    private func acquire(_ data: Data) async throws -> DaemonSessionHoldWireResponse? {
        phase = .acquiring
        let request: Components.Schemas.SessionHoldAcquire
        do {
            request = try JSONDecoder().decode(
                Components.Schemas.SessionHoldAcquire.self,
                from: data
            )
            try requireNonempty(request.requestId, field: "requestId")
            try requireNonempty(request.deviceId, field: "deviceId")
            try requireNonempty(request.clientInstanceId, field: "clientInstanceId")
        } catch {
            phase = .awaitingAcquire
            throw error
        }

        lastCorrelationID = request.requestId
        var hold: SessionHoldController?
        do {
            let deviceID = try await application.resolveDeviceSelector(request.deviceId)
            let owner = try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceId,
                operation: "session.hold",
                correlationID: request.requestId,
                clientName: clientName
            )
            let openedHold = try await application.openSessionHold(
                connectionID: connectionID,
                deviceID: deviceID,
                owner: owner
            )
            hold = openedHold
            _ = try await openedHold.ping()
            try Task.checkCancellation()

            if let pendingAcquireTermination {
                phase = .closing
                let release = await openedHold.close(reason: pendingAcquireTermination)
                phase = .terminal
                logRelease(release)
                return nil
            }

            phase = .held(openedHold)
            let event = Components.Schemas.SessionAcquiredEvent(
                version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                sequence: nextSequence(),
                _type: .session_acquired,
                correlationId: request.requestId,
                session: DaemonWireMapper.session(openedHold.snapshot)
            )
            logger.debug(
                "Session hold acquired after a functional ping",
                [
                    "connection": .id(connectionID),
                    "cid": .id(request.requestId),
                    "device": .public(openedHold.snapshot.deviceID),
                    "session": .id(openedHold.snapshot.sessionID),
                    "generation": .public(openedHold.snapshot.generation),
                ]
            )
            return try encode(event, terminal: false)
        } catch {
            if let hold {
                phase = .closing
                let reason: SessionHoldReleaseReason = error is CancellationError
                    ? .cancelled
                    : .invalidated
                let release = await hold.close(reason: reason)
                logRelease(release)
            }
            phase = .terminal
            return try errorResponse(error, correlationID: request.requestId)
        }
    }

    private func release(
        _ data: Data,
        hold: SessionHoldController
    ) async throws -> DaemonSessionHoldWireResponse {
        let request = try JSONDecoder().decode(
            Components.Schemas.SessionHoldRelease.self,
            from: data
        )
        try requireNonempty(request.requestId, field: "requestId")
        lastCorrelationID = request.requestId
        phase = .closing
        let release = await hold.close(reason: .clientRequest)
        phase = .terminal
        logRelease(release)
        let event = Components.Schemas.SessionReleasedEvent(
            version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
            sequence: nextSequence(),
            _type: .session_released,
            correlationId: request.requestId,
            deviceId: release.deviceID.rawValue,
            sessionId: release.sessionID,
            reason: DaemonWireMapper.releaseReason(release.reason)
        )
        return try encode(event, terminal: true)
    }

    private func fail(
        _ error: any Error,
        correlationID: String
    ) async throws -> DaemonSessionHoldWireResponse? {
        switch phase {
        case let .held(hold):
            phase = .closing
            let normalized = normalize(error)
            let reason: SessionHoldReleaseReason = normalized.code == .cancelled
                ? .cancelled
                : .invalidated
            let release = await hold.close(reason: reason)
            logRelease(release)
        case .awaitingAcquire, .acquiring:
            break
        case .closing, .terminal:
            return nil
        }
        phase = .terminal
        return try errorResponse(error, correlationID: correlationID)
    }

    private func errorResponse(
        _ error: any Error,
        correlationID: String
    ) throws -> DaemonSessionHoldWireResponse {
        let normalized = normalize(error)
        logger.debug(
            "Session hold terminated with a protocol error",
            [
                "connection": .id(connectionID),
                "cid": .id(correlationID),
                "error.code": .public(normalized.code),
                "error.type": .type(of: error),
            ]
        )
        let event = Components.Schemas.SessionErrorEvent(
            version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
            sequence: nextSequence(),
            _type: .error,
            correlationId: correlationID,
            error: DaemonWireMapper.errorModel(
                normalized,
                correlationID: correlationID
            )
        )
        return try encode(event, terminal: true)
    }

    private func closeForTransport(reason: SessionHoldReleaseReason) async -> SessionHoldRelease? {
        switch phase {
        case let .held(hold):
            phase = .closing
            let release = await hold.close(reason: reason)
            phase = .terminal
            logRelease(release)
            return release
        case .acquiring:
            if pendingAcquireTermination == nil {
                pendingAcquireTermination = reason
            }
            return nil
        case .awaitingAcquire:
            phase = .terminal
            return nil
        case .closing, .terminal:
            return nil
        }
    }

    private func encode<Model: Encodable>(
        _ model: Model,
        terminal: Bool
    ) throws -> DaemonSessionHoldWireResponse {
        let data = try JSONEncoder().encode(model)
        guard let text = String(data: data, encoding: .utf8) else {
            throw TrailError(
                code: .internal,
                message: "The daemon could not encode a WebSocket event."
            )
        }
        return .init(text: text, terminal: terminal)
    }

    private func nextSequence() -> Int {
        sequence += 1
        return sequence
    }

    private func requireNonempty(_ value: String, field: String) throws {
        guard !value.isEmpty else {
            throw invalidMessage(field: field)
        }
    }

    private func invalidMessage(field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The WebSocket message did not match the Trail protocol.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func normalize(_ error: any Error) -> TrailRuntime.TrailError {
        if let error = error as? TrailRuntime.TrailError {
            return error
        }
        if error is CancellationError {
            return TrailRuntime.TrailError(
                code: .cancelled,
                message: "The Session hold was cancelled."
            )
        }
        if error is DecodingError {
            return TrailRuntime.TrailError(
                code: .invalidArgument,
                message: "The WebSocket message did not match the Trail protocol."
            )
        }
        return TrailRuntime.TrailError(
            code: .internal,
            message: "The daemon could not process the Session hold message.",
            causes: [.internal]
        )
    }

    private func logRelease(_ release: SessionHoldRelease) {
        logger.debug(
            "Session hold released",
            [
                "connection": .id(release.connectionID),
                "device": .public(release.deviceID),
                "session": .id(release.sessionID),
                "reason": .private(release.reason),
            ]
        )
    }
}
