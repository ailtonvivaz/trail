import TrailRuntime

/// Serial admission lane for Android observations consumed by TrailRuntime synchronization.
///
/// The Runtime remains the sole owner of freshness, polling, change and settle semantics. This
/// gate only enforces the platform boundary required by the runtime contract: a generation performs at most one
/// observation capture at a time, queued captures are bounded and teardown can atomically fence
/// every capture that has not started yet. The generic operation supports both Runner perception
/// captures and the visual observation source supplied by the Android stream implementation.
package actor AndroidSynchronizationObservationGate {
    struct Snapshot: Sendable, Hashable {
        let observationInFlight: Bool
        let queuedObservationCount: Int
        let isInvalidated: Bool
    }

    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let maximumQueuedObservations: Int
    private var observationInFlight = false
    private var terminalError: TrailError?
    private var nextWaiterID: UInt64 = 0
    private var waiters: [Waiter] = []

    package init(maximumQueuedObservations: Int = 32) {
        precondition(
            maximumQueuedObservations > 0,
            "Android synchronization observation queue capacity must be positive."
        )
        self.maximumQueuedObservations = maximumQueuedObservations
    }

    /// Runs one observation while holding the generation's single observation permit.
    ///
    /// Cancellation while queued removes the waiter. Cancellation after admission does not release
    /// the permit early: the operation must actually return before another capture can start, even
    /// when a platform implementation is slow to observe task cancellation.
    package func withObservation<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        let value = try await operation()
        try Task.checkCancellation()
        return value
    }

    /// Fences teardown. The active capture retains its permit until it returns; all queued and new
    /// captures fail immediately and can never reach the Runner or visual source.
    package func close() {
        invalidate(with: TrailError(
            code: .cancelled,
            message: "Android synchronization observations are closed.",
            details: [.init(key: "reason", value: "android_synchronization_closed")]
        ))
    }

    /// Fences the generation with the structural error selected by its owner.
    ///
    /// The first terminal error wins so a later teardown cannot disguise the failure that retired
    /// the generation.
    func invalidate(with error: TrailError) {
        guard terminalError == nil else { return }
        terminalError = error
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending {
            waiter.continuation.resume(throwing: error)
        }
    }

    /// Lightweight state for Session diagnostics and deterministic conformance tests. It exposes no
    /// device or app content.
    func snapshot() -> Snapshot {
        Snapshot(
            observationInFlight: observationInFlight,
            queuedObservationCount: waiters.count,
            isInvalidated: terminalError != nil
        )
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        guard observationInFlight else {
            observationInFlight = true
            return
        }
        guard waiters.count < maximumQueuedObservations else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The Android synchronization observation queue is full.",
                retryable: true,
                details: [
                    .init(key: "reason", value: "android_synchronization_queue_full"),
                    .init(
                        key: "maximumQueuedObservations",
                        value: String(maximumQueuedObservations)
                    ),
                ]
            )
        }
        guard nextWaiterID < UInt64.max else {
            throw TrailError(
                code: .internal,
                message: "The Android synchronization observation sequence is exhausted."
            )
        }

        nextWaiterID += 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func install(_ waiter: Waiter) {
        if let terminalError {
            waiter.continuation.resume(throwing: terminalError)
            return
        }
        guard !Task.isCancelled else {
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        waiters.append(waiter)
    }

    private func cancel(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        guard terminalError == nil else {
            observationInFlight = false
            return
        }
        guard !waiters.isEmpty else {
            observationInFlight = false
            return
        }
        waiters.removeFirst().continuation.resume()
    }
}

/// A visual observation whose samples are taken inside the Session's synchronization gate, so a
/// visual read and a Perception read of the same Session never interleave.
package final class AndroidSynchronizationVisualSubscription:
    PlatformVisualObservationSubscription,
    Sendable
{
    private let upstream: any PlatformVisualObservationSubscription
    private let gate: AndroidSynchronizationObservationGate

    package init(
        upstream: any PlatformVisualObservationSubscription,
        gate: AndroidSynchronizationObservationGate,
    ) {
        self.upstream = upstream
        self.gate = gate
    }

    package func latest() async throws -> PlatformVisualSample {
        let upstream = upstream
        return try await gate.withObservation {
            try await upstream.latest()
        }
    }

    package func cancel() {
        upstream.cancel()
    }
}
