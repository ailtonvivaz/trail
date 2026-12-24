import Foundation
import TrailAPITypes
import TrailLogging
import TrailRuntime

/// Relays a watch-only screen stream from another Trail's daemon on this Mac (`holder.dataHome`),
/// so Trail Desktop and Trail Mobile both watch a held device through their own daemon without
/// touching the holder's Session, leases, presence or control.
///
/// Reads only what the holding daemon published (`registry-v1.json` + 0600 token); never starts,
/// replaces or stops it.
enum ForeignWatchStreamRelay {
    private static let logger = TrailLogger(.daemon, "watch-relay")
    private static let maximumTokenBytes = 4_096
    private static let maximumTextFrameBytes = 1_048_576
    private static let loopbackHosts: Set<String> = ["127.0.0.1", "::1", "localhost"]
    private static let maximumMessageBytes = ScreenStreamLimits.maximumPayloadBytes
        + ScreenStreamWireCodec.headerLength + 1_024

    struct Endpoint: Sendable, Equatable {
        let baseURL: URL
        let token: String
        let protocolVersion: ProtocolVersion
    }

    /// Reads the holding daemon's published loopback endpoint and token from `holderDataHome`,
    /// proving its PID matches the registry and never starting or touching it.
    static func resolveEndpoint(
        holderDataHome: URL,
        processIdentityReader: any DaemonProcessIdentityReading = SystemDaemonProcessIdentityReader(),
        currentPID: Int32 = getpid()
    ) throws -> Endpoint {
        let paths = DaemonStatePaths(rootDirectory: holderDataHome)
        let store = DaemonRegistryStore(paths: paths)
        let registry: DaemonRegistry
        do {
            registry = try store.read()
        } catch {
            logger.debug("Holder daemon registry unavailable", [
                "error": .error(error),
            ])
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device is not running.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_not_running")]
            )
        }
        guard registry.pid != currentPID else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "Refused to relay a watch stream to this daemon itself.",
                retryable: false,
                details: [.init(key: "reason", value: "self_relay")]
            )
        }
        let status: DaemonRegistryIdentityStatus
        do {
            status = try store.identityStatus(for: registry, using: processIdentityReader)
        } catch {
            logger.debug("Holder daemon identity check failed", ["error": .error(error)])
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device is not running.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_not_running")]
            )
        }
        guard status == .matching else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device is not running.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_not_running")]
            )
        }
        guard registry.protocolVersion == .current else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Trail that holds the device speaks another protocol version.",
                retryable: false,
                details: [.init(key: "holderProtocolVersion", value: "\(registry.protocolVersion.major).\(registry.protocolVersion.minor)")]
            )
        }
        let tokenURL: URL
        let tokenData: Data
        do {
            tokenURL = try paths.tokenURL(relativePath: registry.tokenRelativePath)
            tokenData = try DaemonSecureFile.readUserOnly(tokenURL, maximumByteCount: maximumTokenBytes)
        } catch {
            logger.debug("Holder daemon token unavailable", ["error": .error(error)])
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device is not reachable.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_token_unavailable")]
            )
        }
        let token = String(decoding: tokenData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device is not reachable.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_token_unavailable")]
            )
        }
        return Endpoint(baseURL: registry.baseURL, token: token, protocolVersion: registry.protocolVersion)
    }

    static func open(holder: DeviceHolder, deviceID: DeviceID) async throws -> ScreenStream {
        guard !holder.dataHome.isEmpty else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device published no data folder.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_not_running")]
            )
        }
        let endpoint = try resolveEndpoint(holderDataHome: URL(fileURLWithPath: holder.dataHome))
        return try await open(endpoint: endpoint, deviceID: deviceID)
    }

    static func open(endpoint: Endpoint, deviceID: DeviceID) async throws -> ScreenStream {
        // The holder's token only ever goes to a daemon on this Mac.
        guard let host = endpoint.baseURL.host?.lowercased(), loopbackHosts.contains(host) else {
            throw TrailError(
                code: .daemonUnavailable,
                message: "The Trail that holds the device does not listen on this Mac.",
                retryable: false,
                details: [.init(key: "reason", value: "holder_not_loopback")]
            )
        }
        var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        components?.scheme = "ws"
        components?.path = "/v0/screen-streams"
        guard let url = components?.url else {
            throw TrailError(code: .daemonUnavailable, message: "Invalid holder screen stream URL.", retryable: false)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "\(endpoint.protocolVersion.major).\(endpoint.protocolVersion.minor)",
            forHTTPHeaderField: "X-Trail-Protocol-Version"
        )

        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = maximumMessageBytes
        socket.resume()

        let connection = RelayConnection(session: session, socket: socket)
        do {
            let opened = try await withTaskCancellationHandler {
                try await performOpenHandshake(connection: connection, deviceID: deviceID)
            } onCancel: {
                Task { await connection.close() }
            }
            let codec: ScreenStreamCodec = opened.codec == .hevc ? .hevc : .h264
            let streamDeviceID = (try? DeviceID(rawValue: opened.deviceId)) ?? deviceID
            return ScreenStream(
                streamID: "stream-relay-\(UUID().uuidString.lowercased())",
                deviceID: streamDeviceID,
                sessionID: opened.sessionId,
                generation: opened.generation,
                codec: codec,
                next: { () async throws(ScreenStreamTerminal) -> ScreenStreamEvent? in
                    try await receiveNextEvent(connection: connection)
                },
                requestKeyframe: {
                    Task { await connection.sendRequestKeyframe() }
                },
                close: {
                    await connection.close()
                }
            )
        } catch {
            await connection.close()
            throw error
        }
    }

    private struct EventDiscriminator: Decodable {
        let type: String
    }

    private static func performOpenHandshake(
        connection: RelayConnection,
        deviceID: DeviceID
    ) async throws -> Components.Schemas.ScreenStreamOpenedEvent {
        let requestID = UUID().uuidString.lowercased()
        let openMessage = Components.Schemas.ScreenStreamOpen(
            _type: .stream_open,
            requestId: requestID,
            deviceId: deviceID.rawValue,
            clientKind: .desktop,
            clientInstanceId: "watch-relay-\(UUID().uuidString.lowercased())",
            watch: true
        )
        let encoded = try JSONEncoder().encode(openMessage)
        guard let text = String(data: encoded, encoding: .utf8) else {
            throw TrailError(code: .internal, message: "Could not encode watch relay open request.")
        }
        try await connection.sendText(text)
        try Task.checkCancellation()

        while true {
            let message = try await connection.receive()
            try Task.checkCancellation()
            switch message {
            case let .string(reply):
                guard let data = reply.data(using: .utf8), data.count <= maximumTextFrameBytes else {
                    throw TrailError(code: .protocolMismatch, message: "Holder sent an oversized stream frame.", retryable: false)
                }
                let kind = try JSONDecoder().decode(EventDiscriminator.self, from: data).type
                switch kind {
                case "stream.opened":
                    return try JSONDecoder().decode(Components.Schemas.ScreenStreamOpenedEvent.self, from: data)
                case "stream.error":
                    let wireError = try JSONDecoder().decode(Components.Schemas.ScreenStreamPreOpenErrorEvent.self, from: data)
                    throw TrailError(
                        code: mapErrorCode(wireError.errorCode),
                        message: wireError.errorMessage,
                        retryable: wireError.retryable,
                        details: (wireError.errorDetails ?? []).map { TrailErrorDetail(key: $0.key, value: $0.value) }
                    )
                default:
                    throw TrailError(
                        code: .protocolMismatch,
                        message: "Holder sent an unexpected pre-open stream event.",
                        retryable: false,
                        details: [.init(key: "type", value: kind)]
                    )
                }
            case .data:
                throw TrailError(code: .protocolMismatch, message: "Holder sent binary media before stream.opened.", retryable: false)
            @unknown default:
                throw TrailError(code: .protocolMismatch, message: "Holder sent an unknown WebSocket frame.", retryable: false)
            }
        }
    }

    private static func receiveNextEvent(
        connection: RelayConnection
    ) async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                guard let received = try await connection.receiveIfOpen() else { return nil }
                message = received
            } catch {
                if await connection.isClosed { return nil }
                logger.debug("Foreign watch relay lost the holder", ["error": .error(error)])
                throw ScreenStreamTerminal.producerFailure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The connection to the Trail that holds the device dropped.",
                    retryable: true
                ))
            }
            switch message {
            case let .data(frame):
                do {
                    let decoded = try ScreenStreamWireCodec.decodeTagged(frame)
                    let chunk = try attachContentRotation(decoded.contentRotation, to: decoded.chunk)
                    return decoded.companion ? .companion(chunk) : .chunk(chunk)
                } catch {
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: .protocolMismatch,
                        message: "Holder sent an invalid binary screen stream frame.",
                        retryable: false
                    ))
                }
            case let .string(text):
                guard let data = text.data(using: .utf8), data.count <= maximumTextFrameBytes else {
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: .protocolMismatch,
                        message: "Holder sent an oversized screen stream text frame.",
                        retryable: false
                    ))
                }
                let kind: String
                do {
                    kind = try JSONDecoder().decode(EventDiscriminator.self, from: data).type
                } catch {
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: .protocolMismatch,
                        message: "Holder sent a malformed screen stream text frame.",
                        retryable: false
                    ))
                }
                switch kind {
                case "stream.closed":
                    return nil
                case "stream.error":
                    guard let active = try? JSONDecoder().decode(Components.Schemas.ScreenStreamActiveErrorEvent.self, from: data) else {
                        throw ScreenStreamTerminal.producerFailure(TrailError(
                            code: .protocolMismatch,
                            message: "Holder sent a malformed screen stream error.",
                            retryable: false
                        ))
                    }
                    throw ScreenStreamTerminal.producerFailure(TrailError(
                        code: mapErrorCode(active.errorCode),
                        message: active.errorMessage,
                        retryable: active.retryable,
                        details: (active.errorDetails ?? []).map { TrailErrorDetail(key: $0.key, value: $0.value) }
                    ))
                case "stream.ready", "stream.keyframeRequested", "pong", "stream.statistics", "stream.touch":
                    continue
                default:
                    continue
                }
            @unknown default:
                continue
            }
        }
    }

    private static func attachContentRotation(
        _ contentRotation: Int?,
        to chunk: EncodedScreenChunk
    ) throws -> EncodedScreenChunk {
        guard let contentRotation, let pixelSize = chunk.geometry.pixelSize else { return chunk }
        let quarterTurned = contentRotation % 2 == 1
        let nativeSize = quarterTurned
            ? try ScreenPixelSize(width: pixelSize.height, height: pixelSize.width)
            : pixelSize
        let display = try ScreenDisplay(
            identifier: 0,
            panelCount: 1,
            posture: nil,
            nativePixelSize: nativeSize,
            contentRotation: contentRotation
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: chunk.geometry.viewportInScreenPoints,
            pixelSize: pixelSize,
            scale: chunk.geometry.scale,
            display: display
        )
        return try EncodedScreenChunk(
            kind: chunk.kind,
            codec: chunk.codec,
            format: chunk.format,
            epoch: chunk.epoch,
            sequence: chunk.sequence,
            capturedAtMonotonicNanoseconds: chunk.capturedAtMonotonicNanoseconds,
            geometry: geometry,
            payload: chunk.payload
        )
    }

    private static func mapErrorCode(_ code: Components.Schemas.ErrorCode) -> TrailErrorCode {
        TrailErrorCode(rawValue: code.rawValue) ?? .daemonUnavailable
    }
}

private actor RelayConnection {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private(set) var isClosed = false

    init(session: URLSession, socket: URLSessionWebSocketTask) {
        self.session = session
        self.socket = socket
    }

    func sendText(_ text: String) async throws {
        guard !isClosed else { throw CancellationError() }
        try await socket.send(.string(text))
    }

    func sendRequestKeyframe() async {
        guard !isClosed else { return }
        let message = Components.Schemas.ScreenStreamRequestKeyframe(
            _type: .stream_requestKeyframe,
            requestId: UUID().uuidString.lowercased()
        )
        guard let data = try? JSONEncoder().encode(message),
              let text = String(data: data, encoding: .utf8)
        else { return }
        do {
            try await socket.send(.string(text))
        } catch {
            // Best effort: the stream may already be closing.
            TrailLogger(.daemon, "watch-relay").debug("Watch relay keyframe request failed", ["error": .error(error)])
        }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        guard !isClosed else { throw CancellationError() }
        return try await socket.receive()
    }

    func receiveIfOpen() async throws -> URLSessionWebSocketTask.Message? {
        guard !isClosed else { return nil }
        return try await socket.receive()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
