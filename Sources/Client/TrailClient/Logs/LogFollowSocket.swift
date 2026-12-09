import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LogFollowSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

protocol LogFollowSocket: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> LogFollowSocketMessage
    func close() async
}

protocol LogFollowSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any LogFollowSocket
}

struct SystemLogFollowSocketFactory: LogFollowSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any LogFollowSocket {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The local log follow transport is unavailable on Windows."
        )
#else
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon URL is invalid.")
        }
        components.scheme = endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        components.path = "/v0/log-follows"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw TrailClientError(code: .daemonUnavailable, message: "The log follow URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        endpoint.authorize(&request)
        request.setValue(endpoint.protocolVersion.description, forHTTPHeaderField: "X-Trail-Protocol-Version")
TrailClientNameHeader.apply(endpoint, to: &request)
        return FoundationLogFollowSocket(request: request, session: endpoint.urlSession)
#endif
    }
}

#if !os(Windows)
private actor FoundationLogFollowSocket: LogFollowSocket {
    private let task: URLSessionWebSocketTask
    private var closed = false

    init(request: URLRequest, session: URLSession = .shared) {
        task = session.webSocketTask(with: request)
        task.resume()
    }

    func send(text: String) async throws {
        guard !closed else { throw Self.cancelled() }
        do { try await task.send(.string(text)) } catch { throw normalize(error) }
    }

    func receive() async throws -> LogFollowSocketMessage {
        guard !closed else { throw Self.cancelled() }
        do {
            switch try await task.receive() {
            case let .string(text): return .text(text)
            case let .data(data): return .binary(data)
            @unknown default:
                throw TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon sent an unsupported log follow frame."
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
        if error is CancellationError { return Self.cancelled() }
        if let response = task.response as? HTTPURLResponse {
            switch response.statusCode {
            case 401:
                return TrailClientError(code: .unauthenticated, message: "The daemon rejected the current credential.")
            case 403:
                return TrailClientError(code: .forbidden, message: "The daemon refused the log follow connection.")
            case 400 ..< 500:
                return TrailClientError(code: .protocolMismatch, message: "The daemon rejected the log follow handshake.")
            case 500 ... 599:
                return TrailClientError(
                    code: .daemonUnavailable,
                    message: "The daemon could not accept the log follow connection.",
                    retryable: true
                )
            default: break
            }
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return Self.cancelled()
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The log follow transport failed.",
            retryable: true
        )
    }

    private static func cancelled() -> TrailClientError {
        TrailClientError(code: .cancelled, message: "The log follow was cancelled.")
    }
}
#endif

