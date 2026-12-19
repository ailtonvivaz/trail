import Dispatch
import Testing
@testable import TrailIOSSimulatorTools
import TrailRuntime

@Suite("Simulator microphone activity", .timeLimit(.minutes(1)))
struct SimulatorMicrophoneActivityTests {
    private let audio = FakeMicrophoneSignals()

    @Test("Only the selected simulator's installed app executable establishes identity", arguments: [
        ("/CoreSimulator/Devices/sim/data/Containers/Bundle/Application/id/Example.app/Example", true),
        ("/CoreSimulator/Devices/sim2/data/Containers/Bundle/Application/id/Example.app/Example", false),
        ("/CoreSimulator/Devices/other/data/Containers/Bundle/Application/sim/Example.app/Example", false),
        ("/CoreSimulator/Devices/sim/data/Containers/Bundle/Application/id/Example.app/PlugIns/Helper", false),
        (String?.none, false),
    ])
    func identity(path: String?, expected: Bool) {
        #expect(SimulatorMicrophoneActivity.ownsExecutable(path, nativeIdentifier: "sim") == expected)
    }

    @Test("An app can launch, exit while recording and relaunch under a new process")
    func relaunch() throws {
        audio.apps = [21: "com.example.other"]
        audio.running = [21, 22, 23]
        let activity = try audio.observe()
        defer { activity.close() }

        audio.apps[22] = "com.example.app"
        audio.notify(.processes)
        audio.apps[22] = nil
        audio.notify(.processes)
        audio.apps[23] = "com.example.app"
        audio.notify(.processes)

        #expect(audio.changes == [false, true, false, true])
        #expect(Set(audio.listeners.keys) == [.processes, .defaultInput, .running(23), .runningInput(23), .inputDevices(23)])
    }

    @Test("A fixed device counts only when the app reads that device, whatever the Mac's default")
    func fixedDevice() throws {
        audio.running = [21]
        audio.devices = [11]
        let activity = try audio.observe(input: .device(42))
        defer { activity.close() }
        audio.devices = [42]
        audio.notify(.inputDevices(21))

        #expect(audio.changes == [false, true])
    }

    @Test("One notification for an exit and relaunch still separates the recordings")
    func coalescedRelaunch() throws {
        audio.running = [21]
        let activity = try audio.observe()
        defer { activity.close() }
        audio.apps = [22: "com.example.app"]
        audio.running = [22]
        audio.notify(.processes)

        #expect(audio.changes == [true, false, true])
    }

    @Test("An input that starts after the IO notifications is read again a bounded number of times per burst")
    func delayedInput() throws {
        let activity = try audio.observe()
        defer { activity.close() }
        // The reads after the initial snapshot end on their own.
        #expect(audio.drain() == SimulatorMicrophoneActivity.verificationDelays.count)
        audio.clearDelays()

        audio.notify(.running(21))
        audio.notify(.inputDevices(21))
        audio.notify(.running(21))
        #expect(audio.pendingCount == 1)
        audio.running = [21]
        audio.verify()
        audio.running = []
        audio.notify(.running(21))
        let reads = audio.drain()

        #expect(audio.changes == [false, true, false])
        #expect(reads == SimulatorMicrophoneActivity.verificationDelays.count)
        // The last burst used every read, each later than the one before.
        #expect(Array(audio.delays.suffix(4)) == SimulatorMicrophoneActivity.verificationDelays)
    }

    @Test("An input bit that settles after the first verification is still seen")
    func lateInputBit() throws {
        let activity = try audio.observe()
        defer { activity.close() }
        audio.notify(.running(21))
        audio.notify(.inputDevices(21))
        audio.verify()
        #expect(audio.changes == [false])
        audio.running = [21]
        audio.verify()

        #expect(audio.changes == [false, true])
        #expect(audio.pendingCount == 0)
    }

    @Test("A newly discovered process can start input without another notification")
    func delayedLaunch() throws {
        audio.apps = [:]
        let activity = try audio.observe()
        defer { activity.close() }
        audio.apps[21] = "com.example.app"
        audio.notify(.processes)
        audio.running = [21]
        audio.verify()

        #expect(audio.changes == [false, true])
        #expect(audio.pendingCount == 0)
    }

    @Test("An old verification cannot publish the replacement process before its own verification")
    func staleVerification() throws {
        let activity = try audio.observe()
        defer { activity.close() }
        audio.apps = [22: "com.example.app"]
        audio.notify(.processes)
        audio.running = [22]
        try audio.verifyNext()
        #expect(audio.changes == [false])
        audio.verify()
        #expect(audio.changes == [false, true])
    }

    @Test("Starting, stopping and starting again emits only transitions")
    func repeatedRecordings() throws {
        let activity = try audio.observe()
        defer { activity.close() }
        audio.running = [21]
        audio.notify(.runningInput(21))
        audio.notify(.processes)
        audio.notify(.inputDevices(21))
        audio.running = []
        audio.notify(.runningInput(21))
        audio.running = [21]
        audio.notify(.runningInput(21))

        #expect(audio.changes == [false, true, false, true])
    }

