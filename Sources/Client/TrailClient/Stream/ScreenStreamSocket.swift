import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ScreenStreamSocketMessage: Sendable {
    case text(String)
    case binary(Data)
}

protocol ScreenStreamSocket: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> ScreenStreamSocketMessage
    func close() async
}

protocol ScreenStreamSocketFactory: Sendable {
    func connect(
        to endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> any ScreenStreamSocket
}

struct SystemScreenStreamSocketFactory: ScreenStreamSocketFactory {
    func connect(
        to endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> any ScreenStreamSocket {
#if os(Windows)
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "The local screen stream transport is unavailable on Windows."
        )
#else
        guard var components = URLComponents(
            url: endpoint.baseURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon URL is invalid.")
        }
        components.scheme = endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        components.path = "/v0/screen-streams"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The screen stream URL is invalid."
            )
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = max(
            0.001,
            min(3, Double(timeoutNanoseconds) / 1_000_000_000)
        )
        endpoint.authorize(&request)
        request.setValue(
            endpoint.protocolVersion.description,
            forHTTPHeaderField: "X-Trail-Protocol-Version"
        )
TrailClientNameHeader.apply(endpoint, to: &request)
        return FoundationScreenStreamSocket(request: request, session: endpoint.urlSession)
#endif
    }
}

#if !os(Windows)
actor FoundationScreenStreamSocket: ScreenStreamSocket {
    private let task: URLSessionWebSocketTask
    private var closed = false

    init(request: URLRequest, session: URLSession = .shared) {
        self.task = session.webSocketTask(with: request)
        // The default (1 MiB) refuses valid media messages; the receive ceiling of this channel
        // is the largest message the binary codec admits. Text events keep their own, smaller
        // limit in `ScreenStreamProtocol`.
        task.maximumMessageSize = ScreenStreamBinaryLimits.maximumMessageBytes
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

    func receive() async throws -> ScreenStreamSocketMessage {
        guard !closed else { throw Self.cancelled() }
        do {
            switch try await task.receive() {
            case let .string(text):
                // The transport ceiling is sized for media; text events keep their own, smaller one.
                guard text.utf8.count <= ScreenStreamProtocol.maximumTextFrameBytes else {
                    throw Self.messageTooBig()
                }
                return .text(text)
            case let .data(data):
                guard data.count <= ScreenStreamBinaryLimits.maximumMessageBytes else {
                    throw Self.messageTooBig()
                }
                return .binary(data)
            @unknown default:
                throw TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon sent an unsupported screen stream frame."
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
        // URLSession reports a message above `maximumMessageSize` as EMSGSIZE.
        if (error as NSError).isMessageTooLong {
            return Self.messageTooBig()
        }
        if let response = task.response as? HTTPURLResponse {
            switch response.statusCode {
            case 401:
                return TrailClientError(
                    code: .unauthenticated,
                    message: "The daemon rejected the current screen stream credential."
                )
            case 403:
                return TrailClientError(
                    code: .forbidden,
                    message: "The daemon refused the screen stream connection."
                )
            case 400 ..< 500:
                return TrailClientError(
                    code: .protocolMismatch,
                    message: "The daemon rejected the screen stream handshake."
                )
            case 500 ... 599:
                return TrailClientError(
                    code: .daemonUnavailable,
                    message: "The daemon could not accept the screen stream handshake.",
                    retryable: true
                )
            default:
                break
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return TrailClientError(
                    code: .unauthenticated,
                    message: "The daemon rejected the current screen stream credential."
                )
            case .cancelled:
                return Self.cancelled()
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                 .notConnectedToInternet, .timedOut, .dnsLookupFailed,
                 .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return TrailClientError(
                    code: .daemonUnavailable,
                    message: "The screen stream transport is temporarily unavailable.",
                    retryable: true
                )
            default:
                break
            }
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The screen stream transport failed.",
            retryable: true
        )
    }

    private static func messageTooBig() -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon sent a screen stream message larger than the protocol allows."
        )
    }

    private static func cancelled() -> TrailClientError {
        TrailClientError(code: .cancelled, message: "The screen stream was cancelled.")
    }
}
private extension NSError {
    var isMessageTooLong: Bool {
        domain == NSPOSIXErrorDomain && code == Int(EMSGSIZE)
    }
}
#endif
