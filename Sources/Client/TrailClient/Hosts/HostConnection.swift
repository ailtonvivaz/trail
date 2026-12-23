import Foundation
import TrailLogging

/// One live connection to one host: owns the host's `TrailClient` and publishes whether it can be
/// used. Event-driven end to end. The first attempt brings the daemon up (`ensure`), then the
/// client's own multiplexed observation connection says when the link drops and returns, so no
/// timer polls; only a failed first contact retries, with exponential backoff.
///
/// The owner calls `start()` and, when done, `stop()` (the running task keeps the connection
/// alive until then).
public actor HostConnection {
    public nonisolated let host: TrailHost
    /// The client of this host; every operation for it goes through here (never a proxy).
    public nonisolated let client: TrailClient

    private static let logger = TrailLogger(.client, "host-connection")

    private let transport: HostTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private var current = HostConnectionState.connecting
    private var task: Task<Void, Never>?
    private var observers: [UUID: AsyncStream<HostConnectionState>.Continuation] = [:]

    public init(
        host: TrailHost,
        clientKind: TrailClientKind = .desktop,
        clientInstanceID: String = "client-\(UUID().uuidString.lowercased())"
    ) {
        let client = Self.makeClient(for: host, clientKind: clientKind, clientInstanceID: clientInstanceID)
        self.init(host: host, client: client, transport: .live(client: client))
    }

    init(
        host: TrailHost,
        client: TrailClient,
        transport: HostTransport,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.client = client
        self.transport = transport
        self.sleep = sleep
    }

    /// The client for `host`: the local registry path, or the pinned-TLS remote path.
    static func makeClient(
        for host: TrailHost,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) -> TrailClient {
        switch host.kind {
        case .local:
            TrailClient(clientKind: clientKind, clientInstanceID: clientInstanceID)
        #if canImport(Security)
        case let .remote(endpoint):
            TrailClient(remote: endpoint, clientInstanceID: clientInstanceID)
        #endif
        }
    }

    /// The current state, for a surface that reads once (the CLI). Surfaces that follow it use
    /// `states()`.
    public var state: HostConnectionState { current }

    /// The current state first, then every change. Latest wins if the consumer is slow.
    public func states() -> AsyncStream<HostConnectionState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: HostConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(current)
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    /// Begins connecting. Idempotent while running.
    public func start() {
        guard task == nil else { return }
        task = Task { await self.run() }
    }

    /// Stops reconnecting and releases the live connection. The state keeps its last value.
    public func stop() {
        task?.cancel()
        task = nil
    }

    /// Starts over from `connecting`, also out of a terminal state: after the person re-pairs or
    /// upgrades the Mac, or when the network changed.
    public func reconnect() {
        stop()
        set(.connecting)
        start()
    }

    // MARK: - Run

    private func run() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let version = try await transport.ensure()
                try Task.checkCancellation()
                guard Self.speaks(version) else {
                    set(.incompatible(daemon: version))
                    return
                }
                attempt = 0
                // Connected only once the live link has the Mac's first answer: a remote client
                // keeps the daemon it reached before, so `ensure` alone proves nothing after the
                // link dropped (Retry would show the old list as connected).
                if try await follow(version: version) { return }
                // The stream ended without an error: the daemon ended the subscription for good.
                // Contact it again from scratch (it may have restarted), with backoff.
                Self.logger.debug(
                    "The live connection ended; reconnecting.",
                    ["host": .id(host.id)]
                )
            } catch {
                if Task.isCancelled { return }
                if settle(error) { return }
            }
            let delay = TrailLiveConnection.backoff(attempt: attempt)
            attempt += 1
            do {
                try await sleep(delay)
            } catch {
                if Task.isCancelled { return }
                Self.logger.debug(
                    "The reconnect wait failed; retrying.",
                    ["host": .id(host.id), "errorType": .type(of: error)]
                )
            }
        }
    }

    /// Mirrors the client's live link into the state. Returns true when a terminal state ended it.
    private func follow(version: TrailProtocolVersion) async throws -> Bool {
        for try await liveness in transport.liveness() {
            try Task.checkCancellation()
            switch liveness {
            case .live:
                set(.connected(protocolVersion: version))
            case let .stale(error):
                // The client reconnects by itself; its stale signal is the only thing read here.
                if settle(error) { return true }
            }
        }
        return false
    }

    /// Maps a failure to a state. Returns true when it is terminal.
    private func settle(_ error: any Error) -> Bool {
        let mapped = error as? TrailClientError
            ?? TrailClientError(code: .daemonUnavailable, message: String(describing: error), retryable: true)
        Self.logger.debug(
            "Host connection failure.",
            ["host": .id(host.id), "code": .public(mapped.code)]
        )
        switch mapped.code {
        case .unauthenticated where !host.isLocal:
            // Only another Mac revokes: it forgot this device's certificate. The local daemon
            // answers 401 after a restart rotated its token, which the client reloads by itself.
            set(.revoked)
            return true
        case .protocolMismatch:
            set(.incompatible(daemon: nil))
            return true
        default:
            set(.unreachable(mapped))
            return false
        }
    }

    static func speaks(_ version: TrailProtocolVersion) -> Bool {
        TrailProtocolVersion.minimum ... .current ~= version
    }

    // MARK: - State

    private func set(_ new: HostConnectionState) {
        guard new != current else { return }
        current = new
        for continuation in observers.values { continuation.yield(new) }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }
}
