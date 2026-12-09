#if !os(Windows)
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon shutdown response barrier")
struct DaemonShutdownResponseBarrierTests {
    @Test("listener teardown waits for the accepted response and emits once")
    func waitsForResponseCompletion() async {
        let recorder = ShutdownAnnouncementRecorder()
        let barrier = DaemonShutdownResponseBarrier { task in
            await recorder.record(task)
        }
        let shutdownTask = Task {
            DaemonShutdownResult(
                daemonBootID: "boot-response-barrier",
                runtimeReport: RuntimeShutdownReport(cleanupFailures: [])
            )
        }

        await barrier.register(shutdownTask)
        #expect(await recorder.count == 0)

        await barrier.responseDidFinish()
        await barrier.responseDidFinish()

        #expect(await recorder.count == 1)
        #expect(await recorder.bootIDs == ["boot-response-barrier"])
    }
}

private actor ShutdownAnnouncementRecorder {
    private(set) var bootIDs: [String] = []
    var count: Int { bootIDs.count }

    func record(_ task: Task<DaemonShutdownResult, Never>) async {
        bootIDs.append((await task.value).daemonBootID)
    }
}
#endif
