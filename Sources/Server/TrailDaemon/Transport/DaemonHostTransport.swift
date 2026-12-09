import TrailRuntime

/// A process-level request to stop the daemon (SIGTERM/SIGINT in production).
struct DaemonTerminationRequest: Sendable, Hashable {
    let signal: String
}

enum DaemonHostTransport {
    static let defaultMaximumWebSocketMessageBytes = 1_048_576

    /// Runs the sole local host transport for this daemon process.
    ///
    /// `onListening` runs only after the loopback socket is bound and before requests are
    /// accepted, so the composition root can publish the registry atomically at that point.
    /// `onShutdownRequested` runs once after Runtime shutdown finishes, whether shutdown came
    /// from the authenticated endpoint, a process signal, cancellation, or listener failure.
    ///
    /// `terminationRequests` delivers process signals. The first one takes the same orderly path
    /// as the authenticated shutdown endpoint: the Runtime drains Session holds and streams
    /// first, then the listener is cancelled. Letting the listener quiesce first would wait on
    /// WebSocket handlers that only end once the Runtime closes what they hold.
    static func run(
        application: DaemonApplication,
        token: DaemonBearerToken,
        port: Int = 0,
        maximumWebSocketMessageBytes: Int = defaultMaximumWebSocketMessageBytes,
        logger: TrailLogger = TrailLogger(.daemon, "transport"),
        terminationRequests: AsyncStream<DaemonTerminationRequest>? = nil,
        onListening: @escaping @Sendable (Int) async throws -> Void,
        onShutdownRequested: @escaping @Sendable () async -> Void,
        remoteAccess: RemoteAccessService? = nil
    ) async throws {
        guard (0...65_535).contains(port) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The daemon listener port is invalid.",
                details: [.init(key: "field", value: "port")]
            )
        }
        guard maximumWebSocketMessageBytes > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The WebSocket message limit must be positive.",
                details: [.init(key: "field", value: "maximumWebSocketMessageBytes")]
            )
        }

        #if os(Windows)
        _ = application
        _ = token
        _ = logger
        _ = terminationRequests
        _ = onListening
        _ = onShutdownRequested
        _ = remoteAccess
        throw TrailError(
            code: .hostTransportUnavailable,
            message: "The Trail daemon host transport is unavailable on Windows in R1."
        )
        #else
        try await runAvailableHostTransport(
            application: application,
            token: token,
            port: port,
            maximumWebSocketMessageBytes: maximumWebSocketMessageBytes,
            logger: logger,
            terminationRequests: terminationRequests,
            onListening: onListening,
            onShutdownRequested: onShutdownRequested,
            remoteAccess: remoteAccess
        )
        #endif
    }
}

