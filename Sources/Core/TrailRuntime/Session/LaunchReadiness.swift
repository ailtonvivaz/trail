/// When an application a launch, activation or reset brought up can be used: in front for the
/// application context, and in front for the next screen read too.
enum LaunchReadiness {
    static let readPollNanoseconds: UInt64 = 100_000_000
    /// How long an app the context no longer shows in front has to come back, within the wait's deadline.
    static let returnToFrontNanoseconds: UInt64 = 1_500_000_000

    /// Waits until `applicationID` is observed in front and, on a platform that reads whatever is in
    /// front (`PerceptionScope.foregroundSurface`), until a read answers for it. The two come from
    /// different sources there: the iOS Simulator logs an app as foreground while its process is still
    /// pending, and for up to a few seconds more the accessibility tree is still SpringBoard's, so a
    /// read right after the launch is refused `application_not_foreground`.
    ///
    /// Both waits share `timeoutNanoseconds`. Running out of it is not a failure of the launch, and
    /// neither is an app that left the front meanwhile (it crashed): the wait ends and the next read
    /// says what it finds.
    static func wait(
        for applicationID: String,
        connection: any DeviceSessionConnection,
        applicationContext: SessionApplicationContext,
        timeoutNanoseconds: UInt64,
        clock: any RuntimeClock
    ) async throws {
        let (end, overflow) = clock.now().addingReportingOverflow(timeoutNanoseconds)
        let deadline = overflow ? UInt64.max : end
        guard try await applicationContext.awaitForeground(applicationID, timeoutNanoseconds: timeoutNanoseconds),
              let output = connection as? any PerceptionOutputConnection,
              output.perceptionScope == .foregroundSurface
        else { return }

        let request = try PerceptionRequest(applicationID: applicationID)
        while clock.now() < deadline {
            // Bounded: a read of a busy device can outlast the whole wait.
            let read = await withRuntimeDeadline(until: deadline, clock: clock) {
                await Self.read(request, from: output)
            }
            try Task.checkCancellation()
            guard case .completed(.notYet) = read else { return }

            switch await applicationContext.snapshot().surface {
            case .application(applicationID), .systemUI, .unknown:
                break
            case .application, .home:
                // Gone from the front, or the context still trails the relaunch that ended the
                // previous process: a fresh read tells which.
                let now = clock.now()
                let remaining = deadline > now ? deadline - now : 0
                guard await applicationContext.confirmForeground(
                    applicationID,
                    timeoutNanoseconds: min(returnToFrontNanoseconds, remaining)
                ) else {
                    RuntimeLog.debug(
                        category: "application-context",
                        "Launched application left the front before it could be read; applicationId=\(applicationID, privacy: .hash)"
                    )
                    return
                }
            }
            let (next, nextOverflow) = clock.now().addingReportingOverflow(readPollNanoseconds)
            try await clock.sleep(untilMonotonicNanoseconds: min(nextOverflow ? UInt64.max : next, deadline))
        }
    }

    private enum ReadOutcome: Sendable {
        case answered
        case notYet
        /// A failure waiting does not cure; the next read reports it to whoever asks for it.
        case unavailable
    }

    private static func read(
        _ request: PerceptionRequest,
        from output: any PerceptionOutputConnection
    ) async -> ReadOutcome {
        do {
            _ = try await output.capturePerception(request)
            return .answered
        } catch {
            let transient = (error as? TrailError)?.isTransientReadFailure == true
            RuntimeLog.debug(
                category: "application-context",
                "Launched application not readable yet; applicationId=\(request.applicationID, privacy: .hash) retries=\(transient, privacy: .public) error=\(error: error)"
            )
            return transient ? .notYet : .unavailable
        }
    }
}
