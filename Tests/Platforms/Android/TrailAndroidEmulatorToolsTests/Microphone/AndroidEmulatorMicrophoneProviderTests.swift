import Foundation
import Synchronization
import Testing
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Android Emulator microphone provider", .timeLimit(.minutes(1)))
struct AndroidEmulatorMicrophoneProviderTests {
    private let deviceID: DeviceID
    private let clock = FakeRuntimeClock()
    private let channel = FakeMicrophoneChannel()
    private let provider: AndroidEmulatorMicrophoneProvider
    private let app = "com.example.app"
    // The fixture supplies four PCM16 samples for a file and two for speech.
    private let filePrepared = describe(.prepared(duration: 4.0 / 48_000))
    private let speechPrepared = describe(.prepared(duration: 2.0 / 48_000))
    private let file = MicrophoneSelection(source: "file", applicationID: "com.example.app", path: "/tmp/a.wav", loop: true)

    init() throws {
        deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5554")
        provider = AndroidEmulatorMicrophoneProvider(
            prepare: { selection in selection.source == "file" ? Data(count: 8) : Data(count: 4) },
            connect: { _ in throw TrailError(code: .capabilityUnavailable, message: "No session in this test.") },
            clock: clock
        )
    }

    @Test("Only an Android Emulator offers sources; the Mac's input only with a host microphone")
    func capabilities() throws {
        #expect(provider.permission == "unavailable")
        #expect(provider.supportedSources(for: deviceID) == ["file", "speech", "silence"])
        let host = FakeHost()
        let withHost = AndroidEmulatorMicrophoneProvider(
            prepare: { _ in Data() }, host: host.host, connect: { _ in throw CancellationError() }, clock: clock
        )
        #expect(withHost.permission(for: deviceID) == "notDetermined")
        #expect(withHost.supportedSources(for: deviceID) == ["host", "file", "speech", "silence"])
        for namespace in [DeviceNamespace.iOSSimulator, .iOSDevice, .androidDevice] {
            #expect(withHost.supportedSources(for: try DeviceID(namespace: namespace, nativeIdentifier: "TESTSERIAL01")).isEmpty)
        }
        #expect(host.calls.isEmpty)
    }

