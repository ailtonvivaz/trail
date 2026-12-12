import Synchronization
import Testing
@testable import TrailIOSSimulatorTools
import TrailRuntime
import TrailTools

@Suite("Native simulator microphone provider", .timeLimit(.minutes(1)))
struct IOSSimulatorMicrophoneProviderTests {
    private let deviceID: DeviceID
    private let rig = MicrophoneRig()
    private let provider: IOSSimulatorMicrophoneProvider
    private let app = "com.example.app"

    init() throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIMULATOR")
        provider = IOSSimulatorMicrophoneProvider(makeRoute: rig.route, observe: rig.observe)
    }

    @Test("Only an explicit iOS Simulator host selection can change the route")
    func capabilities() throws {
        #expect(provider.permission == "managedBySimulator")
        #expect(provider.supportedSources(for: deviceID) == ["host"])
        for namespace in [DeviceNamespace.androidEmulator, .iOSDevice, .androidDevice] {
            let id = try DeviceID(namespace: namespace, nativeIdentifier: "TESTSERIAL01")
            #expect(provider.supportedSources(for: id).isEmpty)
        }
        #expect(rig.log.isEmpty)
    }

    @Test("Replacing the observed app keeps the original route until off")
    func replace() async throws {
        let (stream, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var events = stream.makeAsyncIterator()
        try await provider.selectHost(deviceID: deviceID, applicationID: app) { sink.yield($0) }
        rig.activity(true)
        rig.activity(false)
        guard case .started = await events.next(), case .finished(nil) = await events.next() else {
            Issue.record("Expected the app's input to open and close.")
            return
        }
        try await provider.selectHost(deviceID: deviceID, applicationID: "com.example.other") { _ in }
        try await provider.stop(deviceID: deviceID)
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == [
            "observe SIMULATOR com.example.app", "select SIMULATOR",
            "observe SIMULATOR com.example.other", "close com.example.app",
            "close com.example.other", "restore",
        ])
    }

    @Test("A failed observer leaves the current app and route intact")
    func observerFailure() async throws {
        try await provider.selectHost(deviceID: deviceID, applicationID: app) { _ in }
        rig.fail("observe")
        await #expect(throws: MicrophoneRig.Failure.unavailable) {
            try await provider.selectHost(deviceID: deviceID, applicationID: "com.example.other") { _ in }
        }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == ["observe SIMULATOR com.example.app", "select SIMULATOR", "close com.example.app", "restore"])
    }

    @Test("A failed route change releases the observer and rolls back")
    func rollback() async {
        rig.fail("select")
        await #expect(throws: MicrophoneRig.Failure.unavailable) {
            try await provider.selectHost(deviceID: deviceID, applicationID: app) { _ in }
        }
        #expect(rig.log == ["observe SIMULATOR com.example.app", "select SIMULATOR", "close com.example.app", "restore"])
    }

    @Test("A failed restore remains retryable without reopening the app monitor")
    func restoreRetry() async throws {
        try await provider.selectHost(deviceID: deviceID, applicationID: app) { _ in }
        rig.fail("restore")
        await #expect(throws: MicrophoneRig.Failure.unavailable) { try await provider.stop(deviceID: deviceID) }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log.suffix(3) == ["close com.example.app", "restore", "restore"])
    }

    @Test("An external change releases the monitor and reports lost ownership")
    func externalChange() async throws {
        let (stream, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var events = stream.makeAsyncIterator()
        try await provider.selectHost(deviceID: deviceID, applicationID: app) { sink.yield($0) }
        rig.externalChange()
        guard case .failed = await events.next() else {
            Issue.record("Expected the selection to end.")
            return
        }
        #expect(rig.log.contains("close com.example.app"))
    }

    @Test("Cancellation before selection opens no audio resources")
    func cancelled() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await provider.selectHost(deviceID: deviceID, applicationID: app) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(rig.log.isEmpty)
    }
}

private final class MicrophoneRig: Sendable {
    enum Failure: Error { case unavailable }

    private struct State {
        var log: [String] = []
        var failure: String?
        var ownsHost = true
        var change: (@Sendable () -> Void)?
        var activity: (@Sendable (Bool) -> Void)?
    }

    private let state = Mutex(State())
    var log: [String] { state.withLock { $0.log } }

    func fail(_ operation: String) { state.withLock { $0.failure = operation } }

    private func check(_ operation: String) throws {
        try state.withLock {
            guard $0.failure == operation else { return }
            $0.failure = nil
            throw Failure.unavailable
        }
    }

    func activity(_ running: Bool) {
        state.withLock { $0.activity }?(running)
    }

    func externalChange() {
        let change = state.withLock {
            $0.ownsHost = false
            return $0.change
        }
        change?()
    }

    func route(_ udid: String) -> IOSSimulatorMicrophoneProvider.Route {
        .init(
            select: { [self] callback in
                state.withLock {
                    $0.change = callback
                    $0.log.append("select \(udid)")
                }
                try check("select")
            },
            ownsHost: { [self] in state.withLock { $0.ownsHost } },
            restore: { [self] in
                state.withLock { $0.log.append("restore") }
                try check("restore")
            }
        )
    }

    func observe(
        _ udid: String, _ app: String, _ callback: @escaping @Sendable (Bool) -> Void
    ) throws -> IOSSimulatorMicrophoneProvider.Close {
        try check("observe")
        state.withLock {
            $0.log.append("observe \(udid) \(app)")
            $0.activity = callback
        }
        return { [self] in state.withLock { $0.log.append("close \(app)") } }
    }
}
