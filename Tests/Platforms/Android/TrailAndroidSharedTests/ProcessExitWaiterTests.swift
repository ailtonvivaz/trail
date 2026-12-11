import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Process exit waiter")
struct ProcessExitWaiterTests {
    @Test("A running process is reported exited when it ends, without polling")
    func reportsExit() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let pid = process.processIdentifier
        defer { if process.isRunning { process.terminate() } }

        async let exited = ProcessExitWaiter.waitForExit(of: pid, timeoutNanoseconds: 20_000_000_000)
        try await Task.sleep(nanoseconds: 50_000_000)
        // SIGKILL, not terminate(): on Linux a Foundation child inherits the spawning thread's signal
        // mask, and a test thread blocks SIGTERM. The waiter is what is under test, not delivery.
        kill(pid, SIGKILL)
        #expect(await exited)
    }

    @Test("A process that outlives the timeout is reported as still running")
    func reportsTimeout() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }

        let exited = await ProcessExitWaiter.waitForExit(
            of: process.processIdentifier,
            timeoutNanoseconds: 30_000_000
        )
        #expect(!exited)
    }

    @Test("A task cancelled before the wait starts returns false without crashing")
    func cancelledBeforeStart() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate() }
        let pid = process.processIdentifier

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ProcessExitWaiter.waitForExit(of: pid, timeoutNanoseconds: 20_000_000_000)
        }
        #expect(await task.value == false)
    }

    @Test("A process that is already gone returns at once")
    func alreadyGone() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        #expect(await ProcessExitWaiter.waitForExit(of: process.processIdentifier, timeoutNanoseconds: 1_000_000_000))
    }
}
