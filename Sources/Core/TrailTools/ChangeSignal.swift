import Synchronization

/// A broadcast of "something changed" for state that lives inside the daemon (a controller's
/// own entries, a session table), so an observer re-reads on the change instead of on a timer.
///
/// Many observers may listen at once, each through its own stream; a stream yields at most one
/// pending wake-up (latest-only), so a burst of changes is one wake-up per observer. A signal
/// carries no value: the observer reads the state again. Dropping the stream, or cancelling its
/// consumer, removes the observer.
public final class ChangeSignal<Key: Hashable & Sendable>: Sendable {
    private struct Observer {
        /// nil observes every key.
        let key: Key?
        let continuation: AsyncStream<Void>.Continuation
    }

    private struct State {
        var nextID: UInt64 = 0
        var observers: [UInt64: Observer] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// A stream that yields after each change of `key` (or of any key when `key` is nil).
    public func changes(for key: Key? = nil) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64 in
            state.nextID += 1
            state.observers[state.nextID] = Observer(key: key, continuation: continuation)
            return state.nextID
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Tells the observers of `key`, and those of every key, that it changed.
    public func notify(_ key: Key) {
        let targets = state.withLock { state in
            state.observers.values.filter { $0.key == nil || $0.key == key }.map(\.continuation)
        }
        for continuation in targets { continuation.yield() }
    }

    /// Tells every observer, whatever its key.
    public func notifyAll() {
        let targets = state.withLock { state in state.observers.values.map(\.continuation) }
        for continuation in targets { continuation.yield() }
    }

    /// The number of observers now (tests check that a dropped stream leaves none).
    public var observerCount: Int {
        state.withLock { $0.observers.count }
    }

    private func remove(_ id: UInt64) {
        state.withLock { _ = $0.observers.removeValue(forKey: id) }
    }
}

public enum ChangeSignals {
    /// One stream that yields when any of `streams` does. It ends only when its consumer stops:
    /// a source that ends leaves the others (and the observer's safety interval) in charge.
    public static func merged(_ streams: [AsyncStream<Void>]) -> AsyncStream<Void> {
        let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relays = streams.map { stream in
            Task {
                for await _ in stream { continuation.yield() }
            }
        }
        continuation.onTermination = { @Sendable _ in
            for relay in relays { relay.cancel() }
        }
        return merged
    }
    /// `stream`'s first signal, then the end: an observer that reopens its source when it ends
    /// opens the real one again at once (a stand-in that only says "now it may be there").
    public static func endingAfterFirst(_ stream: AsyncStream<Void>) -> AsyncStream<Void> {
        let (once, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relay = Task {
            for await _ in stream {
                continuation.yield()
                break
            }
            continuation.finish()
        }
        continuation.onTermination = { @Sendable _ in relay.cancel() }
        return once
    }
}
