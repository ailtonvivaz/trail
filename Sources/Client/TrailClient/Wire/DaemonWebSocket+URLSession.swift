// MARK: - URLSession (Apple platforms)

#if !os(Linux) && !os(Windows)
    import Foundation

    enum DaemonWebSocketTransports {
        static func open(
            request: URLRequest, session: URLSession, maximumMessageBytes: Int
        ) async throws -> any DaemonWebSocketTransport {
            URLSessionDaemonWebSocketTransport(
                request: request, session: session, maximumMessageBytes: maximumMessageBytes)
        }
    }

    private final class URLSessionDaemonWebSocketTransport: DaemonWebSocketTransport, @unchecked Sendable {
        // URLSessionWebSocketTask is thread-safe; the class only forwards to it.
        private let task: URLSessionWebSocketTask

        init(request: URLRequest, session: URLSession, maximumMessageBytes: Int) {
            task = session.webSocketTask(with: request)
            task.maximumMessageSize = maximumMessageBytes
            task.resume()
        }

        func send(text: String) async throws {
            do { try await task.send(.string(text)) } catch { throw failure(for: error) }
        }

        func receive() async throws -> DaemonWebSocketMessage {
            let message: URLSessionWebSocketTask.Message
            do { message = try await task.receive() } catch { throw failure(for: error) }
            switch message {
            case let .string(text): return .text(text)
            case let .data(data): return .binary(data)
            @unknown default: throw DaemonWebSocketFailure.unsupportedFrame
            }
        }

        func close() async {
            task.cancel(with: .normalClosure, reason: nil)
        }

        private func failure(for error: any Error) -> DaemonWebSocketFailure {
            if error is CancellationError { return .cancelled }
            if let response = task.response as? HTTPURLResponse,
               let failure = DaemonWebSocketFailure.upgrade(status: response.statusCode)
            {
                return failure
            }
            guard let urlError = error as? URLError else { return .failed }
            switch urlError.code {
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return .unauthenticated
            case .cancelled:
                return .cancelled
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet,
                 .timedOut, .dnsLookupFailed, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                return .unreachable
            default:
                return .failed
            }
        }
    }
#endif
