import Foundation

/// A fold connection that can tell when its fold may have changed (hinge, lit panel or physical
/// orientation), so an observer re-reads it on a platform signal instead of on a blind timer.
///
/// Optional: a fold connection without it is observed on the safety interval alone. A signal
/// carries no value, only "read again"; it may fire for a change the read does not show (the
/// reader drops equal values), and should not miss one it can see. It must not cost a device
/// round trip per signal.
public protocol DeviceFoldChangeObserving: DeviceFoldConnection {
    /// Signals until the stream is dropped or its consumer is cancelled, which releases whatever
    /// the connection holds for it. It ends by itself when the platform source or the Session
    /// goes away. Fails `capability_unavailable` on a device with no fold.
    func foldChanges() async throws -> AsyncStream<Void>
}

/// Fan-out of "the fold may have changed" to every open `foldChanges()` stream of a fold
/// controller. Not thread-safe on its own: the owning actor calls it from its isolation.
public struct DeviceFoldChangeSubscribers: Sendable {
    private var next: UInt64 = 0
    private var continuations: [UInt64: AsyncStream<Void>.Continuation] = [:]

    public init() {}

    public var isEmpty: Bool { continuations.isEmpty }

    /// Adds a subscriber; returns its id (to remove it) and its stream. The stream keeps only the
    /// newest pending signal: a burst while nobody reads is one signal.
    public mutating func add() -> (id: UInt64, stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        next &+= 1
        continuations[next] = continuation
        return (next, stream, continuation)
    }

    public mutating func remove(_ id: UInt64) {
        continuations.removeValue(forKey: id)
    }

    public func signal() {
        for continuation in continuations.values {
            continuation.yield()
        }
    }

    /// Ends every stream (the controller closed).
    public mutating func finishAll() {
        let ended = continuations.values
        continuations = [:]
        ended.forEach { $0.finish() }
    }
}
