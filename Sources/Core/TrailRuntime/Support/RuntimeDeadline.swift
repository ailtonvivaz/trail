enum RuntimeDeadlineOutcome<Value: Sendable>: Sendable {
    case completed(Value)
    case timedOut
}

func runtimeDeadline(
    after nanoseconds: UInt64,
    clock: any RuntimeClock
) -> UInt64 {
    let (deadline, overflow) = clock.now().addingReportingOverflow(nanoseconds)
    return overflow ? UInt64.max : deadline
}

func withRuntimeDeadline<Value: Sendable>(
    until deadline: UInt64,
    clock: any RuntimeClock,
    operation: @Sendable @escaping () async -> Value
) async -> RuntimeDeadlineOutcome<Value> {
    guard deadline > clock.now() else {
        return .timedOut
    }

    // A structured task-group race cannot leave its scope until every child finishes. These
    // unstructured tasks are deliberate: a provider that ignores cancellation must not hold the
    // Runtime shutdown open forever. The finished stream makes every late result a no-op.
    let (events, continuation) = AsyncStream.makeStream(
        of: RuntimeDeadlineOutcome<Value>.self,
        bufferingPolicy: .bufferingOldest(1)
    )
    let operationTask = Task {
        let value = await operation()
        guard clock.now() < deadline else {
            continuation.yield(.timedOut)
            return
        }
        continuation.yield(.completed(value))
    }
    let deadlineTask = Task {
        do {
            try await clock.sleep(untilMonotonicNanoseconds: deadline)
        } catch is CancellationError {
            return
        } catch {
            continuation.yield(.timedOut)
            return
        }
        guard !Task.isCancelled else { return }
        continuation.yield(.timedOut)
    }

    var iterator = events.makeAsyncIterator()
    let outcome = await iterator.next() ?? .timedOut
    operationTask.cancel()
    deadlineTask.cancel()
    continuation.finish()
    return outcome
}
