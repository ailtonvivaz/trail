import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

struct DaemonLogFollowWireResponse: Sendable {
    let text: String
    let terminal: Bool
}

/// Transport-neutral, connection-scoped protocol for one native log producer.
actor DaemonLogFollowWireSession {
    private struct Discriminator: Decodable {
        let type: String
    }

    private struct OpenRequest: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let type: String
        let requestID: String
        let deviceID: String
        let clientKind: Components.Schemas.ClientKind
        let clientInstanceID: String
        let scope: Components.Schemas.LogBackfillScope
        let applicationID: String?
        let source: Components.Schemas.LogSource?

        private enum CodingKeys: String, CodingKey {
            case version
            case type
            case requestID = "requestId"
            case deviceID = "deviceId"
            case clientKind
            case clientInstanceID = "clientInstanceId"
            case scope
            case applicationID = "applicationId"
            case source
        }
    }

    private struct CloseRequest: Decodable {
        let type: String
        let requestID: String

        private enum CodingKeys: String, CodingKey {
            case type
            case requestID = "requestId"
        }
    }

    private struct OpenedEvent: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type = "logs.opened"
        let correlationID: String
        let session: Components.Schemas.SessionSnapshot
        let scope: Components.Schemas.LogBackfillScope
        let applicationID: String?

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, session, scope
            case correlationID = "correlationId"
            case applicationID = "applicationId"
        }
    }

    private struct EntryEvent: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type = "logs.entry"
        let correlationID: String
        let entry: Components.Schemas.LogEntry

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, entry
            case correlationID = "correlationId"
        }
    }

    private struct DroppedEvent: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type = "logs.dropped"
        let correlationID: String
        let count: Int
        let reason: String

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, count, reason
            case correlationID = "correlationId"
        }
    }

    private struct ClosedEvent: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type = "logs.closed"
        let correlationID: String
        let reason: String

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, reason
            case correlationID = "correlationId"
        }
    }

    private struct ErrorEvent: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type = "logs.error"
        let correlationID: String
        let error: Components.Schemas.TrailError

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, error
            case correlationID = "correlationId"
        }
    }

    private enum Phase {
        case awaitingOpen
        case opening
        case active(LogFollowController)
        case closing
        case terminal
    }

    nonisolated let outbound: AsyncThrowingStream<DaemonLogFollowWireResponse, any Error>

    private let application: DaemonApplication
    private let connectionID: String
    private let selectedProtocolVersion: ProtocolVersion
    private let maximumMessageBytes: Int
    private let logger: TrailLogger
    private let continuation: AsyncThrowingStream<DaemonLogFollowWireResponse, any Error>.Continuation
    private var phase: Phase = .awaitingOpen
    private var sequence = 0
    private var correlationID = "unknown"
    private var pendingOpenTermination: SessionHoldReleaseReason?
    private var producerTask: Task<Void, Never>?
    /// `X-Trail-Client-Name` of the upgrade; the follow's owner carries it.
    private let clientName: String?

    init(
        application: DaemonApplication,
        connectionID: String,
        selectedProtocolVersion: ProtocolVersion,
        clientName: String? = nil,
        maximumMessageBytes: Int,
        logger: TrailLogger
    ) throws {
        self.clientName = clientName
        guard !connectionID.isEmpty, maximumMessageBytes > 0 else {
            throw TrailError(code: .invalidArgument, message: "Invalid log follow connection configuration.")
        }
        guard selectedProtocolVersion == ProtocolVersion.current else {
            throw TrailError(code: .protocolMismatch, message: "Log follow speaks another Trail protocol.")
        }
        let pair = AsyncThrowingStream<DaemonLogFollowWireResponse, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(LogFollowLimits.maximumBufferedEvents)
        )
        self.application = application
        self.connectionID = connectionID
        self.selectedProtocolVersion = selectedProtocolVersion
        self.maximumMessageBytes = maximumMessageBytes
        self.logger = logger
        self.outbound = pair.stream
        self.continuation = pair.continuation
    }

    func receiveText(_ text: String) async {
        guard let data = text.data(using: .utf8), data.count <= maximumMessageBytes else {
            await terminate(error: protocolError(field: "frame_size"))
            return
        }
        do {
            let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
            switch (phase, discriminator.type) {
            case (.awaitingOpen, "logs.follow"):
                try await open(data)
            case (.active, "logs.close"):
                try await close(data)
            default:
                await terminate(error: protocolError(field: "message_phase_or_type"))
            }
        } catch {
            await terminate(error: error)
        }
    }

    func receiveBinary() async {
        await terminate(error: protocolError(field: "frame_type"))
    }

    func disconnect() async {
        await closeForTransport(reason: .disconnected)
    }

    func cancel() async {
        await closeForTransport(reason: .cancelled)
    }

    private func open(_ data: Data) async throws {
        phase = .opening
        let request = try JSONDecoder().decode(OpenRequest.self, from: data)
        correlationID = request.requestID
        guard request.type == "logs.follow",
              !request.requestID.isEmpty,
              !request.deviceID.isEmpty,
              !request.clientInstanceID.isEmpty,
              request.version.major == Int(selectedProtocolVersion.major),
              request.version.minor == Int(selectedProtocolVersion.minor)
        else {
            throw protocolError(field: "open")
        }
        let domainRequest = try LogFollowRequest(
            scope: DaemonWireMapper.logBackfillScope(request.scope),
            applicationID: request.applicationID,
            source: request.source.map(DaemonWireMapper.logSource)
        )
        let controller = try await application.openLogFollow(
            connectionID: connectionID,
            deviceID: try await application.resolveDeviceSelector(request.deviceID),
            request: domainRequest,
            owner: try SessionOwnerRequest(
                clientKind: DaemonWireMapper.sessionClientKind(request.clientKind),
                clientInstanceID: request.clientInstanceID,
                operation: "logs.follow",
                correlationID: request.requestID,
                clientName: clientName
            )
        )
        if let pendingOpenTermination {
            phase = .closing
            _ = await controller.close(reason: pendingOpenTermination)
            phase = .terminal
            continuation.finish()
            return
        }
        phase = .active(controller)
        try emit(
            OpenedEvent(
                version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                sequence: nextSequence(),
                correlationID: request.requestID,
                session: DaemonWireMapper.session(controller.snapshot),
                scope: request.scope,
                applicationID: request.applicationID
            ),
            terminal: false
        )
        producerTask = Task { [weak self] in await self?.produce(controller) }
    }

    private func close(_ data: Data) async throws {
        guard case let .active(controller) = phase else { throw protocolError(field: "close_phase") }
        let request = try JSONDecoder().decode(CloseRequest.self, from: data)
        guard request.type == "logs.close", !request.requestID.isEmpty else {
            throw protocolError(field: "close")
        }
        phase = .closing
        producerTask?.cancel()
        _ = await controller.close(reason: .clientRequest)
        try emitClosed(reason: "client_request", terminal: true)
        phase = .terminal
        continuation.finish()
    }

    private func produce(_ controller: LogFollowController) async {
        do {
            for try await event in controller.events {
                guard case .active = phase else { return }
                switch event {
                case let .entry(entry):
                    try emit(
                        EntryEvent(
                            version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                            sequence: nextSequence(),
                            correlationID: correlationID,
                            entry: DaemonWireMapper.logEntry(entry)
                        ),
                        terminal: false
                    )
                case let .dropped(drop):
                    try emit(
                        DroppedEvent(
                            version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                            sequence: nextSequence(),
                            correlationID: correlationID,
                            count: drop.count,
                            reason: drop.reason.rawValue
                        ),
                        terminal: false
                    )
                }
            }
            guard case .active = phase else { return }
            phase = .closing
            _ = await controller.close(reason: .invalidated)
            try emitClosed(reason: "source_ended", terminal: true)
            phase = .terminal
            continuation.finish()
        } catch is CancellationError {
            // The control or transport path owns close and the terminal event.
        } catch {
            await terminate(error: error)
        }
    }

    private func terminate(error: any Error) async {
        switch phase {
        case let .active(controller):
            phase = .closing
            producerTask?.cancel()
            _ = await controller.close(reason: error is CancellationError ? .cancelled : .invalidated)
        case .opening:
            if pendingOpenTermination == nil { pendingOpenTermination = .invalidated }
        case .awaitingOpen:
            phase = .closing
        case .closing, .terminal:
            return
        }
        let normalized = normalize(error)
        logger.debug(
            "Log follow terminated with a protocol or source error",
            [
                "connection": .id(connectionID),
                "cid": .id(correlationID),
                "error.code": .public(normalized.code),
                "error.type": .type(of: error),
            ]
        )
        do {
            try emit(
                ErrorEvent(
                    version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                    sequence: nextSequence(),
                    correlationID: correlationID,
                    error: DaemonWireMapper.errorModel(normalized, correlationID: correlationID)
                ),
                terminal: true
            )
            phase = .terminal
            continuation.finish()
        } catch {
            phase = .terminal
            continuation.finish(throwing: error)
        }
    }

    private func closeForTransport(reason: SessionHoldReleaseReason) async {
        switch phase {
        case let .active(controller):
            phase = .closing
            producerTask?.cancel()
            _ = await controller.close(reason: reason)
            phase = .terminal
            continuation.finish()
        case .opening:
            if pendingOpenTermination == nil { pendingOpenTermination = reason }
        case .awaitingOpen:
            phase = .terminal
            continuation.finish()
        case .closing, .terminal:
            break
        }
    }

    private func emitClosed(reason: String, terminal: Bool) throws {
        try emit(
            ClosedEvent(
                version: DaemonWireMapper.protocolVersion(selectedProtocolVersion),
                sequence: nextSequence(),
                correlationID: correlationID,
                reason: reason
            ),
            terminal: terminal
        )
    }

    private func emit<Model: Encodable>(_ model: Model, terminal: Bool) throws {
        let data = try JSONEncoder().encode(model)
        guard let text = String(data: data, encoding: .utf8) else {
            throw TrailError(code: .internal, message: "The daemon could not encode a log event.")
        }
        switch continuation.yield(.init(text: text, terminal: terminal)) {
        case .enqueued:
            return
        case .dropped:
            throw TrailError(
                code: .daemonUnavailable,
                message: "The log follow client could not keep up with the daemon.",
                retryable: true
            )
        case .terminated:
            throw CancellationError()
        @unknown default:
            throw TrailError(code: .internal, message: "The log follow output channel failed.")
        }
    }

    private func nextSequence() -> Int {
        sequence += 1
        return sequence
    }

    private func protocolError(field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The log follow message did not match the Trail protocol.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func normalize(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(code: .cancelled, message: "The log follow was cancelled.")
        }
        if error is DecodingError {
            return protocolError(field: "message")
        }
        return TrailError(
            code: .internal,
            message: "The daemon could not process the log follow.",
            causes: [.internal]
        )
    }
}
