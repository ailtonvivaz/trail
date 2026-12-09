import Synchronization
import Testing
import TrailLogging
@testable import TrailDaemon

@Suite("Daemon shutdown stage", .timeLimit(.minutes(1)))
struct DaemonShutdownStageTests {
    @Test("A stage that finishes returns its value")
    func finishedStage() async {
        let value = await DaemonShutdownStage.run(
            "finishes",
            timeout: .seconds(30),
            logger: TrailLogger(.daemon, "tests")
        ) { 7 }
        #expect(value == 7)
    }

    @Test("A stage that never resumes, even when cancelled, is abandoned at its deadline")
    func stuckStageIsAbandoned() async {
        let stuck = StuckClose()
        let value: Int? = await DaemonShutdownStage.run(
            "stuck",
            timeout: .milliseconds(100),
            logger: TrailLogger(.daemon, "tests")
        ) {
            await stuck.close()
            return 1
        }
        #expect(value == nil)
        stuck.release()
    }

    @Test("Waiting for an accepted shutdown returns once it has finished")
    func waitsForFinishedShutdown() async throws {
        let application = DaemonApplication(
            runtimeService: try DaemonRuntimeService(
                daemonBootID: "daemon-shutdown-stage-test",
                adapters: []
            ),
            shutdownStageTimeout: .milliseconds(100)
        )
        _ = await (await application.beginShutdown()).value
        await application.waitUntilShutdownFinished()
    }
}

/// A teardown await that ignores cancellation until the test releases it.
private final class StuckClose: Sendable {
    private let waiter = Mutex<CheckedContinuation<Void, Never>?>(nil)

    func close() async {
        await withCheckedContinuation { continuation in
            waiter.withLock { $0 = continuation }
        }
    }

    func release() {
        waiter.withLock { $0?.resume(); $0 = nil }
    }
}
