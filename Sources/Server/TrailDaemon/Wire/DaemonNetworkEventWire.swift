import Foundation
import TrailRuntime
import TrailTools

struct DaemonNetworkEventWireResponse: Sendable, Hashable {
    let text: String
    let terminal: Bool
}

enum DaemonNetworkEventWireProtocol {
    static func validate(_ version: ProtocolVersion) throws {
        guard version == ProtocolVersion.current else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Network event streams speak another Trail protocol."
            )
        }
    }
}

actor DaemonNetworkEventWireSession {
    private struct Discriminator: Decodable { let type: String }
    private struct OpenRequest: Decodable {
        let type: String
        let requestId: String
        let deviceId: String
        let trafficId: String
        let clientKind: String
        let clientInstanceId: String
    }
    private struct CloseRequest: Decodable {
        let type: String
        let requestId: String
    }
    private struct Version: Codable, Hashable, Sendable {
        let major: UInt16
        let minor: UInt16
    }
    private struct OpenedEvent: Encodable {
        let version: Version
        let sequence: Int
        let type = "network.events.opened"
        let correlationId: String
        let streamId: String
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let trafficId: String
    }
    private struct TrafficEvent: Encodable {
        let version: Version
        let sequence: Int
        let type = "network.events.event"
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let event: NetworkEvent
    }
    private struct DroppedEvent: Encodable {
        let version: Version
        let sequence: Int
        let type = "network.events.dropped"
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let count: Int
    }
    private struct ClosedEvent: Encodable {
        let version: Version
        let sequence: Int
        let type = "network.events.closed"
        let correlationId: String
        let streamId: String
        let deviceId: String
        let trafficId: String
        let reason: String
    }
    private struct ErrorPayload: Encodable {
        let code: String
        let message: String
        let retryable: Bool
    }
    private struct ErrorEvent: Encodable {
        let version: Version
        let sequence: Int
        let type = "network.events.error"
        let correlationId: String
        let streamId: String?
        let deviceId: String?
        let trafficId: String?
        let error: ErrorPayload
    }

    private enum Phase {
        case awaitingOpen
        case opening
        case streaming(NetworkEventStreamController)
        case closing
        case terminal
    }

    private let application: DaemonApplication
    private let connectionID: String
    private let selectedVersion: ProtocolVersion
    private let maximumMessageBytes: Int
    private let logger: TrailLogger
    private var phase: Phase = .awaitingOpen
    private var sequence = 0
    private var correlationID: String
    private var identity: NetworkEventStreamOpened?
    private var pendingTermination: NetworkEventStreamCloseReason?
    private var eventWaiter: CheckedContinuation<NetworkEventStreamController?, Never>?
    /// `X-Trail-Client-Name` of the upgrade; the stream's owner carries it.
    private let clientName: String?

    init(
        application: DaemonApplication,
        connectionID: String,
        selectedVersion: ProtocolVersion,
        clientName: String? = nil,
        maximumMessageBytes: Int,
        logger: TrailLogger
    ) throws {
        self.clientName = clientName
        guard !connectionID.isEmpty, maximumMessageBytes > 0 else {
            throw TrailError(code: .invalidArgument, message: "Network event wire config is invalid.")
        }
        try DaemonNetworkEventWireProtocol.validate(selectedVersion)
        self.application = application
        self.connectionID = connectionID
        self.selectedVersion = selectedVersion
        self.maximumMessageBytes = maximumMessageBytes
        self.logger = logger
        correlationID = connectionID
    }

    func receiveText(_ text: String) async throws -> DaemonNetworkEventWireResponse? {
        guard text.utf8.count <= maximumMessageBytes else {
            return try await fail(invalid("frame_size"))
        }
        do {
            let data = Data(text.utf8)
            let discriminator = try JSONDecoder().decode(Discriminator.self, from: data)
            switch phase {
            case .awaitingOpen:
                guard discriminator.type == "network.events.open" else {
                    throw invalid("first_message")
                }
                return try await open(data)
            case let .streaming(controller):
                guard discriminator.type == "network.events.close" else {
                    throw invalid("message_type")
                }
                return try await close(data, controller: controller)
            case .opening, .closing, .terminal:
                throw invalid("connection_state")
            }
        } catch {
            return try await fail(error)
        }
    }

    func receiveBinary() async throws -> DaemonNetworkEventWireResponse? {
        try await fail(invalid("frame_type"))
    }

    func nextEvent() async throws -> DaemonNetworkEventWireResponse? {
        let controller: NetworkEventStreamController?
        switch phase {
        case let .streaming(active):
            controller = active
        case .awaitingOpen, .opening:
            controller = await withCheckedContinuation { continuation in
                precondition(eventWaiter == nil, "Only one Network event pump is allowed.")
                eventWaiter = continuation
            }
        case .closing, .terminal:
            controller = nil
        }
        guard let controller else { return nil }
        guard let delivery = await controller.next() else { return nil }
        guard case .streaming = phase, let identity else { return nil }
        switch delivery {
        case let .event(event):
            return try encode(TrafficEvent(
                version: version,
                sequence: nextSequence(),
                correlationId: correlationID,
                streamId: identity.streamID,
                deviceId: identity.session.deviceID.rawValue,
                trafficId: identity.trafficID,
                event: event
            ))
        case let .dropped(count):
            return try encode(DroppedEvent(
                version: version,
                sequence: nextSequence(),
                correlationId: correlationID,
                streamId: identity.streamID,
                deviceId: identity.session.deviceID.rawValue,
                trafficId: identity.trafficID,
                count: count
            ))
        case let .closed(reason):
            let release = await controller.close(reason: reason)
            phase = .terminal
            return try encodeClosed(release: release)
        }
    }

    func disconnect() async {
        await closeForTransport(reason: .disconnected)
    }

    func cancel() async {
        await closeForTransport(reason: .cancelled)
    }

    private func open(_ data: Data) async throws -> DaemonNetworkEventWireResponse? {
        phase = .opening
        let request = try JSONDecoder().decode(OpenRequest.self, from: data)
        try requireToken(request.requestId, field: "requestId")
        try requireToken(request.deviceId, field: "deviceId")
        try requireToken(request.trafficId, field: "trafficId")
        try requireToken(request.clientInstanceId, field: "clientInstanceId")
        correlationID = request.requestId
        // `daemon` is the daemon's own kind (deviceDrivers leaves it out): never from the wire.
        guard let clientKind = SessionClientKind(rawValue: request.clientKind), clientKind != .daemon else {
            throw invalid("clientKind")
        }
        let controller = try await application.openNetworkEventStream(
            connectionID: connectionID,
            deviceID: try await application.resolveDeviceSelector(request.deviceId),
            trafficID: request.trafficId,
            owner: try SessionOwnerRequest(
                clientKind: clientKind,
                clientInstanceID: request.clientInstanceId,
                operation: "tools.network.events",
                correlationID: request.requestId,
                clientName: clientName
            )
        )
        if let pendingTermination {
            phase = .closing
            _ = await controller.close(reason: pendingTermination)
            phase = .terminal
            resumeEventWaiter(nil)
            return nil
        }
        let opened = controller.opened
        identity = opened
        phase = .streaming(controller)
        resumeEventWaiter(controller)
        return try encode(OpenedEvent(
            version: version,
            sequence: nextSequence(),
            correlationId: correlationID,
            streamId: opened.streamID,
            deviceId: opened.session.deviceID.rawValue,
            sessionId: opened.session.sessionID,
            generation: opened.session.generation,
            trafficId: opened.trafficID
        ))
    }

    private func close(
        _ data: Data,
        controller: NetworkEventStreamController
    ) async throws -> DaemonNetworkEventWireResponse {
        let request = try JSONDecoder().decode(CloseRequest.self, from: data)
        try requireToken(request.requestId, field: "requestId")
        correlationID = request.requestId
        phase = .closing
        let release = await controller.close(reason: .clientRequest)
        phase = .terminal
        resumeEventWaiter(nil)
        return try encodeClosed(release: release)
    }

    private func fail(_ source: any Error) async throws -> DaemonNetworkEventWireResponse? {
        let error = normalize(source)
        switch phase {
        case let .streaming(controller):
            phase = .closing
            _ = await controller.close(reason: error.code == .cancelled ? .cancelled : .invalidated)
        case .opening:
            _ = await application.terminatePendingNetworkEventOpen(
                connectionID: connectionID,
                reason: error.code == .cancelled ? .cancelled : .invalidated
            )
        case .awaitingOpen:
            break
        case .closing, .terminal:
            return nil
        }
        phase = .terminal
        resumeEventWaiter(nil)
        logger.debug(
            "Network event stream terminated with a protocol error",
            ["connection": .id(connectionID), "error.code": .public(error.code)]
        )
        return try encode(ErrorEvent(
            version: version,
            sequence: nextSequence(),
            correlationId: correlationID,
            streamId: identity?.streamID,
            deviceId: identity?.session.deviceID.rawValue,
            trafficId: identity?.trafficID,
            error: ErrorPayload(
                code: error.code.rawValue,
                message: error.message,
                retryable: error.retryable
            )
        ), terminal: true)
    }

    private func closeForTransport(reason: NetworkEventStreamCloseReason) async {
        switch phase {
        case let .streaming(controller):
            phase = .closing
            _ = await controller.close(reason: reason)
            phase = .terminal
        case .opening:
            pendingTermination = pendingTermination ?? reason
            _ = await application.terminatePendingNetworkEventOpen(
                connectionID: connectionID,
                reason: reason
            )
        case .awaitingOpen:
            phase = .terminal
            resumeEventWaiter(nil)
        case .closing, .terminal:
            break
        }
    }

    private func resumeEventWaiter(_ controller: NetworkEventStreamController?) {
        guard let eventWaiter else { return }
        self.eventWaiter = nil
        eventWaiter.resume(returning: controller)
    }

    private func encodeClosed(
        release: NetworkEventStreamRelease
    ) throws -> DaemonNetworkEventWireResponse {
        try encode(ClosedEvent(
            version: version,
            sequence: nextSequence(),
            correlationId: correlationID,
            streamId: release.streamID,
            deviceId: release.deviceID.rawValue,
            trafficId: release.trafficID,
            reason: release.reason.rawValue
        ), terminal: true)
    }

    private func encode<Model: Encodable>(
        _ model: Model,
        terminal: Bool = false
    ) throws -> DaemonNetworkEventWireResponse {
        let data = try JSONEncoder().encode(model)
        guard data.count <= maximumMessageBytes, let text = String(data: data, encoding: .utf8) else {
            throw TrailError(code: .internal, message: "Network event encoding exceeded its limit.")
        }
        return DaemonNetworkEventWireResponse(text: text, terminal: terminal)
    }

    private var version: Version { Version(major: selectedVersion.major, minor: selectedVersion.minor) }

    private func nextSequence() -> Int {
        sequence += 1
        return sequence
    }

    private func requireToken(_ value: String, field: String) throws {
        guard !value.isEmpty, value.utf8.count <= 512,
              value == value.trimmingCharacters(in: .whitespacesAndNewlines)
        else { throw invalid(field) }
    }

    private func invalid(_ field: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The Network event message is invalid.",
            details: [.init(key: "field", value: field)]
        )
    }

    private func normalize(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is CancellationError {
            return TrailError(code: .cancelled, message: "Network events were cancelled.")
        }
        if error is DecodingError { return invalid("message") }
        return TrailError(code: .internal, message: "The daemon could not stream Network events.")
    }
}