    @Test("Without a host microphone the Mac's input is refused before the Runner hears of it")
    func hostRefused() async {
        let error = await #expect(throws: TrailError.self) {
            try await apply(MicrophoneSelection(source: "host", applicationID: app)) { _ in }
        }
        #expect(error?.code == .capabilityUnavailable)
        #expect(channel.calls.isEmpty)
    }

    @Test("The Mac's input asks for access on the choice, then opens only while the device records")
    func hostLive() async throws {
        let host = FakeHost()
        let live = AndroidEmulatorMicrophoneProvider(
            prepare: { _ in Issue.record("The Mac's input prepares no audio."); return Data() },
            host: host.host, connect: { _ in throw CancellationError() }, clock: clock
        )
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await live.apply(
            MicrophoneSelection(source: "host", applicationID: app), deviceID: deviceID, packageName: app,
            channel: { [channel] in channel }, onEvent: { sink.yield($0) }
        )
        #expect(host.calls == ["requestAccess"])
        #expect(channel.calls.prefix(2) == ["changes", "setLive com.example.app"])

        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        #expect(host.calls == ["requestAccess", "capture"])
        host.send(Data(count: 6))
        await channel.streamed(bytes: 6)

        channel.update(recording: false, recordings: 1)
        #expect(await iterator.next().map(describe) == "finished 0.0")
        #expect(host.calls == ["requestAccess", "capture", "stop"])
    }

    @Test("A recording that stops while audio is on its way never cuts that exchange")
    func hostStopDuringSend() async throws {
        let host = FakeHost()
        let live = AndroidEmulatorMicrophoneProvider(
            prepare: { _ in Data() }, host: host.host, connect: { _ in throw CancellationError() }, clock: clock
        )
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await live.apply(
            MicrophoneSelection(source: "host", applicationID: app), deviceID: deviceID, packageName: app,
            channel: { [channel] in channel }, onEvent: { sink.yield($0) }
        )
        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        channel.holdStreams()
        host.send(Data(count: 4))
        await channel.streamHeld()

        channel.update(recording: false, recordings: 1)
        #expect(await iterator.next().map(describe) == "finished 0.0")
        channel.releaseStreams()
        await channel.streamed(bytes: 4)
        #expect(!channel.streamWasCancelled)
    }

    @Test("A capture that can't open reports a failed recording")
    func hostCaptureFails() async throws {
        let host = FakeHost(captureFails: true)
        let live = AndroidEmulatorMicrophoneProvider(
            prepare: { _ in Data() }, host: host.host, connect: { _ in throw CancellationError() }, clock: clock
        )
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await live.apply(
            MicrophoneSelection(source: "host", applicationID: app), deviceID: deviceID, packageName: app,
            channel: { [channel] in channel }, onEvent: { sink.yield($0) }
        )
        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        #expect(await iterator.next().map(describe) == "failed")
    }

    @Test("Live audio is cut into whole samples within the Runner's chunk limit")
    func liveParts() {
        let limit = AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes
        #expect(LiveMicrophone.parts(of: Data(count: 5)).map(\.count) == [4])
        #expect(LiveMicrophone.parts(of: Data(count: limit + 2)).map(\.count) == [limit, 2])
        #expect(LiveMicrophone.parts(of: Data(count: 1)).isEmpty)
    }

    @Test("A file plays from the app's recordings; each start and stop becomes an event in order")
    func startAndStop() async throws {
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await apply(file) { sink.yield($0) }
        #expect(await iterator.next().map(describe) == filePrepared)
        #expect(channel.calls.prefix(2) == ["changes", "set com.example.app 8 loop"])

        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        clock.advance(by: 1_500_000_000)
        channel.update(recording: false, recordings: 1)
        #expect(await iterator.next().map(describe) == "finished 1.5")
    }

    @Test("A stop missed between two reads closes the open recording before the next start")
    func missedStop() async throws {
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await apply(file) { sink.yield($0) }
        #expect(await iterator.next().map(describe) == filePrepared)
        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        // Recording 1 stopped, 2 started and stopped, 3 is running: all between two reads.
        channel.update(recording: true, recordings: 3)
        var seen: [String] = []
        for _ in 0 ..< 4 { seen.append(await iterator.next().map(describe) ?? "end") }
        #expect(seen == ["finished nil", "started", "finished nil", "started"])
    }

    @Test("A recording counted at the set's answer is reported without a push")
    func recordingAtSet() async throws {
        channel.update(recording: true, recordings: 1, push: false)
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await apply(file) { sink.yield($0) }
        #expect(await iterator.next().map(describe) == filePrepared)
        #expect(await iterator.next().map(describe) == "started")
    }

    @Test("Stop clears the Runner and ignores the pushes after it")
    func stopIgnoresLaterPushes() async throws {
        let events = Mutex<[String]>([])
        try await apply(file) { event in events.withLock { $0.append(describe(event)) } }
        try await provider.stop(deviceID: deviceID)
        await channel.changesEnded()
        channel.update(recording: true, recordings: 1)
        #expect(channel.calls.contains("clear"))
        #expect(events.withLock { $0 } == [filePrepared])
        // Nothing left to clear.
        try await provider.stop(deviceID: deviceID)
        #expect(channel.calls.filter { $0 == "clear" }.count == 1)
    }

    @Test("A failed clear ends the observation and stays retryable")
    func failedClear() async throws {
        try await apply(file) { _ in }
        channel.failClear(true)
        await #expect(throws: TrailError.self) { try await provider.stop(deviceID: deviceID) }
        await channel.changesEnded()
        channel.failClear(false)
        try await provider.stop(deviceID: deviceID)
        #expect(channel.calls.filter { $0 == "clear" }.count == 2)
    }

    @Test("A Runner that closed already let the app go, so stop succeeds")
    func clearAfterRunnerClosed() async throws {
        try await apply(file) { _ in }
        channel.failClear(true, code: .runnerUnavailable)
        try await provider.stop(deviceID: deviceID)
        channel.failClear(false)
        try await provider.stop(deviceID: deviceID)
        #expect(channel.calls.filter { $0 == "clear" }.count == 1)
    }

    @Test("When the Runner generation ends the provider releases the input once")
    func runnerEnded() async throws {
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await apply(file) { sink.yield($0) }
        #expect(await iterator.next().map(describe) == filePrepared)
        channel.endChanges()
        #expect(await iterator.next().map(describe) == "released")
        try await provider.stop(deviceID: deviceID)
        #expect(!channel.calls.contains("clear"))
    }

    @Test("A refused set maps the Runner's reason and keeps nothing")
    func refusedSet() async throws {
        channel.refuse("app_not_found")
        let notFound = await #expect(throws: TrailError.self) { try await apply(file) { _ in } }
        #expect(notFound?.code == .invalidArgument)
        #expect(notFound?.message == "Choose an installed app.")
        channel.refuse("routing_refused")
        let refused = await #expect(throws: TrailError.self) { try await apply(file) { _ in } }
        #expect(refused?.code == .capabilityUnavailable)
        try await provider.stop(deviceID: deviceID)
        #expect(!channel.calls.contains("clear"))
    }

    @Test("Silence sets the Runner with no audio and does not observe")
    func silence() async throws {
        try await apply(MicrophoneSelection(source: "silence", applicationID: app)) { _ in }
        #expect(channel.calls == ["set com.example.app 0 once"])
        try await provider.stop(deviceID: deviceID)
        #expect(channel.calls == ["set com.example.app 0 once", "clear"])
    }

    @Test("A new set replaces the observation of the previous one")
    func replace() async throws {
        let first = Mutex<[String]>([])
        try await apply(file) { event in first.withLock { $0.append(describe(event)) } }
        let (events, sink) = AsyncStream<MicrophoneProviderEvent>.makeStream()
        var iterator = events.makeAsyncIterator()
        try await apply(MicrophoneSelection(source: "speech", applicationID: app, text: "Hi")) { sink.yield($0) }
        #expect(await iterator.next().map(describe) == speechPrepared)
        channel.update(recording: true, recordings: 1)
        #expect(await iterator.next().map(describe) == "started")
        #expect(first.withLock { $0 } == [filePrepared])
        #expect(!channel.calls.contains("clear"))
    }

    private func apply(
        _ selection: MicrophoneSelection,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try await provider.apply(
            selection, deviceID: deviceID, packageName: app, channel: { [channel] in channel }, onEvent: onEvent
        )
    }
}

