import CoreAudio
import Foundation
import Synchronization
import Testing
import TrailIOSSimulator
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
        provider = IOSSimulatorMicrophoneProvider(
            makeRoute: rig.route, observe: rig.observe, virtualDevice: { 42 }, play: rig.play
        )
    }

    /// Silence plays nothing, so the route and the app monitor are all a choice changes.
    private func select(_ app: String, onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void) async throws {
        try await provider.apply(
            MicrophoneSelection(source: "silence", applicationID: app), deviceID: deviceID, applicationID: app, onEvent: onEvent
        )
    }

    @Test("Only an iOS Simulator offers sources, and reading them changes nothing")
    func capabilities() throws {
        #expect(provider.permission == "unavailable")
        #expect(provider.supportedSources(for: deviceID) == ["file", "speech", "silence"])
        #expect(provider.unsupportedReason(for: deviceID) == nil)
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
        try await select(app) { sink.yield($0) }
        rig.activity(true)
        rig.activity(false)
        guard case .started = await events.next(), case .finished(nil) = await events.next() else {
            Issue.record("Expected the app's input to open and close.")
            return
        }
        try await select("com.example.other") { _ in }
        try await provider.stop(deviceID: deviceID)
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == [
            "observe SIMULATOR com.example.app", "select SIMULATOR virtual",
            "observe SIMULATOR com.example.other", "select SIMULATOR virtual", "close com.example.app",
            "close com.example.other", "restore",
        ])
    }

    @Test("A failed observer leaves the current app and route intact")
    func observerFailure() async throws {
        try await select(app) { _ in }
        rig.fail("observe")
        await #expect(throws: MicrophoneRig.Failure.unavailable) {
            try await select("com.example.other") { _ in }
        }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == [
            "observe SIMULATOR com.example.app", "select SIMULATOR virtual", "close com.example.app", "restore",
        ])
    }

    @Test("A failed route change releases the observer and rolls back")
    func rollback() async {
        rig.fail("select")
        await #expect(throws: MicrophoneRig.Failure.unavailable) {
            try await select(app) { _ in }
        }
        #expect(rig.log == [
            "observe SIMULATOR com.example.app", "select SIMULATOR virtual", "close com.example.app", "restore",
        ])
    }

    @Test("A failed restore remains retryable without reopening the app monitor")
    func restoreRetry() async throws {
        try await select(app) { _ in }
        rig.fail("restore")
        await #expect(throws: MicrophoneRig.Failure.unavailable) { try await provider.stop(deviceID: deviceID) }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log.suffix(3) == ["close com.example.app", "restore", "restore"])
    }

    @Test("An external change releases the monitor and reports lost ownership")
    func externalChange() async throws {
        let (stream, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var events = stream.makeAsyncIterator()
        try await select(app) { sink.yield($0) }
        rig.externalChange()
        guard case .released = await events.next() else {
            Issue.record("Expected the selection to end.")
            return
        }
        #expect(rig.log.contains("close com.example.app"))
    }

    @Test("Cancellation before selection opens no audio resources")
    func cancelled() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await select(app) { _ in }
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
        var selectError: TrailError?
        var owns = true
        var recording = false
        var change: (@Sendable () -> Void)?
        var activity: (@Sendable (Bool) -> Void)?
        var captureFailure: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    var log: [String] { state.withLock { $0.log } }

    func fail(_ operation: String) { state.withLock { $0.failure = operation } }
    func failSelect(_ error: TrailError) { state.withLock { $0.selectError = error } }

    private func check(_ operation: String) throws {
        try state.withLock {
            guard $0.failure == operation else { return }
            $0.failure = nil
            throw Failure.unavailable
        }
    }

    func activity(_ running: Bool) {
        state.withLock {
            $0.recording = running
            return $0.activity
        }?(running)
    }

    func externalChange() {
        let change = state.withLock {
            $0.owns = false
            return $0.change
        }
        change?()
    }

    func route(_ udid: String) -> IOSSimulatorMicrophoneProvider.Route {
        .init(
            select: { [self] input, callback in
                state.withLock {
                    $0.change = callback
                    $0.log.append("select \(udid) \(input == .host ? "host" : "virtual")")
                }
                try check("select")
                if let error = state.withLock({ $0.selectError }) { throw error }
            },
            owns: { [self] in state.withLock { $0.owns } },
            restore: { [self] in
                state.withLock { $0.log.append("restore") }
                try check("restore")
            }
        )
    }

    func captureFailed() {
        state.withLock { $0.captureFailure }?()
    }

    var host: HostMicrophone {
        .init(
            permission: { "notDetermined" },
            requestAccess: { [self] in state.withLock { $0.log.append("requestAccess") } },
            capture: { _, _, _ in throw Failure.unavailable }
        )
    }

    func playLive(
        _ host: HostMicrophone, _ input: String?, _ onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) -> any IOSSimulatorMicrophoneProvider.Playback {
        state.withLock {
            $0.log.append("live \(input ?? "default")")
            $0.captureFailure = { onEvent(.failed) }
        }
        return FakePlayback(log: { [self] entry in state.withLock { $0.log.append(entry) } })
    }

    func play(_ pcm: Data, _ loop: Bool) -> any IOSSimulatorMicrophoneProvider.Playback {
        state.withLock { $0.log.append("prepare \(pcm.count) loop=\(loop)") }
        return FakePlayback(log: { [self] entry in state.withLock { $0.log.append(entry) } })
    }

    func observe(
        _ udid: String, _ app: String, _ input: SimulatorMicrophoneActivity.Input,
        _ callback: @escaping @Sendable (Bool) -> Void
    ) throws -> IOSSimulatorMicrophoneProvider.Close {
        try check("observe")
        let recording = state.withLock {
            $0.log.append("observe \(udid) \(app)")
            $0.activity = callback
            return $0.recording
        }
        // Core Audio reports the current state when observation starts.
        callback(recording)
        return { [self] in state.withLock { $0.log.append("close \(app)") } }
    }
}

