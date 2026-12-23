import Foundation

extension TrailClient {
    /// Observes one topic on the client's single shared connection to the daemon.
    ///
    /// The connection opens with the first subscription and closes with the last. If it drops, every
    /// stream yields `.stale`, the client reconnects with backoff (re-resolving the daemon, which may
    /// have restarted) and resubscribes from its cursor. The stream ends only when the caller cancels
    /// or the daemon ends the subscription for good.
    public func observe<Value: Sendable>(
        _ topic: TrailObservationTopic<Value>
    ) -> AsyncThrowingStream<TrailObserved<Value>, any Error> {
        let client = self
        let connection = liveConnections.connection {
            TrailLiveConnection(
                clientKind: clientKind.rawValue,
                clientInstanceID: clientInstanceID,
                renegotiate: { try await client.speaksAnotherProtocol(than: $0) }
            ) { factory, path in
                try await client.withEnsuredEndpoint { endpoint in
                    TrailLiveConnection.Opening(
                        socket: try await factory.connect(to: endpoint, path: path),
                        endpoint: endpoint
                    )
                }
            }
        }
        return connection.stream(topic)
    }
}

/// Holds the shared connection of a `TrailClient` (a struct): every copy of the client shares the
/// same store, hence the same connection while anyone observes.
///
/// The reference is weak on purpose: the connection's connector captures the client, which holds
/// this store. Live streams keep the connection alive; when the last one is gone the connection is
/// released and the next `observe` creates a fresh one, so there is no client -> store ->
/// connection -> client cycle.
final class TrailLiveConnectionStore: @unchecked Sendable {
    private let lock = NSLock()
    private weak var current: TrailLiveConnection?

    func connection(make: () -> TrailLiveConnection) -> TrailLiveConnection {
        lock.lock()
        defer { lock.unlock() }
        if let current { return current }
        let created = make()
        current = created
        return created
    }
}
