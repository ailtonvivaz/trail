import Foundation
import Synchronization
import TrailRuntime

/// Fans every `SessionLeaseChange` out to who-uses-the-device. Every change reaches every listener
/// (unbounded, few and small): a lease taken and let go between two reads still shows its client.
final class DaemonLeaseChangeFeed: SessionLeaseChangeSink, Sendable {
    private let listeners = Mutex<[UUID: AsyncStream<SessionLeaseChange>.Continuation]>([:])

    func record(_ change: SessionLeaseChange) {
        let continuations = listeners.withLock { Array($0.values) }
        for continuation in continuations { continuation.yield(change) }
    }

    /// Every change from now on, until the caller stops iterating.
    func changes() -> AsyncStream<SessionLeaseChange> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SessionLeaseChange>.makeStream(bufferingPolicy: .unbounded)
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.listeners.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }
}