private final class FakePlayback: IOSSimulatorMicrophoneProvider.Playback {
    private let log: @Sendable (String) -> Void
    init(log: @escaping @Sendable (String) -> Void) { self.log = log }
    func start() throws { log("play") }
    func stop() { log("stop") }
    var duration: Double { 1.5 }
}

@Suite("Simulated simulator microphone sources", .timeLimit(.minutes(1)))
struct IOSSimulatorSimulatedMicrophoneTests {
    private let deviceID: DeviceID
    private let rig = MicrophoneRig()
    private let app = "com.example.app"

    init() throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIMULATOR")
    }

    private func provider(device: AudioDeviceID?, host: Bool = false) -> IOSSimulatorMicrophoneProvider {
        IOSSimulatorMicrophoneProvider(
            makeRoute: rig.route, observe: rig.observe, virtualDevice: { device },
            prepare: { _ in Data(count: 96_000) }, play: rig.play,
            host: host ? rig.host : nil, playLive: host ? rig.playLive : nil
        )
    }

    @Test("Every source is offered only with Trail Microphone loaded")
    func sources() {
        #expect(provider(device: nil).supportedSources(for: deviceID).isEmpty)
        #expect(provider(device: 42).supportedSources(for: deviceID) == ["file", "speech", "silence"])
    }

    @Test("Each recording plays the prepared audio from the start and reports its duration")
    func playsPerRecording() async throws {
        let provider = provider(device: 42)
        let (stream, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var events = stream.makeAsyncIterator()
        try await provider.apply(
            MicrophoneSelection(source: "speech", applicationID: app, text: "hello"), deviceID: deviceID, applicationID: app
        ) { sink.yield($0) }
        rig.activity(true)
        rig.activity(false)
        guard case .prepared(1) = await events.next(), case .started = await events.next(),
              case .finished(1.5) = await events.next() else {
            Issue.record("Expected the audio's length, then one recording with the played duration.")
            return
        }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == [
            "prepare 96000 loop=false", "observe SIMULATOR com.example.app", "select SIMULATOR virtual",
            "play", "stop", "close com.example.app", "stop", "restore",
        ])
    }

    @Test("A Trail Microphone the simulator does not offer asks for a reinstall and plays nothing")
    func notOffered() async throws {
        let provider = provider(device: 42)
        rig.failSelect(TrailError(
            code: .capabilityUnavailable, message: "not offered",
            details: [.init(key: "reason", value: IOSSimulatorAudioRoute.inputNotOffered)]
        ))
        let error = await #expect(throws: TrailError.self) {
            try await provider.apply(
                MicrophoneSelection(source: "speech", applicationID: app, text: "hello"), deviceID: deviceID, applicationID: app
            ) { _ in }
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains { $0.value == "trail microphone driver install" } == true)
        #expect(!rig.log.contains("play"))
    }

    @Test("A new source during a recording plays only after the previous one stops")
    func replaceWhileRecording() async throws {
        let provider = provider(device: 42)
        try await provider.apply(
            MicrophoneSelection(source: "speech", applicationID: app, text: "hello"), deviceID: deviceID, applicationID: app
        ) { _ in }
        rig.activity(true)
        try await provider.apply(
            MicrophoneSelection(source: "file", applicationID: app, path: "/tmp/a.wav"), deviceID: deviceID, applicationID: app
        ) { _ in }
        #expect(rig.log == [
            "prepare 96000 loop=false", "observe SIMULATOR com.example.app", "select SIMULATOR virtual", "play",
            "prepare 96000 loop=false", "observe SIMULATOR com.example.app", "select SIMULATOR virtual",
            "close com.example.app", "stop", "play",
        ])
    }

    @Test("Without Trail Microphone a simulated source says how to install it")
    func missingDriver() async throws {
        let provider = provider(device: nil)
        for source in ["file", "host"] {
            let error = await #expect(throws: TrailError.self) {
                try await provider.apply(
                    MicrophoneSelection(source: source, applicationID: app, path: "/tmp/a.wav"), deviceID: deviceID, applicationID: app
                ) { _ in }
            }
            #expect(error?.code == .capabilityUnavailable)
            #expect(error?.details.contains { $0.value == "trail microphone driver install" } == true)
        }
        #expect(rig.log.isEmpty)
    }

    @Test("The Mac's microphone plays through Trail Microphone, asked for only on its choice")
    func hostThroughTrailMicrophone() async throws {
        let provider = provider(device: 42, host: true)
        #expect(provider.permission == "notDetermined")
        #expect(provider.supportedSources(for: deviceID) == ["host", "file", "speech", "silence"])
        #expect(rig.log.isEmpty, "Reading the sources never asks for the Mac's microphone.")
        let (stream, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var events = stream.makeAsyncIterator()
        try await provider.apply(
            MicrophoneSelection(source: "host", applicationID: app, input: "usb-mic"), deviceID: deviceID, applicationID: app
        ) { sink.yield($0) }
        rig.activity(true)
        rig.activity(false)
        guard case .started = await events.next(), case .finished(1.5) = await events.next() else {
            Issue.record("Expected one recording of the Mac's microphone.")
            return
        }
        rig.activity(true)
        rig.captureFailed()
        guard case .started = await events.next(), case .failed = await events.next() else {
            Issue.record("Expected an input that stops on its own to fail the source.")
            return
        }
        try await provider.stop(deviceID: deviceID)
        #expect(rig.log == [
            "requestAccess", "live usb-mic", "observe SIMULATOR com.example.app", "select SIMULATOR virtual",
            "play", "stop", "play", "close com.example.app", "stop", "restore",
        ])
    }

    @Test("Without Trail Microphone the simulator offers nothing and says why")
    func driverRequired() {
        let provider = provider(device: nil, host: true)
        #expect(provider.supportedSources(for: deviceID).isEmpty)
        #expect(provider.unsupportedReason(for: deviceID) == "driverRequired")
        #expect(provider.unsupportedReason(for: try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "TESTSERIAL01")) == nil)
    }

    @Test("A simulator without sound offers nothing, says to restart it, and refuses a source without touching its route")
    func restartRequired() async throws {
        let provider = IOSSimulatorMicrophoneProvider(
            makeRoute: rig.route, observe: rig.observe, virtualDevice: { 42 },
            lostSound: { $0 == "SIMULATOR" }, play: rig.play
        )
        #expect(provider.supportedSources(for: deviceID).isEmpty)
        #expect(provider.unsupportedReason(for: deviceID) == "restartRequired")
        let other = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "OTHER")
        #expect(provider.supportedSources(for: other) == ["file", "speech", "silence"])
        let error = await #expect(throws: TrailError.self) {
            try await provider.apply(
                MicrophoneSelection(source: "silence", applicationID: app), deviceID: deviceID, applicationID: app
            ) { _ in }
        }
        #expect(error?.code == .deviceNotReady)
        #expect(error?.details.contains(.init(key: "reason", value: "restartRequired")) == true)
        #expect(rig.log.isEmpty)
    }
}
