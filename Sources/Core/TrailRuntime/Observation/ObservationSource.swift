import Foundation
import Synchronization

/// How a topic of the observation channel behaves: `state` carries the current value (a new
/// subscriber gets it at once, a slow one only ever sees the newest), `flow` carries events in
/// order with a numbered position (a slow subscriber is told how many it lost).
public enum ObservationTopicClass: String, Sendable, Codable {
    case state
    case flow
}

/// The only place a state poll is allowed: one loop per shared observation, alive only while consumed.
///
/// The stream is pulled, not pushed: nothing reads or sleeps until the consumer asks for the next
/// element, so a stream nobody iterates costs nothing and a cancelled consumer stops the loop at
/// its next suspension.
public struct PollingObservationSource<Value: Sendable & Equatable>: Sendable {
    private let interval: Duration
    private let read: @Sendable () async throws -> Value

    public init(interval: Duration, read: @escaping @Sendable () async throws -> Value) {
        self.interval = interval
        self.read = read
    }

    /// First element is the current value; later elements only when the value changed.
    /// The loop ends when the consuming task is cancelled or the stream is dropped.
    public func values() -> AsyncThrowingStream<Value, any Error> {
        let interval = self.interval
        let read = self.read
        let progress = PollingObservationProgress<Value>()
        return AsyncThrowingStream(unfolding: {
            while true {
                if progress.hasEmitted {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        RuntimeLog.debug(
                            category: "observation",
                            "Polling observation stopped: its consumer was cancelled (\(error: error))"
                        )
                        return nil
                    }
                } else {
                    RuntimeLog.debug(
                        category: "observation",
                        "Polling observation started, every \(interval, privacy: .public)"
                    )
                }
                guard !Task.isCancelled else { return nil }
                let value = try await read()
                if progress.record(value) { return value }
            }
        })
    }
}

/// The last value a polling stream emitted. The stream's producer is called once per pulled
/// element, never concurrently, but it is a `@Sendable` closure, so its memory lives behind a lock.
private final class PollingObservationProgress<Value: Sendable & Equatable>: Sendable {
    private let last = Mutex<Value?>(nil)

    var hasEmitted: Bool {
        last.withLock { $0 != nil }
    }

    /// Keeps `value` and answers whether it differs from the one emitted before.
    func record(_ value: Value) -> Bool {
        last.withLock { last in
            guard last != value else { return false }
            last = value
            return true
        }
    }
}
