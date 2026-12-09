import Foundation
import TrailRuntime

package protocol AndroidRunnerSessionOpening: Sendable {
    func open(
        adbPath: String,
        executor: any AndroidCommandExecuting,
        serial: String,
        guestPort: UInt16,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
        policy: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection
}

package struct AndroidRunnerSessionOpener: AndroidRunnerSessionOpening {
    private let clock: any RuntimeClock

    package init(clock: any RuntimeClock = ContinuousRuntimeClock()) {
        self.clock = clock
    }

    package func open(
        adbPath: String,
        executor: any AndroidCommandExecuting,
        serial: String,
        guestPort: UInt16,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
        policy: RuntimePolicy
    ) async throws -> any AndroidRunnerSessionCapabilityConnection {
        let deadline = addingClamped(
            policy.runnerStartDeadlineNanoseconds,
            to: clock.now()
        )
        var lastError: (any Error)?

        while clock.now() < deadline {
            try Task.checkCancellation()
            let remaining = deadline - clock.now()
            let attemptTimeout = min(policy.connectionDeadlineNanoseconds, remaining)
            do {
                let transport = try await AndroidRunnerTransport.open(
                    serial: serial,
                    guestPort: Int(guestPort),
                    forwardController: AndroidRunnerADBForwardController(
                        adbPath: adbPath,
                        executor: executor
                    ),
                    timeoutNanoseconds: attemptTimeout
                )
                return try await AndroidRunnerConnection.open(
                    transport: transport,
                    expectation: expectation,
                    secret: secret,
                    responseTimeoutNanoseconds: policy.pingDeadlineNanoseconds
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as SessionSetupFailure {
                if failure.resourceAbsenceProven,
                   (failure.error.code == .hostTransportUnavailable
                        || failure.error.code == .runnerUnavailable
                        || failure.error.code == .timeout)
                {
                    lastError = failure.error
                } else {
                    // A connected Runner that rejects authentication or identity is definitive.
                    // A retry would target the same incompatible generation and obscure the cause.
                    throw failure
                }
            } catch {
                // Retried every 50 ms until the deadline: the outcome is logged by the caller,
                // which gets the last of these when the Runner never answers.
                lastError = error
            }
            let now = clock.now()
            guard now < deadline else { break }
            try await clock.sleep(
                untilMonotonicNanoseconds: min(
                    deadline,
                    addingClamped(50_000_000, to: now)
                )
            )
        }

        if let trailError = lastError as? TrailError {
            throw trailError
        }
        if let transportError = lastError as? AndroidRunnerTransportError {
            throw transportError.trailError
        }
        throw TrailError(
            code: .runnerUnavailable,
            message: "The Android Runner did not open its authenticated channel before the deadline.",
            retryable: true,
            details: [.init(key: "serial", value: serial)]
        )
    }

    private func addingClamped(_ value: UInt64, to base: UInt64) -> UInt64 {
        let (result, overflow) = base.addingReportingOverflow(value)
        return overflow ? UInt64.max : result
    }
}
