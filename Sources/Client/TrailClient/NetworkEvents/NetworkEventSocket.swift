import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum NetworkEventSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

protocol NetworkEventSocket: Sendable {
    func send(text: String) async throws
    func receive() async throws -> NetworkEventSocketMessage
    func close() async
}

protocol NetworkEventSocketFactory: Sendable {
    func connect(to endpoint: DaemonEndpoint) async throws -> any NetworkEventSocket
}

struct SystemNetworkEventSocketFactory: NetworkEventSocketFactory {
    func connect(to endpoint: DaemonEndpoint) async throws -> any NetworkEventSocket {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Network live events are unavailable on Windows."
        )
#else
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon URL is invalid.")
        }
        components.scheme = endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        components.path = "/v0/network-events"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The Network live event URL is invalid."
            )
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        endpoint.authorize(&request)
        request.setValue(
            endpoint.protocolVersion.description,
            forHTTPHeaderField: "X-Trail-Protocol-Version"
        )
TrailClientNameHeader.apply(endpoint, to: &request)
        return FoundationNetworkEventSocket(request: request, session: endpoint.urlSession)
#endif
    }
}

#if !os(Windows)
private actor FoundationNetworkEventSocket: NetworkEventSocket {
    private let task: URLSessionWebSocketTask
    private var closed = false

    init(request: URLRequest, session: URLSession = .shared) {
        task = session.webSocketTask(with: request)
        task.resume()
    }

    func send(text: String) async throws {
        guard !closed else { throw Self.cancelled() }
        do {
            try await task.send(.string(text))
        } catch {
            throw normalize(error)
        }
    }

    func receive() async throws -> NetworkEventSocketMessage {
        guard !closed else { throw Self.cancelled() }
        do {
            switch try await task.receive() {
            case let .string(text): return .text(text)
            case let .data(data): return .binary(data)
            @unknown default:
                throw TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon sent an unsupported Network live event frame."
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
                return TrailClientError(
                    code: .unauthenticated,
                    message: "The daemon rejected the Network live event credential."
                )
            case 403:
                return TrailClientError(
                    code: .forbidden,
                    message: "The daemon refused the Network live event connection."
                )
            case 400 ..< 500:
                return TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon rejected the Network live event handshake."
                )
            case 500 ... 599:
                return TrailClientError(
                    code: .daemonUnavailable,
                    message: "The daemon could not accept the Network live event connection.",
                    retryable: true
                )
            default: break
            }
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Network live event connection failed.",
            retryable: true
        )
    }

    private static func cancelled() -> TrailClientError {
        TrailClientError(code: .cancelled, message: "The Network live event connection was cancelled.")
    }
}
#endif
