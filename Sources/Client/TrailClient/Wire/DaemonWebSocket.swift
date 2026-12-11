import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A message on a daemon WebSocket.
enum DaemonWebSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

/// One live channel to the daemon (observations, screen stream, log follow, Network events, Session
/// holds): the URL, the headers and the error wording come from here, so the five channels open and
/// fail the same way. The transport underneath is the host's:
///
/// - Apple platforms: `URLSessionWebSocketTask` on the endpoint's session (which carries the remote
///   access TLS pinning).
/// - Linux: SwiftNIO. swift-corelibs-foundation's WebSocket task needs a libcurl built with WebSocket
///   support, and distribution curls (Ubuntu 24.04's 8.5) are not, so the task never connects there.
/// - Windows: no live channel yet.
struct DaemonWebSocketChannel: Sendable {
    /// What the person reads in errors: "The daemon refused the \(noun) connection."
    let noun: String
    let path: String
    /// The largest message accepted from the daemon.
    var maximumMessageBytes = 1 << 20

    static let observation = DaemonWebSocketChannel(
        noun: "observation", path: "/v0/observations",
        // A large state value, such as an accessibility tree, comes whole.
        maximumMessageBytes: TrailLiveConnection.maximumServerMessageBytes)
    static let screenStream = DaemonWebSocketChannel(noun: "screen stream", path: "/v0/screen-streams")
    static let logFollow = DaemonWebSocketChannel(noun: "log follow", path: "/v0/log-follows")
    static let networkEvents = DaemonWebSocketChannel(noun: "Network live event", path: "/v0/network-events")
    static let sessionHold = DaemonWebSocketChannel(noun: "Session hold", path: "/v0/session-holds")

    /// Opens the channel on `endpoint`; `path` overrides the channel's own (observation topics);
    /// `timeout` bounds the connection and the upgrade.
    func connect(
        to endpoint: DaemonEndpoint, path: String? = nil, timeout: TimeInterval = 15
    ) async throws -> DaemonWebSocket {
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon URL is invalid.")
        }
        components.scheme = endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        components.path = path ?? self.path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw TrailClientError(code: .daemonUnavailable, message: "The \(noun) URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        endpoint.authorize(&request)
        request.setValue(endpoint.protocolVersion.description, forHTTPHeaderField: "X-Trail-Protocol-Version")
        TrailClientNameHeader.apply(endpoint, to: &request)
        do {
            let transport = try await DaemonWebSocketTransports.open(
                request: request, session: endpoint.urlSession, maximumMessageBytes: maximumMessageBytes)
            return DaemonWebSocket(transport: transport, channel: self)
        } catch {
            throw self.error(for: error)
        }
    }

    /// The channel's error for a transport failure.
    func error(for error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        let failure = (error as? DaemonWebSocketFailure) ?? (error is CancellationError ? .cancelled : .failed)
        switch failure {
        case .cancelled:
            return TrailClientError(code: .cancelled, message: "The \(noun) connection was cancelled.")
        case .unauthenticated:
            return TrailClientError(code: .unauthenticated, message: "The daemon rejected the current credential.")
        case .forbidden:
            return TrailClientError(code: .forbidden, message: "The daemon refused the \(noun) connection.")
        case .handshakeRejected:
            return TrailClientError(code: .protocolMismatch, message: "The daemon rejected the \(noun) handshake.")
        case .serverUnavailable:
            return TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon could not accept the \(noun) connection.",
                retryable: true
            )
        case .unreachable:
            return TrailClientError(
                code: .daemonUnavailable,
                message: "The \(noun) transport is temporarily unavailable.",
                retryable: true
            )
        case .unsupportedFrame:
            return TrailClientError(code: .protocolMismatch, message: "The daemon sent an unsupported \(noun) frame.")
        case .failed:
            return TrailClientError(code: .daemonUnavailable, message: "The \(noun) transport failed.", retryable: true)
        case .unavailableOnHost:
            return TrailClientError(
                code: .hostTransportUnavailable,
                message: "The \(noun) connection is unavailable on this host."
            )
        }
    }
}

/// Why a daemon WebSocket failed, whatever the transport.
enum DaemonWebSocketFailure: Error, Sendable, Equatable {
    case cancelled
    /// 401, or the transport's authentication challenge failed.
    case unauthenticated
    /// 403.
    case forbidden
    /// Another 4xx answer to the upgrade.
    case handshakeRejected
    /// A 5xx answer to the upgrade.
    case serverUnavailable
    /// The daemon could not be reached, or the connection dropped.
    case unreachable
    case unsupportedFrame
    case failed
    /// The host has no WebSocket transport (Windows).
    case unavailableOnHost

    /// The failure an upgrade answered with `status` stands for; nil for a status that is not an error.
    static func upgrade(status: Int) -> Self? {
        switch status {
        case 401: .unauthenticated
        case 403: .forbidden
        case 400..<500: .handshakeRejected
        case 500...599: .serverUnavailable
        default: nil
        }
    }
}

/// The host transport under a `DaemonWebSocket`. Errors are `DaemonWebSocketFailure`. Each host's file
/// (`DaemonWebSocket+URLSession`, `+NIO`, `+Unavailable`) provides `DaemonWebSocketTransports.open`.
protocol DaemonWebSocketTransport: Sendable {
    func send(text: String) async throws
    func receive() async throws -> DaemonWebSocketMessage
    func close() async
}

/// An open daemon channel. Conforms to each channel's socket protocol, so every channel uses the same
/// connection and the same error mapping.
actor DaemonWebSocket {
    private let transport: any DaemonWebSocketTransport
    private let channel: DaemonWebSocketChannel
    private var closed = false

    init(transport: any DaemonWebSocketTransport, channel: DaemonWebSocketChannel) {
        self.transport = transport
        self.channel = channel
    }

    func send(text: String) async throws {
        guard !closed else { throw channel.error(for: DaemonWebSocketFailure.cancelled) }
        do { try await transport.send(text: text) } catch { throw channel.error(for: error) }
    }

    func receive() async throws -> DaemonWebSocketMessage {
        guard !closed else { throw channel.error(for: DaemonWebSocketFailure.cancelled) }
        do { return try await transport.receive() } catch { throw channel.error(for: error) }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await transport.close()
    }
}
