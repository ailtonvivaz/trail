import Testing
@testable import TrailDaemon

@Suite("Daemon observation transport open gate")
struct DaemonObservationTransportOpenGateTests {
    @Test("The event pump waits until the opened response has been written")
    func waitsForOpen() async {
        let gate = DaemonObservationTransportOpenGate()
        let waiter = Task { await gate.waitUntilOpened() }

        await Task.yield()
        await gate.open()

        #expect(await waiter.value)
    }

    @Test("A transport ending before open releases the event pump")
    func terminalBeforeOpen() async {
        let gate = DaemonObservationTransportOpenGate()
        let waiter = Task { await gate.waitUntilOpened() }

        await Task.yield()
        await gate.terminate()

        #expect(!(await waiter.value))
    }

    @Test("Opening and termination are idempotent")
    func idempotence() async {
        let opened = DaemonObservationTransportOpenGate()
        await opened.open()
        await opened.open()
        #expect(await opened.waitUntilOpened())

        let terminated = DaemonObservationTransportOpenGate()
        await terminated.terminate()
        await terminated.terminate()
        #expect(!(await terminated.waitUntilOpened()))
    }
}