private func describe(_ event: MicrophoneProviderEvent) -> String {
    switch event {
    case let .prepared(duration): "prepared \(duration)"
    case .started: "started"
    case let .finished(duration): "finished \(duration.map { "\($0)" } ?? "nil")"
    case .released: "released"
    case .failed: "failed"
    case .paused: "paused"
    case .resumed: "resumed"
    case let .level(value): "level \(value)"
    }
}

/// The Mac's microphone as the test drives it.
private final class FakeHost: HostMicrophoneRecording, Sendable {
    private struct State {
        var calls: [String] = []
        var onPCM: (@Sendable (Data) -> Void)?
    }

    private let state = Mutex(State())
    private let captureFails: Bool

    init(captureFails: Bool = false) {
        self.captureFails = captureFails
    }

    var calls: [String] { state.withLock { $0.calls } }

    var host: HostMicrophone {
        .init(
            permission: { "notDetermined" },
            requestAccess: { [self] in state.withLock { $0.calls.append("requestAccess") } },
            capture: { [self] _, _, onPCM in
                if captureFails { throw TrailError(code: .forbidden, message: "No access in this test.") }
                state.withLock {
                    $0.calls.append("capture")
                    $0.onPCM = onPCM
                }
                return self
            }
        )
    }

    func send(_ pcm: Data) { state.withLock { $0.onPCM }?(pcm) }

    func stop() { state.withLock { $0.calls.append("stop") } }
}

/// A Runner microphone whose state the test drives; each update pushes a change.
private final class FakeMicrophoneChannel: AndroidMicrophoneChannel, Sendable {
    private struct State {
        var calls: [String] = []
        var recording = false
        var recordings = 0
        var refusal: String?
        var clearFailure: TrailErrorCode?
        var sinks: [AsyncStream<Void>.Continuation] = []
        var ended = false
        var endWaiters: [CheckedContinuation<Void, Never>] = []
        var streamedBytes = 0
        var holding = false
        var held: CheckedContinuation<Void, Never>?
        var heldWaiter: CheckedContinuation<Void, Never>?
        var streamWasCancelled = false
        var streamWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    var calls: [String] { state.withLock { $0.calls } }

