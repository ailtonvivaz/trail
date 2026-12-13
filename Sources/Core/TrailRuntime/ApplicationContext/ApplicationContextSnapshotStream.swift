import Foundation
import Synchronization

/// A session-scoped, read-only view of application-context changes.
///
/// Every subscriber receives the current snapshot immediately. Slow subscribers retain only the
/// newest unread snapshot, so observation cannot apply backpressure to the device runtime.
public typealias ApplicationContextSnapshotStream = AsyncStream<ApplicationContextSnapshot>

final class ApplicationContextSnapshotHub: Sendable {
    private struct Subscriber: Sendable {
        let key: ApplicationSelectionKey
        let continuation: ApplicationContextSnapshotStream.Continuation
    }

    private struct State: Sendable {
        var continuations: [UUID: Subscriber] = [:]
        var isFinished = false
    }

    private let state = Mutex(State())
    /// Watched while at least one subscriber holds a stream.
    let demand = ApplicationContextDemand()

    func subscribe(initial: ApplicationContextSnapshot, key: ApplicationSelectionKey = .shared) -> ApplicationContextSnapshotStream {
        let pair = ApplicationContextSnapshotStream.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let subscriptionID = UUID()
        pair.continuation.onTermination = { [weak self] _ in
            self?.remove(subscriptionID)
        }

        let isFinished = state.withLock { state in
            guard !state.isFinished else { return true }
            state.continuations[subscriptionID] = Subscriber(key: key, continuation: pair.continuation)
            return false
        }
        demand.setWatchers(subscriberCount)

        pair.continuation.yield(initial)
        if isFinished {
            pair.continuation.finish()
        }
        return pair.stream
    }

    func publish(_ snapshot: (ApplicationSelectionKey) -> ApplicationContextSnapshot) {
        let continuations: [Subscriber] =
            state.withLock { state in
                guard !state.isFinished else { return [] }
                return Array(state.continuations.values)
            }
        for subscriber in continuations {
            subscriber.continuation.yield(snapshot(subscriber.key))
        }
    }

    func finish(with snapshot: (ApplicationSelectionKey) -> ApplicationContextSnapshot) {
        let continuations: [Subscriber] =
            state.withLock { state in
                guard !state.isFinished else { return [] }
                state.isFinished = true
                let continuations = Array(state.continuations.values)
                state.continuations.removeAll(keepingCapacity: false)
                return continuations
            }
        demand.setWatchers(0)
        demand.finish()
        for subscriber in continuations {
            subscriber.continuation.yield(snapshot(subscriber.key))
            subscriber.continuation.finish()
        }
    }

    var subscriberCount: Int {
        state.withLock { $0.continuations.count }
    }

    private func remove(_ subscriptionID: UUID) {
        state.withLock { state in
            _ = state.continuations.removeValue(forKey: subscriptionID)
        }
        demand.setWatchers(subscriberCount)
    }
}
