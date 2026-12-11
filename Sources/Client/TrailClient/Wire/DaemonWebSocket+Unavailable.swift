#if os(Windows)
    import Foundation
    import FoundationNetworking

    /// No live channel on Windows yet.
    enum DaemonWebSocketTransports {
        static func open(
            request: URLRequest, session: URLSession, maximumMessageBytes: Int
        ) async throws -> any DaemonWebSocketTransport {
            throw DaemonWebSocketFailure.unavailableOnHost
        }
    }
#endif