    func update(recording: Bool, recordings: Int, push: Bool = true) {
        let sinks = state.withLock {
            $0.recording = recording
            $0.recordings = recordings
            return push ? $0.sinks : []
        }
        for sink in sinks { sink.yield() }
    }

    func refuse(_ reason: String?) { state.withLock { $0.refusal = reason } }

    func failClear(_ fail: Bool, code: TrailErrorCode = .timeout) {
        state.withLock { $0.clearFailure = fail ? code : nil }
    }

    func endChanges() {
        for sink in state.withLock({ $0.sinks }) { sink.finish() }
    }

    /// Returns once the provider stopped listening to the changes.
    func changesEnded() async {
        await withCheckedContinuation { continuation in
            let ended = state.withLock {
                if !$0.ended { $0.endWaiters.append(continuation) }
                return $0.ended
            }
            if ended { continuation.resume() }
        }
    }

    func set(packageName: String, pcm: Data, loop: Bool) async throws -> AndroidRunnerMicrophoneResult {
        state.withLock {
            $0.calls.append("set \(packageName) \(pcm.count) \(loop ? "loop" : "once")")
            if let refusal = $0.refusal { return AndroidRunnerMicrophoneResult(active: false, reason: refusal) }
            return AndroidRunnerMicrophoneResult(active: true)
        }
    }

    func setLive(packageName: String) async throws -> AndroidRunnerMicrophoneResult {
        state.withLock {
            $0.calls.append("setLive \(packageName)")
            return AndroidRunnerMicrophoneResult(active: true)
        }
    }

    func holdStreams() { state.withLock { $0.holding = true } }

    /// Returns once a stream call is waiting to be released.
    func streamHeld() async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock {
                if $0.held == nil { $0.heldWaiter = continuation }
                return $0.held != nil
            }
            if ready { continuation.resume() }
        }
    }

    func releaseStreams() {
        let held = state.withLock {
            $0.holding = false
            defer { $0.held = nil }
            return $0.held
        }
        held?.resume()
    }

    var streamWasCancelled: Bool { state.withLock { $0.streamWasCancelled } }

    func stream(_ chunk: Data) async throws -> Bool {
        if state.withLock({ $0.holding }) {
            await withCheckedContinuation { continuation in
                let waiter = state.withLock {
                    $0.held = continuation
                    defer { $0.heldWaiter = nil }
                    return $0.heldWaiter
                }
                waiter?.resume()
            }
            if Task.isCancelled { state.withLock { $0.streamWasCancelled = true } }
        }
        let ready = state.withLock { state in
            state.streamedBytes += chunk.count
            let total = state.streamedBytes
            let ready = state.streamWaiters.filter { $0.0 <= total }.map(\.1)
            state.streamWaiters.removeAll { $0.0 <= total }
            return ready
        }
        for waiter in ready { waiter.resume() }
        return true
    }

    /// Returns once `bytes` of live audio reached the Runner.
    func streamed(bytes: Int) async {
        await withCheckedContinuation { continuation in
            let done = state.withLock {
                if $0.streamedBytes < bytes { $0.streamWaiters.append((bytes, continuation)) }
                return $0.streamedBytes >= bytes
            }
            if done { continuation.resume() }
        }
    }

    func clear() async throws -> AndroidRunnerMicrophoneResult {
        let failure = state.withLock {
            $0.calls.append("clear")
            return $0.clearFailure
        }
        if let failure { throw TrailError(code: failure, message: "Clear failed in this test.") }
        return AndroidRunnerMicrophoneResult(active: false)
    }

    func state() async throws -> AndroidRunnerMicrophoneState {
        state.withLock { AndroidRunnerMicrophoneState(active: true, recording: $0.recording, recordings: $0.recordings) }
    }

    func changes() async throws -> AsyncStream<Void> {
        let (stream, sink) = AsyncStream<Void>.makeStream()
        sink.onTermination = { [weak self] _ in
            let waiters: [CheckedContinuation<Void, Never>] = self?.state.withLock { state in
                state.ended = true
                defer { state.endWaiters.removeAll() }
                return state.endWaiters
            } ?? []
            for waiter in waiters { waiter.resume() }
        }
        state.withLock {
            $0.calls.append("changes")
            $0.ended = false
            $0.sinks.append(sink)
        }
        return stream
    }
}
