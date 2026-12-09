import Foundation
import TrailAPITypes

public final class LogFollow: Sendable {
    public let opened: LogFollowOpened
    public let events: AsyncThrowingStream<LogFollowEvent, any Error>
    private let closeOperation: @Sendable () async throws -> Void

    init(
        opened: LogFollowOpened,
        events: AsyncThrowingStream<LogFollowEvent, any Error>,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.opened = opened
        self.events = events
        self.closeOperation = close
    }

    public func close() async throws {
        try await closeOperation()
    }
}

enum LogFollowProtocol {
    private struct Discriminator: Decodable { let type: String }

    private struct OpenRequest: Encodable {
        let version: Components.Schemas.ProtocolVersion
        let type = "logs.follow"
        let requestID: String
        let deviceID: String
        let clientKind: Components.Schemas.ClientKind
        let clientInstanceID: String
        let scope: Components.Schemas.LogBackfillScope
        let applicationID: String?
        let source: Components.Schemas.LogSource?

        private enum CodingKeys: String, CodingKey {
            case version, type, clientKind, scope, source
            case requestID = "requestId"
            case deviceID = "deviceId"
            case clientInstanceID = "clientInstanceId"
            case applicationID = "applicationId"
        }
    }

    fileprivate struct OpenedEvent: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type: String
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

    fileprivate struct EntryEvent: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type: String
        let correlationID: String
        let entry: Components.Schemas.LogEntry

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, entry
            case correlationID = "correlationId"
        }
    }

    fileprivate struct DroppedEvent: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type: String
        let correlationID: String
        let count: Int
        let reason: String

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, count, reason
            case correlationID = "correlationId"
        }
    }

    fileprivate struct ClosedEvent: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type: String
        let correlationID: String
        let reason: String

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, reason
            case correlationID = "correlationId"
        }
    }

    fileprivate struct ErrorEvent: Decodable {
        let version: Components.Schemas.ProtocolVersion
        let sequence: Int
        let type: String
        let correlationID: String
        let error: Components.Schemas.TrailError

        private enum CodingKeys: String, CodingKey {
            case version, sequence, type, error
            case correlationID = "correlationId"
        }
    }

    static func open(
        endpoint: DaemonEndpoint,
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        source: LogSource? = nil,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        factory: any LogFollowSocketFactory = SystemLogFollowSocketFactory()
    ) async throws -> LogFollow {
        let requestID = UUID().uuidString.lowercased()
        guard let wireKind = Components.Schemas.ClientKind(rawValue: clientKind.rawValue),
              let wireScope = Components.Schemas.LogBackfillScope(rawValue: scope.rawValue)
        else {
            throw protocolError(field: "open_enum")
        }
        let socket = try await factory.connect(to: endpoint)
        do {
            try await socket.send(text: try encode(OpenRequest(
                version: .init(
                    major: Int(endpoint.protocolVersion.major),
                    minor: Int(endpoint.protocolVersion.minor)
                ),
                requestID: requestID,
                deviceID: deviceID,
                clientKind: wireKind,
                clientInstanceID: clientInstanceID,
                scope: wireScope,
                applicationID: applicationID,
                source: source.map { $0 == .javascript ? .javascript : .system }
            )))
            let text = try await receiveText(socket)
            let data = try data(text)
            let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
            if discriminator.type == "logs.error" {
                let event = try JSONDecoder().decode(ErrorEvent.self, from: data)
                try validateEnvelope(
                    event.version,
                    sequence: event.sequence,
                    expected: 1,
                    protocolVersion: endpoint.protocolVersion
                )
                throw GeneratedModelMapper.clientError(event.error)
            }
            guard discriminator.type == "logs.opened" else { throw protocolError(field: "first_event") }
            let event = try JSONDecoder().decode(OpenedEvent.self, from: data)
            try validateEnvelope(
                event.version,
                sequence: event.sequence,
                expected: 1,
                protocolVersion: endpoint.protocolVersion
            )
            guard event.correlationID == requestID,
                  event.scope.rawValue == scope.rawValue,
                  event.applicationID == applicationID
            else { throw protocolError(field: "opened_identity") }
            let session = try GeneratedModelMapper.session(event.session)
            try validateResolvedDeviceID(session.deviceID, context: "logs.follow")
            guard session.daemonBootID == endpoint.daemonBootID else {
                throw protocolError(field: "opened_session")
            }
            let opened = LogFollowOpened(
                session: session,
                scope: scope,
                applicationID: applicationID
            )
            let pair = AsyncThrowingStream<LogFollowEvent, any Error>.makeStream(
                bufferingPolicy: .bufferingOldest(256)
            )
            let state = LogFollowConnectionState(
                socket: socket,
                protocolVersion: endpoint.protocolVersion,
                correlationID: requestID,
                continuation: pair.continuation
            )
            await state.start()
            return LogFollow(opened: opened, events: pair.stream, close: { try await state.close() })
        } catch {
            await socket.close()
            throw normalize(error)
        }
    }

    fileprivate static func decodeEvent(
        _ text: String,
        expectedSequence: UInt64,
        protocolVersion: TrailProtocolVersion,
        correlationID: String
    ) throws -> LogFollowEvent {
        let data = try data(text)
        let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
        switch discriminator.type {
        case "logs.entry":
            let event = try JSONDecoder().decode(EntryEvent.self, from: data)
            try validate(event.version, event.sequence, event.correlationID, expectedSequence, protocolVersion, correlationID)
            return .entry(sequence: expectedSequence, entry: try GeneratedModelMapper.logEntry(event.entry))
        case "logs.dropped":
            let event = try JSONDecoder().decode(DroppedEvent.self, from: data)
            try validate(event.version, event.sequence, event.correlationID, expectedSequence, protocolVersion, correlationID)
            guard event.count > 0, let reason = LogFollowDropReason(rawValue: event.reason) else {
                throw protocolError(field: "drop")
            }
            return .dropped(sequence: expectedSequence, count: event.count, reason: reason)
        case "logs.closed":
            let event = try JSONDecoder().decode(ClosedEvent.self, from: data)
            try validate(event.version, event.sequence, event.correlationID, expectedSequence, protocolVersion, correlationID)
            return .closed(sequence: expectedSequence, reason: event.reason)
        case "logs.error":
            let event = try JSONDecoder().decode(ErrorEvent.self, from: data)
            try validate(event.version, event.sequence, event.correlationID, expectedSequence, protocolVersion, correlationID)
            throw GeneratedModelMapper.clientError(event.error)
        default:
            throw protocolError(field: "event_type")
        }
    }

    fileprivate static func closeText(requestID: String) throws -> String {
        struct Close: Encodable {
            let type = "logs.close"
            let requestID: String
            enum CodingKeys: String, CodingKey { case type; case requestID = "requestId" }
        }
        return try encode(Close(requestID: requestID))
    }

    fileprivate static func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The log follow was cancelled.")
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The log follow connection failed.",
            retryable: true
        )
    }

    private static func validate(
        _ version: Components.Schemas.ProtocolVersion,
        _ sequence: Int,
        _ eventCorrelationID: String,
        _ expectedSequence: UInt64,
        _ protocolVersion: TrailProtocolVersion,
        _ correlationID: String
    ) throws {
        try validateEnvelope(
            version,
            sequence: sequence,
            expected: expectedSequence,
            protocolVersion: protocolVersion
        )
        guard eventCorrelationID == correlationID
        else { throw protocolError(field: "event_identity") }
    }

    private static func validateEnvelope(
        _ version: Components.Schemas.ProtocolVersion,
        sequence: Int,
        expected: UInt64,
        protocolVersion: TrailProtocolVersion
    ) throws {
        guard UInt64(exactly: sequence) == expected,
              version.major == Int(protocolVersion.major),
              version.minor == Int(protocolVersion.minor)
        else { throw protocolError(field: "version_or_sequence") }
    }

    private static func receiveText(_ socket: any LogFollowSocket) async throws -> String {
        guard case let .text(text) = try await socket.receive() else {
            throw protocolError(field: "frame_type")
        }
        return text
    }

    private static func data(_ text: String) throws -> Data {
        guard let data = text.data(using: .utf8), data.count <= 1_048_576 else {
            throw protocolError(field: "frame_size")
        }
        return data
    }

    private static func encode<Value: Encodable>(_ value: Value) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw TrailClientError(code: .internal, message: "The log follow request could not be encoded.")
        }
        return text
    }

    fileprivate static func protocolError(field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent an invalid log follow event.",
            details: [.init(key: "field", value: field)]
        )
    }
}

