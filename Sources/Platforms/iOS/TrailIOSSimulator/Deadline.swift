import TrailRuntime

typealias TrailDeadlineSleep = @Sendable (UInt64) async throws -> Void

func sleepForTrailDeadline(_ nanoseconds: UInt64) async throws {
    let duration = min(nanoseconds, UInt64(Int64.max))
    try await Task.sleep(nanoseconds: duration)
}

/// Bounds an async operation even when that operation does not cooperate with cancellation.
///
/// A structured task-group race cannot return until every child has terminated. The two tasks
/// below are deliberately unstructured and coordinated by `TrailDeadlineRace`, so a deadline or
/// caller cancellation can resume immediately. If the operation later produces a value after it
/// lost the race, `onLateValue` owns disposing that value before the task terminates.
func withTrailTimeout<Value: Sendable>(
    nanoseconds: UInt64,
    operation: String,
    details: [TrailErrorDetail] = [],
    onLateValue: (@Sendable (Value) async -> Void)? = nil,
    deadlineSleep: @escaping TrailDeadlineSleep = sleepForTrailDeadline,
    body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let race = TrailDeadlineRace<Value>()
    let timeoutError = TrailError(
        code: .timeout,
        message: "The operation exceeded its deadline.",
        retryable: true,
        details: [.init(key: "operation", value: operation)] + details
    )

    let operationTask = Task<Void, Never> {
        let result: Result<Value, any Error>
        do {
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }

        let arrivedLate = await race.completeFromOperation(result)
        guard arrivedLate else { return }

        switch result {
        case let .success(value):
            if let onLateValue {
                await onLateValue(value)
            } else {
                IOSSimulatorLog.runtime.debug(
                    "Discarded a late result after deadline/cancellation; operation=\(operation, privacy: .private)"
                )
            }
        case let .failure(error):
            IOSSimulatorLog.runtime.debug(
                "Discarded a late failure after deadline/cancellation; operation=\(operation, privacy: .private), type=\(error: error), cause=\(error: error)"
            )
        }
    }

    let deadlineTask = Task<Void, Never> {
        do {
            try await deadlineSleep(nanoseconds)
        } catch is CancellationError {
            return
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Deadline clock failed; treating it as an expired deadline; operation=\(operation, privacy: .private), type=\(error: error), cause=\(error: error)"
            )
        }
        guard !Task.isCancelled else { return }
        await race.completeFromDeadline(timeoutError)
    }

    await race.install(operationTask: operationTask, deadlineTask: deadlineTask)

    let result = await withTaskCancellationHandler {
        await race.waitForResult()
    } onCancel: {
        operationTask.cancel()
        deadlineTask.cancel()
        Task { await race.completeFromCancellation() }
    }

    operationTask.cancel()
    deadlineTask.cancel()

    if Task.isCancelled {
        if case let .success(value) = result, let onLateValue {
            await onLateValue(value)
        }
        throw CancellationError()
    }
    return try result.get()
}

private actor TrailDeadlineRace<Value: Sendable> {
    private enum Winner: Sendable {
        case operation
        case deadline
        case cancellation
    }

    private var winner: Winner?
    private var result: Result<Value, any Error>?
    private var waiter: CheckedContinuation<Result<Value, any Error>, Never>?
    private var operationTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?

    func install(
        operationTask: Task<Void, Never>,
        deadlineTask: Task<Void, Never>
    ) {
        guard let winner else {
            self.operationTask = operationTask
            self.deadlineTask = deadlineTask
            return
        }

        switch winner {
        case .operation:
            deadlineTask.cancel()
        case .deadline:
            operationTask.cancel()
        case .cancellation:
            operationTask.cancel()
            deadlineTask.cancel()
        }
    }

    /// Returns `true` when another terminal won and the caller must dispose a late value.
    func completeFromOperation(_ result: Result<Value, any Error>) -> Bool {
        guard winner == nil else { return true }
        settle(result, winner: .operation)
        deadlineTask?.cancel()
        operationTask = nil
        deadlineTask = nil
        return false
    }

    func completeFromDeadline(_ error: TrailError) {
        guard winner == nil else { return }
        settle(.failure(error), winner: .deadline)
        operationTask?.cancel()
        operationTask = nil
        deadlineTask = nil
    }

    func completeFromCancellation() {
        guard winner == nil else { return }
        settle(.failure(CancellationError()), winner: .cancellation)
        operationTask?.cancel()
        deadlineTask?.cancel()
        operationTask = nil
        deadlineTask = nil
    }

    func waitForResult() async -> Result<Value, any Error> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            if let result {
                continuation.resume(returning: result)
            } else {
                precondition(waiter == nil, "A deadline race has exactly one waiter")
                waiter = continuation
            }
        }
    }

    private func settle(
        _ result: Result<Value, any Error>,
        winner: Winner
    ) {
        self.winner = winner
        self.result = result
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: result)
    }
}
