import TrailLogging

/// Runs one stage of daemon shutdown under a deadline.
///
/// A stage awaits closes the daemon does not fully control (stream and hold teardown, capture
/// controllers, the Runtime). One that never resumes must not keep an accepted shutdown, and
/// so the process, alive: past the deadline the stage is abandoned, logged with its name, and
/// shutdown moves on. Unstructured tasks are deliberate, as in `withRuntimeDeadline`: a task
/// group could not leave its scope before a child that ignores cancellation finishes.
enum DaemonShutdownStage {
    static func run<Value: Sendable>(
        _ stage: String,
        timeout: Duration,
        logger: TrailLogger,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        let started = ContinuousClock.now
        let (outcomes, continuation) = AsyncStream.makeStream(
            of: Value?.self,
            bufferingPolicy: .bufferingOldest(1)
        )
        let operationTask = Task {
            continuation.yield(await operation())
        }
        let deadlineTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            continuation.yield(nil)
        }

        var iterator = outcomes.makeAsyncIterator()
        let outcome = await iterator.next() ?? nil
        operationTask.cancel()
        deadlineTask.cancel()
        continuation.finish()

        let elapsed = ContinuousClock.now - started
        if outcome == nil {
            logger.error(
                "Daemon shutdown stage exceeded its deadline; continuing without it",
                [
                    "stage": .private(stage),
                    "timeout": .public(timeout),
                ]
            )
        } else {
            logger.debug(
                "Daemon shutdown stage finished",
                ["stage": .private(stage), "elapsed": .public(elapsed)]
            )
        }
        return outcome
    }
}
