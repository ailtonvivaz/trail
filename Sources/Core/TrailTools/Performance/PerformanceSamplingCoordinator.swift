import TrailRuntime

/// The exact Session target that owns one finite performance sample.
///
/// The provider instances are namespace-wide values, so device identity alone is not a safe
/// serialization boundary. Including the Session generation and boot identity prevents a sample
/// queued for a retired runtime from sharing state with its replacement.
package struct PerformanceSamplingScope: Hashable, Sendable {
    package enum Target: Hashable, Sendable {
        case explicitProcess(Int)
        case application(String)
        case foreground
    }

    package let deviceID: DeviceID
    package let sessionID: String
    package let generation: UInt64
    package let bootIdentity: String
    package let target: Target

    package init(context: ToolSessionContext, request: PerformanceSampleRequest) {
        deviceID = context.deviceID
        sessionID = context.sessionID
        generation = context.generation
        bootIdentity = context.access.bootIdentity
        target = if let processID = request.processID {
            .explicitProcess(processID)
        } else if let applicationID = request.applicationID {
            .application(applicationID)
        } else {
            .foreground
        }
    }

    package init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        bootIdentity: String,
        target: Target
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.bootIdentity = bootIdentity
        self.target = target
    }
}

/// Serializes the bounded native delta window for one exact Session target.
///
/// CPU and byte-rate observations are computed from two native counter reads. Overlapping reads
/// for the same process can interleave and produce a delta that belongs to neither request. This
/// actor queues only identical Session targets; different devices, generations and processes stay
/// independent. Waiting cancellation removes the waiter, while active cancellation remains owned
/// by the structured caller task and reaches the provider operation directly.
package actor PerformanceSamplingCoordinator {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct ScopeState {
        var waiters: [Waiter] = []
    }

    private var states: [PerformanceSamplingScope: ScopeState] = [:]
    private var nextWaiterID: UInt64 = 0

    package init() {}

    package func sample<Value: Sendable>(
        in scope: PerformanceSamplingScope,
        operation: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await acquire(scope)
        defer { release(scope) }

        try Task.checkCancellation()
        let value = try await operation()
        try Task.checkCancellation()
        return value
    }

    private func acquire(_ scope: PerformanceSamplingScope) async throws {
        try Task.checkCancellation()
        guard states[scope] != nil else {
            states[scope] = ScopeState()
            return
        }

        nextWaiterID &+= 1
        let waiterID = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                states[scope, default: ScopeState()].waiters.append(
                    Waiter(id: waiterID, continuation: continuation)
                )
            }
        } onCancel: {
            // Cancellation handlers are synchronous. This narrow Task only hops back to the
            // coordinator actor to remove a queued continuation; it does not own native work.
            Task { await self.cancelWaiter(waiterID, in: scope) }
        }
    }

    private func release(_ scope: PerformanceSamplingScope) {
        guard var state = states[scope] else { return }
        guard !state.waiters.isEmpty else {
            states.removeValue(forKey: scope)
            return
        }

        let next = state.waiters.removeFirst()
        states[scope] = state
        next.continuation.resume()
    }

    private func cancelWaiter(_ waiterID: UInt64, in scope: PerformanceSamplingScope) {
        guard var state = states[scope],
              let index = state.waiters.firstIndex(where: { $0.id == waiterID })
        else {
            // The waiter may already own the active permit. Its resumed caller observes task
            // cancellation before entering native work and releases that permit in `defer`.
            return
        }

        let waiter = state.waiters.remove(at: index)
        states[scope] = state
        waiter.continuation.resume(throwing: CancellationError())
    }
}
