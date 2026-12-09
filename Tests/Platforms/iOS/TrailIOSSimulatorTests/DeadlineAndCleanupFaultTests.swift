import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct DeadlineAndCleanupFaultTests {
    @Test("Deadline returns while an operation ignores cancellation and cleans its late value")
    func deadlineDisposesLateValue() async throws {
        let operationGate = ManualGate<Int>()
        let deadlineGate = ManualGate<Void>()
        let lateValueGate = ManualGate<LateValue>()

        let operation = Task {
            try await withTrailTimeout(
                nanoseconds: 1,
                operation: "ignores-cancellation",
                onLateValue: { value in
                    await lateValueGate.release(value)
                },
                deadlineSleep: { _ in
                    await deadlineGate.wait()
                }
            ) {
                let value = await operationGate.wait()
                return LateValue(value: value, operationWasCancelled: Task.isCancelled)
            }
        }

        await operationGate.waitUntilEntered()
        await deadlineGate.waitUntilEntered()
        await deadlineGate.release(())

        do {
            _ = try await operation.value
            Issue.record("Expected the manually expired deadline to fail")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
            #expect(error.details.contains(.init(key: "operation", value: "ignores-cancellation")))
        }

        await operationGate.release(42)
        let lateValue = await lateValueGate.wait()
        #expect(lateValue == LateValue(value: 42, operationWasCancelled: true))
    }

    @Test("Setup failure preserves primary diagnostics and merges partial cleanup once")
    func mergesPartialCleanupReport() {
        let original = SessionSetupFailure(
            error: TrailError(
                code: .runnerUnavailable,
                message: "Session setup failed.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: "ios-simulator:SIM-A"),
                    .init(key: "cleanupFailures", value: "listener:timeout"),
                ],
                causes: [.runnerUnavailable, .timeout]
            ),
            resourceAbsenceProven: true
        )
        let cleanup = SessionTeardownReport(
            resourceAbsenceProven: false,
            failures: [
                CleanupFailure(
                    resource: "listener",
                    code: .timeout,
                    message: "Listener cleanup timed out."
                ),
                CleanupFailure(
                    resource: "runner-session-workspace",
                    code: .internal,
                    message: "Workspace cleanup failed."
                ),
            ]
        )

        let mergedOnce = mergingCleanupReport(cleanup, into: original)
        let mergedTwice = mergingCleanupReport(cleanup, into: mergedOnce)

        #expect(!mergedTwice.resourceAbsenceProven)
        #expect(mergedTwice.error.code == original.error.code)
        #expect(mergedTwice.error.message == original.error.message)
        #expect(mergedTwice.error.retryable == original.error.retryable)
        #expect(
            mergedTwice.error.details == [
                .init(key: "deviceId", value: "ios-simulator:SIM-A"),
                .init(
                    key: "cleanupFailures",
                    value: "listener:timeout,runner-session-workspace:internal"
                ),
            ]
        )
        #expect(mergedTwice.error.causes == [.runnerUnavailable, .timeout, .internal])
    }
}

private struct LateValue: Sendable, Equatable {
    let value: Int
    let operationWasCancelled: Bool
}

private actor ManualGate<Value: Sendable> {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var value: Value?
    private var valueWaiter: CheckedContinuation<Value, Never>?

    func wait() async -> Value {
        if !entered {
            entered = true
            let waiters = enteredWaiters
            enteredWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        if let value { return value }
        return await withCheckedContinuation { continuation in
            precondition(valueWaiter == nil, "A manual gate supports one value waiter")
            valueWaiter = continuation
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release(_ value: Value) {
        precondition(!released, "A manual gate is released once")
        released = true
        self.value = value
        guard let valueWaiter else { return }
        self.valueWaiter = nil
        valueWaiter.resume(returning: value)
    }
}
