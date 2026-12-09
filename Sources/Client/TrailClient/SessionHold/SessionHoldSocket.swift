import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum SessionHoldSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

protocol SessionHoldSocket: Sendable {
    func send(text: String) async throws
    func receive() async throws -> SessionHoldSocketMessage
    func close() async
}

protocol SessionHoldSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any SessionHoldSocket
}

struct SystemSessionHoldSocketFactory: SessionHoldSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any SessionHoldSocket {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The local Session hold transport is unavailable on Windows."
        )
#else
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon URL is invalid.")
        }
        components.scheme = "ws"
        components.path = "/v0/session-holds"
        guard let url = components.url else {
            throw TrailClientError(code: .daemonUnavailable, message: "The Session hold URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        endpoint.authorize(&request)
        request.setValue(endpoint.protocolVersion.description, forHTTPHeaderField: "X-Trail-Protocol-Version")
TrailClientNameHeader.apply(endpoint, to: &request)
        return FoundationSessionHoldSocket(request: request, session: endpoint.urlSession)
#endif
    }
}

#if !os(Windows)
private actor FoundationSessionHoldSocket: SessionHoldSocket {
    private let task: URLSessionWebSocketTask
    private var closed = false

    init(request: URLRequest, session: URLSession = .shared) {
        task = session.webSocketTask(with: request)
        task.resume()
    }

    func send(text: String) async throws {
        guard !closed else { throw CancellationError() }
        do {
            try await task.send(.string(text))
        } catch {
            throw normalize(error)
        }
    }

    func receive() async throws -> SessionHoldSocketMessage {
        guard !closed else { throw CancellationError() }
        do {
            switch try await task.receive() {
            case let .string(text): return .text(text)
            case let .data(data): return .binary(data)
            @unknown default:
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The daemon sent an unsupported WebSocket frame."
                )
            }
        } catch {
            throw normalize(error)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        task.cancel(with: .normalClosure, reason: nil)
    }

    private func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError { return error }
        if error is CancellationError {
            return TrailClientError(
                code: .cancelled,
                message: "The Session hold connection was cancelled."
            )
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
            message: "The Session hold connection failed.",
            retryable: true
        )
    }
}
#endif
