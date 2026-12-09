import Foundation

/// Whether the live link to the daemon is up. `stale` carries why the last attempt failed.
enum HostLiveness: Sendable {
    case live
    case stale(TrailClientError)
}

/// What `HostConnection` needs from the wire, as two closures so tests substitute a fake without a
/// daemon or a socket.
struct HostTransport: Sendable {
    /// Reaches the daemon (starting a local one) and returns the protocol both sides speak.
    var ensure: @Sendable () async throws -> TrailProtocolVersion
    /// Follows the live link; it reconnects by itself and yields `stale` while it is down.
    var liveness: @Sendable () -> AsyncThrowingStream<HostLiveness, any Error>

    static func live(client: TrailClient) -> HostTransport {
        HostTransport(
            ensure: { try await client.ensureDaemon().protocolVersion },
            liveness: {
                let observed = client.observe(TrailObservationTopic<DeviceList>.devices)
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        do {
                            for try await item in observed {
                                if case let .stale(error) = item {
                                    continuation.yield(.stale(error))
                                } else {
                                    continuation.yield(.live)
                                }
                            }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        )
    }
}
