#if !os(Linux)
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    /// The host's CDP socket: `URLSessionWebSocketTask` (Apple platforms).
    func makeHostCDPTransport(url: URL, origin: String) -> any CDPTransport {
        URLSessionCDPTransport(url: url, origin: origin)
    }

    /// `URLSessionWebSocketTask` with the `Origin` header Metro checks and no system proxy.
    public final class URLSessionCDPTransport: CDPTransport, @unchecked Sendable {
        private let task: URLSessionWebSocketTask

        public init(url: URL, origin: String) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            let session = URLSession(configuration: configuration)
            var request = URLRequest(url: url)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            task = session.webSocketTask(with: request)
            // Heap snapshots and bodies arrive as large frames.
            task.maximumMessageSize = 64 * 1_024 * 1_024
            task.resume()
        }

        public func send(_ text: String) async throws {
            try await task.send(.string(text))
        }

        public func receive() async throws -> String {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                // A close frame from the peer carries why (React Native names the debugger that took over).
                guard task.closeCode != .invalid else { throw error }
                throw CDPTransportClosed(
                    code: task.closeCode.rawValue,
                    reason: task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                )
            }
            switch message {
            case let .string(text): return text
            case let .data(data): return String(decoding: data, as: UTF8.self)
            @unknown default: return ""
            }
        }

        public func close() async {
            task.cancel(with: .normalClosure, reason: nil)
        }
    }
#endif
