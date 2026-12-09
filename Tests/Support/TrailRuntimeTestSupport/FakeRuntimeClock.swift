import Synchronization
import TrailRuntime

public final class FakeRuntimeClock: RuntimeClock, Sendable {
    private struct Waiter {
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var now: UInt64
        var nextWaiter: UInt64 = 0
        var waiters: [UInt64: Waiter] = [:]
        var nextObserver: UInt64 = 0
        var observers: [UInt64: Observer] = [:]

        func satisfies(_ condition: ObserverCondition) -> Bool {
            switch condition {
            case let .sleepCount(count):
                waiters.count >= count
            case let .sleepUntil(deadline):
                waiters.values.contains { $0.deadline == deadline }
            }
        }

        /// Removes and returns the observers the registered sleeps now satisfy.
        mutating func takeSatisfiedObservers() -> [CheckedContinuation<Void, Never>] {
            let ids = observers.filter { satisfies($0.value.condition) }.map(\.key)
            return ids.compactMap { observers.removeValue(forKey: $0)?.continuation }
        }
    }

    private enum ObserverCondition {
        case sleepCount(Int)
        case sleepUntil(UInt64)
    }

    private struct Observer {
        let condition: ObserverCondition
        let continuation: CheckedContinuation<Void, Never>
    }

    private let state: Mutex<State>

    public init(now: UInt64 = 0) {
        self.state = Mutex(State(now: now))
    }

    public func now() -> UInt64 {
        state.withLock { $0.now }
    }

    public func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        let waiterID = state.withLock { state in
            state.nextWaiter &+= 1
            return state.nextWaiter
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                    if Task.isCancelled || deadline <= state.now {
                        return (true, [])
                    }
                    state.waiters[waiterID] = Waiter(
                        deadline: deadline,
                        continuation: continuation
                    )
                    return (false, state.takeSatisfiedObservers())
                }
                for observer in result.1 {
                    observer.resume()
                }
                if result.0 {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            let waiter = self.state.withLock { $0.waiters.removeValue(forKey: waiterID) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    public func advance(by nanoseconds: UInt64) {
        let target = state.withLock { state -> UInt64 in
            let (result, overflow) = state.now.addingReportingOverflow(nanoseconds)
            return overflow ? UInt64.max : result
        }
        advance(to: target)
    }

    public func advance(to target: UInt64) {
        let ready = state.withLock { state -> [Waiter] in
            state.now = max(state.now, target)
            let ids = state.waiters
                .filter { $0.value.deadline <= state.now }
                .map(\.key)
            return ids.compactMap { state.waiters.removeValue(forKey: $0) }
        }
        for waiter in ready {
            waiter.continuation.resume()
        }
    }

    public var pendingSleeps: Int {
        state.withLock { $0.waiters.count }
    }

    public func waitForPendingSleeps(_ count: Int) async {
        await waitFor(.sleepCount(count))
    }

    /// Waits until some task sleeps until exactly `deadline`, which a test that knows the instants
    /// a polling loop wakes at uses to step it, rather than a sleep count that any other sleeper
    /// parked on the clock (a timeout guard) also satisfies. A guard parked at the same instant
    /// still matches. `deadline` must be after `now()`: a sleep until a past instant returns
    /// without parking, so waiting for one would never end.
    public func waitForSleep(untilMonotonicNanoseconds deadline: UInt64) async {
        precondition(deadline > now(), "No sleep parks until an instant the clock already reached.")
        await waitFor(.sleepUntil(deadline))
    }

    /// Waits for a sleep until exactly `deadline`, then moves time there and wakes it.
    public func advance(toSleepUntil deadline: UInt64) async {
        await waitForSleep(untilMonotonicNanoseconds: deadline)
        advance(to: deadline)
    }

    /// Cancelling the waiting task ends the wait, so a test time limit can stop a step that
    /// never comes.
    private func waitFor(_ condition: ObserverCondition) async {
        let observerID = state.withLock { state in
            state.nextObserver &+= 1
            return state.nextObserver
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeImmediately = state.withLock { state -> Bool in
                    guard !Task.isCancelled, !state.satisfies(condition) else { return true }
                    state.observers[observerID] = Observer(
                        condition: condition,
                        continuation: continuation
                    )
                    return false
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            let observer = self.state.withLock { $0.observers.removeValue(forKey: observerID) }
            observer?.continuation.resume()
        }
    }
}