private actor LogFollowConnectionState {
    private let socket: any LogFollowSocket
    private let protocolVersion: TrailProtocolVersion
    private let correlationID: String
    private let continuation: AsyncThrowingStream<LogFollowEvent, any Error>.Continuation
    private var expectedSequence: UInt64 = 2
    private var readerTask: Task<Void, any Error>?
    private var closeSent = false
    private var terminal = false

    init(
        socket: any LogFollowSocket,
        protocolVersion: TrailProtocolVersion,
        correlationID: String,
        continuation: AsyncThrowingStream<LogFollowEvent, any Error>.Continuation
    ) {
        self.socket = socket
        self.protocolVersion = protocolVersion
        self.correlationID = correlationID
        self.continuation = continuation
    }

    func start() {
        readerTask = Task { try await self.receiveLoop() }
    }

    func close() async throws {
        if !terminal, !closeSent {
            closeSent = true
            try await socket.send(text: LogFollowProtocol.closeText(
                requestID: UUID().uuidString.lowercased()
            ))
        }
        let task = readerTask
        try await task?.value
    }

    private func receiveLoop() async throws {
        do {
            while !terminal {
                guard case let .text(text) = try await socket.receive() else {
                    throw LogFollowProtocol.protocolError(field: "frame_type")
                }
                let event = try LogFollowProtocol.decodeEvent(
                    text,
                    expectedSequence: expectedSequence,
                    protocolVersion: protocolVersion,
                    correlationID: correlationID
                )
                expectedSequence += 1
                switch continuation.yield(event) {
                case .enqueued:
                    break
                case .dropped:
                    throw TrailClientError(
                        code: .daemonUnavailable,
                        message: "The log follow consumer could not keep up with the daemon.",
                        retryable: true
                    )
                case .terminated:
                    throw CancellationError()
                @unknown default:
                    throw TrailClientError(code: .internal, message: "The log follow event channel failed.")
                }
                if case .closed = event {
                    terminal = true
                    continuation.finish()
                }
            }
            await socket.close()
            readerTask = nil
        } catch {
            terminal = true
            let normalized = LogFollowProtocol.normalize(error)
            continuation.finish(throwing: normalized)
            await socket.close()
            readerTask = nil
            throw normalized
        }
    }
}
