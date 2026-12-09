import Foundation
import Synchronization
import TrailRuntime

struct DaemonSessionObservationUpdate: Sendable, Hashable {
    let revision: UInt64
    let snapshots: [SessionSnapshot]
    let observedAtMonotonicNanoseconds: UInt64
}

struct DaemonSessionObservationSubscription: Sendable {
    let daemonBootID: String
    let initialSnapshots: [SessionSnapshot]
    let updates: AsyncStream<DaemonSessionObservationUpdate>
    private let closeOperation: @Sendable () async -> Void

    init(
        daemonBootID: String,
        initialSnapshots: [SessionSnapshot],
        updates: AsyncStream<DaemonSessionObservationUpdate>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.daemonBootID = daemonBootID
        self.initialSnapshots = initialSnapshots
        self.updates = updates
        closeOperation = close
    }

    func close() async {
        await closeOperation()
    }
}

/// Mirrors lifecycle records into bounded wakeups while preserving the configured lifecycle sink.
/// The records remain the Runtime authority; observers only use them as a cue to snapshot state.
final class DaemonSessionObservationSignalSink: RuntimeLifecycleEventSink, Sendable {
    private struct Listener: Sendable {
        let continuation: AsyncStream<UInt64>.Continuation
        let wants: @Sendable (RuntimeLifecycleTransition) -> Bool
    }

    private struct State: Sendable {
        var listeners: [UUID: Listener] = [:]
    }

    private let downstream: any RuntimeLifecycleEventSink
    private let state = Mutex(State())

    init(downstream: any RuntimeLifecycleEventSink) {
        self.downstream = downstream
    }

    func record(_ event: RuntimeLifecycleEvent) {
        downstream.record(event)
        let listeners = state.withLock { Array($0.listeners.values) }
        for listener in listeners where listener.wants(event.transition) {
            listener.continuation.yield(event.timestampMonotonicNanoseconds)
        }
    }

    /// One signal per lifecycle record the listener wants. The filter runs before the buffer, so
    /// a record it does not want can never displace one it does.
    func signals(
        where wants: @escaping @Sendable (RuntimeLifecycleTransition) -> Bool = { _ in true }
    ) -> AsyncStream<UInt64> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UInt64>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        state.withLock { $0.listeners[id] = Listener(continuation: continuation, wants: wants) }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.listeners.removeValue(forKey: id) }
        }
        return stream
    }
}

actor DaemonSessionObservationSource {
    private let daemonBootID: String
    private let runtime: RuntimeCoordinator
    private let signalSink: DaemonSessionObservationSignalSink

    init(
        daemonBootID: String,
        runtime: RuntimeCoordinator,
        signalSink: DaemonSessionObservationSignalSink
    ) {
        self.daemonBootID = daemonBootID
        self.runtime = runtime
        self.signalSink = signalSink
    }

    func open() async -> DaemonSessionObservationSubscription {
        let signals = signalSink.signals()
        let initial = await runtime.sessionSnapshots()
        let (updates, continuation) = AsyncStream<DaemonSessionObservationUpdate>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let task = Task {
            var previous = initial
            var revision: UInt64 = 1
            for await observedAt in signals {
                try Task.checkCancellation()
                let snapshots = await runtime.sessionSnapshots()
                guard snapshots != previous else { continue }
                previous = snapshots
                revision &+= 1
                if revision == 0 { revision = 1 }
                if case .terminated = continuation.yield(.init(
                    revision: revision,
                    snapshots: snapshots,
                    observedAtMonotonicNanoseconds: observedAt
                )) {
                    break
                }
            }
            continuation.finish()
        }
        return DaemonSessionObservationSubscription(
            daemonBootID: daemonBootID,
            initialSnapshots: initial,
            updates: updates,
            close: {
                task.cancel()
                _ = await task.result
            }
        )
    }
}
