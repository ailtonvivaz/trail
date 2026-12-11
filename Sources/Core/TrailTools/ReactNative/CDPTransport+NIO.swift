#if os(Linux)
    import Foundation
    import TrailLogging
    import TrailWebSocket

    /// The host's CDP socket: the shared NIO client (`TrailWebSocket`); Linux's Foundation has no
    /// working `URLSessionWebSocketTask`.
    func makeHostCDPTransport(url: URL, origin: String) -> any CDPTransport {
        NIOCDPTransport(url: url, origin: origin)
    }

    /// A Metro inspector socket with the `Origin` header Metro checks. It connects as soon as it is
    /// made, like `URLSessionWebSocketTask.resume()`; the first send or receive waits for it.
    final class NIOCDPTransport: CDPTransport, Sendable {
        /// Heap snapshots and bodies arrive as large frames.
        private static let maximumMessageBytes = 64 * 1_024 * 1_024
        private static let connectTimeout: TimeInterval = 10

        private let connection: Task<NIOWebSocketClient, any Error>

        init(url: URL, origin: String) {
            connection = Task {
                try await NIOWebSocketClient.connect(
                    url: url,
                    headers: ["Origin": origin],
                    timeout: Self.connectTimeout,
                    maximumMessageBytes: Self.maximumMessageBytes
                )
            }
        }

        func send(_ text: String) async throws {
            do {
                try await connection.value.send(text: text)
            } catch let failure as WebSocketClientFailure {
                throw Self.cdpFailure(failure)
            }
        }

        func receive() async throws -> String {
            do {
                switch try await connection.value.receive() {
                case let .text(text): return text
                case let .binary(data): return String(decoding: data, as: UTF8.self)
                }
            } catch let failure as WebSocketClientFailure {
                throw Self.cdpFailure(failure)
            }
        }

        func close() async {
            connection.cancel()
            do {
                try await connection.value.close()
            } catch {
                // Never connected (or cancelled while connecting): nothing to close.
                ReactNativeLog.inspector.debug("CDP socket closed before it connected", ["error": .error(error)])
            }
        }

        /// A close frame from the peer carries why (React Native names the debugger that took over).
        private static func cdpFailure(_ failure: WebSocketClientFailure) -> any Error {
            switch failure {
            // 1005: "no status received" (RFC 6455 §7.4.1), what URLSession reports for a bare close.
            case let .closed(code, reason): CDPTransportClosed(code: code ?? 1005, reason: reason)
            default: failure
            }
        }
    }
#endif
