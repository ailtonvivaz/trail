import Synchronization

/// Whether anyone watches a Session's application context (a client subscribed to its snapshots). A platform whose
/// context is read by polling (the physical iPhone) reads at its shortest cadence while watched, so a change made on
/// the device shows at once, and backs off when nobody looks (poll audit P2, B25). A platform with push events
/// ignores it.
public final class ApplicationContextDemand: Sendable {
    private struct State {
        var watchers = 0
        var subscribers: [UInt64: AsyncStream<Void>.Continuation] = [:]
        var nextSubscriber: UInt64 = 0
        var finished = false
    }

    private let state = Mutex(State())

    public init() {}

    public var isWatched: Bool {
        state.withLock { $0.watchers > 0 }
    }

    /// Signals each time the context goes from unwatched to watched or back.
    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> UInt64? in
            guard !state.finished else { return nil }
            state.nextSubscriber &+= 1
            state.subscribers[state.nextSubscriber] = continuation
            return state.nextSubscriber
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    func setWatchers(_ count: Int) {
        let notify = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            let was = state.watchers > 0
            state.watchers = count
            guard was != (count > 0) else { return [] }
            return Array(state.subscribers.values)
        }
        for subscriber in notify { subscriber.yield() }
    }

    func finish() {
        let subscribers = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            state.finished = true
            defer { state.subscribers = [:] }
            return Array(state.subscribers.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }
}