    @Test("A running app must follow the current default input")
    func routeChanges() throws {
        audio.running = [21]
        let activity = try audio.observe()
        defer { activity.close() }
        audio.systemInput = 12
        audio.notify(.defaultInput)
        audio.devices = [12]
        audio.notify(.inputDevices(21))
        audio.systemInput = nil
        audio.notify(.defaultInput)

        #expect(audio.changes == [true, false, true, false])
    }

    @Test("An unknown, absent or ambiguous input cannot establish activity", arguments: [
        [UInt32](), [0], [12], [11, 12],
    ])
    func unmatchedDevices(_ devices: [UInt32]) throws {
        audio.running = [21]
        audio.devices = devices
        if devices == [0] { audio.systemInput = 0 }
        let activity = try audio.observe()
        defer { activity.close() }

        #expect(audio.changes == [false])
    }

    @Test("Closing twice removes all listeners and drops already queued signals")
    func close() throws {
        let activity = try audio.observe()
        let queued = try #require(audio.listeners[.runningInput(21)])
        activity.close()
        activity.close()
        audio.running = [21]
        queued()
        audio.verify()

        #expect(audio.changes == [false])
        #expect(Set(audio.listeners.keys) == [])
    }

    @Test("A failed subscription leaves no listeners or snapshot")
    func failedSetup() {
        audio.rejected = .inputDevices(21)
        #expect(throws: TrailError(code: .capabilityUnavailable, message: "Could not prepare the simulator microphone.")) {
            _ = try audio.observe()
        }
        #expect(audio.changes == [])
        #expect(Set(audio.listeners.keys) == [])
    }

    @Test("A process lost while subscribing leaves the observer ready for the next launch")
    func interruptedLaunch() throws {
        audio.apps = [:]
        let activity = try audio.observe()
        defer { activity.close() }
        audio.apps[21] = "com.example.app"
        audio.rejected = .inputDevices(21)
        audio.notify(.processes)
        #expect(Set(audio.listeners.keys) == [.processes, .defaultInput])

        audio.apps = [22: "com.example.app"]
        audio.running = [22]
        audio.notify(.processes)
        #expect(audio.changes == [false, true])
    }
}

/// The test drives each signal synchronously and waits for its queue before changing the next value.
private final class FakeMicrophoneSignals: SimulatorMicrophoneActivity.Source, @unchecked Sendable {
    typealias Signal = SimulatorMicrophoneActivity.Signal
    enum Failure: Error { case rejected }

    var apps: [UInt32: String] = [21: "com.example.app"]
    var running: Set<UInt32> = []
    var systemInput: UInt32? = 11
    var devices: [UInt32] = [11]
    var rejected: Signal?
    private(set) var listeners: [Signal: () -> Void] = [:]
    private(set) var changes: [Bool] = []
    private var pending: [(queue: DispatchQueue, work: DispatchWorkItem)] = []
    var pendingCount: Int { pending.count { !$0.work.isCancelled } }

    func observe(input: SimulatorMicrophoneActivity.Input = .systemDefault) throws -> SimulatorMicrophoneActivity {
        try SimulatorMicrophoneActivity(
            nativeIdentifier: "simulator", applicationID: "com.example.app", input: input, source: self
        ) {
            self.changes.append($0)
        }
    }

    func applications(in nativeIdentifier: String) -> [UInt32: String] {
        nativeIdentifier == "simulator" ? apps : [:]
    }

    func defaultInput() -> UInt32? { systemInput }
    func isRunningInput(_ process: UInt32) -> Bool { running.contains(process) }
    func inputDevices(_ process: UInt32) -> [UInt32] { devices }

    private(set) var delays: [Double] = []

    func scheduleVerification(_ work: DispatchWorkItem, after delay: Double, on queue: DispatchQueue) {
        delays.append(delay)
        pending.append((queue, work))
    }

    func verify() {
        let work = pending
        pending.removeAll()
        for item in work { item.queue.sync { item.work.perform() } }
    }

    /// Runs verifications until none is pending and returns how many ran.
    func drain() -> Int {
        var count = 0
        while pendingCount > 0 {
            verify()
            count += 1
        }
        return count
    }

    func clearDelays() { delays.removeAll() }

    func verifyNext() throws {
        let item = try #require(pending.first)
        pending.removeFirst()
        item.queue.sync { item.work.perform() }
    }

    func listen(
        _ signal: Signal, on queue: DispatchQueue, changed: @escaping @Sendable () -> Void
    ) throws -> () -> Void {
        if signal == rejected { throw Failure.rejected }
        listeners[signal] = { queue.sync(execute: changed) }
        return { self.listeners[signal] = nil }
    }

    func notify(_ signal: Signal) {
        listeners[signal]?()
    }
}
