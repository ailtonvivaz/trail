// MARK: - SwiftNIO (Linux)

#if os(Linux)
    import Foundation
    import FoundationNetworking
    import TrailWebSocket

    enum DaemonWebSocketTransports {
        static func open(
            request: URLRequest, session: URLSession, maximumMessageBytes: Int
        ) async throws -> any DaemonWebSocketTransport {
            // `session` carries Apple-only TLS pinning; Linux reaches only the loopback daemon.
            guard let url = request.url, url.scheme == "ws" else {
                // Remote access (wss with pinning) is a Mac and iPhone feature.
                throw DaemonWebSocketFailure.failed
            }
            do {
                let client = try await NIOWebSocketClient.connect(
                    url: url,
                    headers: request.allHTTPHeaderFields ?? [:],
                    timeout: request.timeoutInterval,
                    maximumMessageBytes: maximumMessageBytes
                )
                return NIODaemonWebSocketTransport(client: client)
            } catch let failure as WebSocketClientFailure {
                throw NIODaemonWebSocketTransport.daemonFailure(failure)
            }
        }
    }

    /// A loopback (`ws`) daemon channel over the shared NIO client (`TrailWebSocket`), its failures
    /// mapped to the daemon's.
    private struct NIODaemonWebSocketTransport: DaemonWebSocketTransport {
        let client: NIOWebSocketClient

        func send(text: String) async throws {
            do {
                try await client.send(text: text)
            } catch let failure as WebSocketClientFailure {
                throw Self.daemonFailure(failure)
            }
        }

        func receive() async throws -> DaemonWebSocketMessage {
            do {
                switch try await client.receive() {
                case let .text(text): return .text(text)
                case let .binary(data): return .binary(data)
                }
            } catch let failure as WebSocketClientFailure {
                throw Self.daemonFailure(failure)
            }
        }

        func close() async {
            await client.close()
        }

        static func daemonFailure(_ failure: WebSocketClientFailure) -> DaemonWebSocketFailure {
            switch failure {
            case .invalidURL, .closed: .failed
            case .cancelled: .cancelled
            case .unreachable: .unreachable
            case let .refused(status): status.flatMap(DaemonWebSocketFailure.upgrade(status:)) ?? .handshakeRejected
            case .unsupportedFrame: .unsupportedFrame
            }
        }
    }
#endif
