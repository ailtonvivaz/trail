import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Microphone controller", .timeLimit(.minutes(1)))
struct MicrophoneControllerTests {
    private let deviceID: DeviceID
    private let provider = RecordingMicrophoneProvider()
    private let clock = FakeRuntimeClock()
    private let controller: MicrophoneController
    private let timeline = Timeline()
    private let heard = Heard()
    private let file = MicrophoneSelection(source: "file", applicationID: "com.example.app", path: "/tmp/test.wav")
    private let speech = MicrophoneSelection(source: "speech", applicationID: "com.example.app", text: "Hello")
    private let host = MicrophoneSelection(source: "host", applicationID: "com.example.app")

    init() throws {
        deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "simulation")
        controller = MicrophoneController(
            provider: provider, clock: clock, timestamp: { 42 },
            onEvent: { [timeline] _, event in timeline.events.withLock { $0.append(event) } },
            onHeard: { [heard] selection in heard.selections.withLock { $0.append(selection) } }
        )
    }

    private final class Timeline: Sendable {
        let events = Mutex<[MicrophoneEvent]>([])
    }

    private final class Heard: Sendable {
        let selections = Mutex<[MicrophoneSelection]>([])
    }

    @Test("A subscription replays the current state, reports capture times and keeps the source for the next recording")
    func lifecycle() async throws {
        try await withSession { access in
            let selected = try await controller.set(file, using: access)
            let selection = MicrophoneEvent(source: "file", kind: "selected", timestamp: 42, fileName: "test.wav")
            #expect(selected == snapshot(source: "file", history: [selection]))
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            #expect(await changes.next() == selected)

            await provider.emit(.started)
            let start = MicrophoneEvent(source: "file", kind: "started", timestamp: 42, fileName: "test.wav")
            #expect(await changes.next() == snapshot(source: "file", injecting: true, history: [selection, start]))

            await provider.emit(.finished(duration: 2.25))
            let end = MicrophoneEvent(source: "file", kind: "finished", timestamp: 42, duration: 2.25, fileName: "test.wav")
            // The file stays selected and plays again for the next recording.
            #expect(await changes.next() == snapshot(source: "file", history: [selection, start, end]))
            #expect(timeline.events.withLock { $0 } == [selection, start, end])

            await provider.emit(.started)
            #expect(await changes.next() == snapshot(source: "file", injecting: true, history: [selection, start, end, start]))
        }
    }

    @Test("Republishing sends observers the sources the device offers now")
    func republish() async {
        var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
        #expect(await changes.next()?.supportedSources == ["silence", "host", "file", "speech"])
        provider.driverLoaded.withLock { $0 = false }
        await controller.republish()
        #expect(await changes.next()?.supportedSources == ["host"])
    }

    @Test("An already active native stream is included in set without inventing a recording duration")
    func initialActivity() async throws {
        let native = RecordingMicrophoneProvider(native: true)
        let control = MicrophoneController(provider: native, clock: clock)
        await native.setActive()
        try await withSession { access in
            let initial = try await control.set(host, using: access)
            #expect(initial.injecting)
            #expect(initial.history.map(\.kind) == ["selected", "started"])
            var changes = await control.changes(deviceID: deviceID).makeAsyncIterator()
            #expect(await changes.next() == initial)
            clock.advance(by: 3_500_000_000)
            await native.emit(.finished(duration: nil))
            let idle = try #require(await changes.next())
            #expect(idle.history.map(\.kind) == ["selected", "started", "finished"])
            #expect(idle.history.last?.duration == nil)
            #expect(!idle.injecting)
            await native.emit(.failed)
            let external = try #require(await changes.next())
            #expect(external.source == "off")
            #expect(external.applicationID == nil)
            #expect(external.history.last?.kind == "failed")
        }
    }

    @Test("A failed first rollback remains visible and off retries it")
    func unresolvedRoute() async throws {
        let native = RecordingMicrophoneProvider(native: true)
        let control = MicrophoneController(provider: native)
        await native.failRollback()
        try await withSession { access in
            await #expect(throws: TrailError.self) { try await control.set(host, using: access) }
            let pending = await control.state(deviceID: deviceID)
            #expect(pending.source == "releasing")
            #expect(pending.pending)
            let result = try await control.set(.init(source: "off"), using: access)
            #expect(result.source == "off")
            #expect(!result.pending)
            #expect(await native.stopped == [deviceID])
        }
    }

    @Test("A lost simulator session cannot leave a phantom host selection")
    func sessionEnded() async throws {
        let native = RecordingMicrophoneProvider(native: true)
        let control = MicrophoneController(provider: native)
        try await withSession { access in
            _ = try await control.set(host, using: access)
            await native.failNext()
            await control.stop(deviceID: deviceID, endingSession: true)
            let state = await control.state(deviceID: deviceID)
            #expect(state.source == "off")
            #expect(!state.pending)
            #expect(state.history.last?.kind == "failed")
            #expect(await native.discarded == [deviceID])
        }
    }

    @Test("Levels are live only during capture and do not fill history")
    func liveLevels() async throws {
        try await withSession { access in
            _ = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.level(0.75))
            await provider.emit(.started)
            let events: [MicrophoneEvent] = [
                .init(source: "host", kind: "selected", timestamp: 42),
                .init(source: "host", kind: "started", timestamp: 42),
            ]
            #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events))
            await provider.emit(.level(.nan))
            for (sample, level) in [(-0.1, 0.0), (0.375, 0.375), (1.1, 1.0)] {
                await provider.emit(.level(sample))
                #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events, level: level))
            }
            await provider.emit(.finished(duration: 1))
            let end = MicrophoneEvent(source: "host", kind: "finished", timestamp: 42, duration: 1)
            #expect(await changes.next() == snapshot(source: "host", history: events + [end]))
        }
    }

    @Test("One Mac microphone selection serves two recordings and stays idle between them")
    func repeatHostCapture() async throws {
        try await withSession { access in
            let selected = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            #expect(await changes.next() == selected)
            var events = [MicrophoneEvent(source: "host", kind: "selected", timestamp: 42)]
            for duration in [1.0, 2.5] {
                await provider.emit(.started)
                events.append(.init(source: "host", kind: "started", timestamp: 42))
                #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events))
                await provider.emit(.finished(duration: duration))
                events.append(.init(source: "host", kind: "finished", timestamp: 42, duration: duration))
                #expect(await changes.next() == snapshot(source: "host", history: events))
            }
            let released = try await controller.set(.init(source: "off"), using: access)
            events.append(.init(source: "off", kind: "selected", timestamp: 42))
            #expect(released == snapshot(source: "off", app: nil, history: events))
            #expect(timeline.events.withLock { $0 } == events)
            #expect(await provider.selections == [host])
            #expect(await provider.stopped == [deviceID])
        }
    }

    @Test("A pause silences the meter and excludes paused time from the same recording")
    func hostPause() async throws {
        try await withSession { access in
            _ = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.started)
            let events: [MicrophoneEvent] = [
                .init(source: "host", kind: "selected", timestamp: 42),
                .init(source: "host", kind: "started", timestamp: 42),
            ]
            #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events))
            await provider.emit(.level(0.5))
            #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events, level: 0.5))
            clock.advance(by: 250_000_000)
            await provider.emit(.paused)
            #expect(await changes.next() == snapshot(source: "host", history: events, level: 0))
            clock.advance(by: 5_000_000_000)
            await provider.emit(.level(0.75))
            await provider.emit(.resumed)
            #expect(await changes.next() == snapshot(source: "host", injecting: true, history: events, level: 0))
            clock.advance(by: 500_000_000)
            await provider.emit(.paused)
            #expect(await changes.next() == snapshot(source: "host", history: events, level: 0))
            clock.advance(by: 1_000_000_000)
            let released = try await controller.set(.init(source: "off"), using: access)
            let history = events + [
                .init(source: "host", kind: "finished", timestamp: 42, duration: 0.75),
                .init(source: "off", kind: "selected", timestamp: 42),
            ]
            #expect(released == snapshot(source: "off", app: nil, history: history))
            #expect(timeline.events.withLock { $0 } == history)
        }
    }

    @Test("A failed Mac microphone capture falls back to silence")
    func hostFailure() async throws {
        try await withSession { access in
            _ = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.started)
            _ = await changes.next()
            clock.advance(by: 500_000_000)
            await provider.emit(.failed)
            #expect(await changes.next() == snapshot(source: "silence", history: [
                .init(source: "host", kind: "selected", timestamp: 42),
                .init(source: "host", kind: "started", timestamp: 42),
                .init(source: "host", kind: "failed", timestamp: 42, duration: 0.5),
            ]))
        }
    }

    @Test("Presets require a target app and a replayable selection")
    func presets() throws {
        #expect(try file.validatedForPreset() == file)
        #expect(try speech.validatedForPreset() == speech)
        #expect(throws: TrailError.self) { try host.validatedForPreset() }
        #expect(throws: TrailError.self) {
            try MicrophoneSelection(source: "speech", text: "Hello").validatedForPreset()
        }
        #expect(throws: TrailError.self) {
            try MicrophoneSelection(source: "file", applicationID: "com.example.app").validatedForPreset()
        }
    }

    @Test("Changing the source closes host capture and ignores a late producer callback")
    func replacement() async throws {
        try await withSession { access in
            _ = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.started)
            _ = await changes.next()
            clock.advance(by: 500_000_000)
            _ = try await controller.set(speech, using: access)
            _ = await changes.next()
            await provider.emit(.finished(duration: 9), at: 0)
            await provider.emit(.started, at: 1)
            let expected: [MicrophoneEvent] = [
                .init(source: "host", kind: "selected", timestamp: 42),
                .init(source: "host", kind: "started", timestamp: 42),
                .init(source: "host", kind: "finished", timestamp: 42, duration: 0.5),
                .init(source: "speech", kind: "selected", timestamp: 42, text: "Hello"),
                .init(source: "speech", kind: "started", timestamp: 42, text: "Hello"),
            ]
            #expect(await changes.next() == snapshot(source: "speech", injecting: true, history: expected))
            #expect(timeline.events.withLock { $0 } == expected)
        }
    }

    @Test("Silence can use the previously selected app")
    func implicitTarget() async throws {
        try await withSession { access in
            _ = try await controller.set(file, using: access)
            let result = try await controller.set(.init(source: "silence"), using: access)
            #expect(result == snapshot(source: "silence", history: [
                .init(source: "file", kind: "selected", timestamp: 42, fileName: "test.wav"),
                .init(source: "silence", kind: "selected", timestamp: 42),
            ]))
            #expect(await provider.selections == [file, .init(source: "silence", applicationID: "com.example.app")])
        }
    }

    @Test("Silence chosen during a recording does not report a capture it cannot finish")
    func silenceDuringRecording() async throws {
        await provider.setActive()
        try await withSession { access in
            let result = try await controller.set(.init(source: "silence", applicationID: "com.example.app"), using: access)
            #expect(!result.injecting)
            #expect(result.history.map(\.kind) == ["selected"])
        }
    }

    @Test("Turning simulation off releases the app and the provider exactly once")
    func turnOff() async throws {
        try await withSession { access in
            _ = try await controller.set(file, using: access)
            let result = try await controller.set(.init(source: "off"), using: access)
            #expect(result == snapshot(source: "off", app: nil, history: [
                .init(source: "file", kind: "selected", timestamp: 42, fileName: "test.wav"),
                .init(source: "off", kind: "selected", timestamp: 42),
            ]))
            let repeated = try await controller.set(.init(source: "off"), using: access)
            #expect(repeated == result)
            #expect(await provider.selections == [file])
            #expect(await provider.stopped == [deviceID])
        }
    }

    @Test("If the app cannot be released, capture stops and turning simulation off can be retried")
    func retryTurnOff() async throws {
        try await withSession { access in
            #expect(await controller.state(deviceID: deviceID) == snapshot(source: "off", app: nil, history: []))
            _ = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.started)
            _ = await changes.next()
            clock.advance(by: 500_000_000)
            await provider.failNext()
            await #expect(throws: RecordingMicrophoneProvider.Failure.unavailable) {
                try await controller.set(.init(source: "off"), using: access)
            }
            let events: [MicrophoneEvent] = [
                .init(source: "host", kind: "selected", timestamp: 42),
                .init(source: "host", kind: "started", timestamp: 42),
                .init(source: "host", kind: "finished", timestamp: 42, duration: 0.5),
                .init(source: "off", kind: "failed", timestamp: 42),
            ]
            #expect(await changes.next() == snapshot(source: "silence", history: events))
            let result = try await controller.set(.init(source: "off"), using: access)
            let released = events + [MicrophoneEvent(source: "off", kind: "selected", timestamp: 42)]
            #expect(result == snapshot(source: "off", app: nil, history: released))
            #expect(await changes.next() == result)
            #expect(timeline.events.withLock { $0 } == released)
            #expect(await provider.stopped == [deviceID, deviceID])
        }
    }

    @Test("A failed preparation preserves the previous selection and can be retried")
    func prepareFailure() async throws {
        try await withSession { access in
            let original = try await controller.set(file, using: access)
            await provider.failNext()
            await #expect(throws: RecordingMicrophoneProvider.Failure.unavailable) {
                try await controller.set(speech, using: access)
            }
            #expect(await controller.state(deviceID: deviceID) == original)
            _ = try await controller.set(speech, using: access)
            #expect(await provider.selections == [file, speech])
        }
    }

    @Test("A failed producer returns to silence")
    func producerFailure() async throws {
        try await withSession { access in
            _ = try await controller.set(speech, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.failed)
            #expect(await changes.next() == snapshot(source: "silence", history: [
                .init(source: "speech", kind: "selected", timestamp: 42, text: "Hello"),
                .init(source: "speech", kind: "failed", timestamp: 42, text: "Hello"),
            ]))
        }
    }

    @Test("An input chosen elsewhere turns the source off, not to silence")
    func released() async throws {
        try await withSession { access in
            _ = try await controller.set(file, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.released)
            #expect(await changes.next() == snapshot(source: "off", app: nil, history: [
                .init(source: "file", kind: "selected", timestamp: 42, fileName: "test.wav"),
                .init(source: "file", kind: "failed", timestamp: 42, fileName: "test.wav"),
            ]))
        }
    }

    @Test("Long utterances evict old entries before they can overflow the response")
    func historyBudget() async throws {
        try await withSession { access in
            // 256 four-byte characters fill 1 KiB per event, reaching the byte limit before the event limit.
            let utterance = String(repeating: "\u{1F600}", count: MicrophoneSelection.speechLimit)
            let choice = MicrophoneSelection(source: "speech", applicationID: "com.example.app", text: utterance)
            _ = try await controller.set(file, using: access)
            for _ in 0..<32 { _ = try await controller.set(choice, using: access) }
            let event = MicrophoneEvent(source: "speech", kind: "selected", timestamp: 42, text: utterance)
            let state = await controller.state(deviceID: deviceID)
            #expect(state.history == Array(repeating: event, count: 32))
        }
    }

    @Test("A choice made while another prepares replaces it, and only the newest reaches the provider")
    func newestWins() async throws {
        try await withSession { access in
            await provider.barrier.close()
            let first = Task { try await controller.set(file, using: access) }
            await provider.barrier.waitForArrivals(1)
            let state = try await controller.set(speech, using: access)
            await #expect(throws: TrailError(code: .cancelled, message: "A newer microphone choice replaced this one.")) {
                try await first.value
            }
            #expect(state.source == "speech")
            #expect(await provider.selections == [speech])
        }
    }

    @Test("The state carries the choice, its audio length, and the app hearing it joins its recent sources")
    func preparedAndHeard() async throws {
        try await withSession { access in
            _ = try await controller.set(speech, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await provider.emit(.prepared(duration: 2.5))
            let prepared = try #require(await changes.next())
            #expect(prepared.selection == speech)
            #expect(prepared.audioDuration == 2.5)
            #expect(heard.selections.withLock { $0 }.isEmpty)
            await provider.emit(.started)
            let state = try #require(await changes.next())
            #expect(state.injecting)
            #expect(state.selection == speech)
            #expect(state.audioDuration == 2.5)
            #expect(heard.selections.withLock { $0 } == [speech])

            let selectedHost = try await controller.set(host, using: access)
            #expect(await changes.next() == selectedHost)
            await provider.emit(.started, at: 1)
            #expect(await changes.next()?.injecting == true)
            #expect(heard.selections.withLock { $0 } == [speech], "The Mac's microphone never joins the recent sources.")
        }
    }

    @Test("The Mac's inputs show only where a host source is offered")
    func hostInputs() async throws {
        let state = await controller.state(deviceID: deviceID)
        #expect(state.inputs == [MicrophoneInput(id: "built-in", name: "Built-in")])
        #expect(state.defaultInput == "built-in")
        let emulator = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "TESTSERIAL01")
        #expect(await controller.state(deviceID: emulator).inputs.isEmpty)
    }

    @Test("Shutdown clears the app, stops the provider once and finishes observation")
    func shutdown() async throws {
        try await withSession { access in
            let selected = try await controller.set(host, using: access)
            var changes = await controller.changes(deviceID: deviceID).makeAsyncIterator()
            _ = await changes.next()
            await controller.shutdown()
            await controller.stop(deviceID: deviceID)
            #expect(await changes.next() == snapshot(source: "off", app: nil, history: selected.history))
            #expect(await changes.next() == nil)
            #expect(await provider.stopped == [deviceID])
            await #expect(throws: CancellationError.self) { try await controller.set(file, using: access) }
        }
    }

    @Test("Unavailable sources report why", arguments: [DeviceNamespace.iOSDevice, .androidDevice, .androidEmulator])
    func unsupported(_ namespace: DeviceNamespace) async throws {
        let other = try DeviceID(namespace: namespace, nativeIdentifier: "test")
        let expected = MicrophoneState(
            deviceID: other.rawValue,
            supportedSources: [],
            unsupportedReason: namespace == .androidEmulator ? "androidCaptureUnavailable" : "physicalDevice",
            source: "unsupported", injecting: false, pending: false, permission: "unavailable", history: []
        )
        #expect(await controller.state(deviceID: other) == expected)
    }

    @Test("Invalid selections never reach the permission gate", arguments: [
        MicrophoneSelection(source: "host"),
        MicrophoneSelection(source: "host", applicationID: "com.example.app", path: "/tmp/input.wav"),
        MicrophoneSelection(source: "host", applicationID: "com.example.app,other"),
        MicrophoneSelection(source: "file", applicationID: "com.example.app", path: "relative"),
        MicrophoneSelection(source: "speech", applicationID: "com.example.app", text: " "),
        MicrophoneSelection(source: "speech", applicationID: "com.example.app", text: String(repeating: "x", count: 257)),
        MicrophoneSelection(source: "file", applicationID: "com.example.app", path: "/tmp/a.wav", input: "built-in"),
        MicrophoneSelection(source: "host", applicationID: "com.example.app", input: ""),
    ])
    func invalid(_ selection: MicrophoneSelection) async throws {
        try await withSession { access in
            let error = await #expect(throws: TrailError.self) { try await controller.set(selection, using: access) }
            #expect(error?.code == .invalidArgument)
            #expect(await provider.selections == [])
        }
    }

    private func snapshot(
        source: String,
        app: String? = "com.example.app",
        injecting: Bool = false,
        history: [MicrophoneEvent],
        level: Double? = nil
    ) -> MicrophoneState {
        let selection: MicrophoneSelection? = switch source {
        case "off": nil
        case "file": file
        case "speech": speech
        default: MicrophoneSelection(source: source, applicationID: app)
        }
        return MicrophoneState(
            deviceID: deviceID.rawValue, supportedSources: provider.supportedSources(for: deviceID),
            source: source, applicationID: app, injecting: injecting, pending: false,
            permission: provider.permission, history: history, level: level, selection: selection,
            inputs: provider.hostInputs, defaultInput: provider.defaultHostInput
        )
    }

    private func withSession(_ body: (DeviceSessionAccess) async throws -> Void) async throws {
        let device = try DeviceDescriptor(
            deviceID: deviceID, platform: .iOS, environment: .simulator,
            name: "Example", runtime: "test", observedState: .started,
            bootIdentity: "boot", observedMonotonicNanoseconds: 1
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "test", adapters: [FakeSessionAdapter(namespace: .iOSSimulator, devices: [device])],
            clock: clock, idGenerator: FakeIDGenerator()
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test, clientInstanceID: "example", operation: "tools.microphone", correlationID: "test"
        )
        try await closingOnExit({
            await controller.shutdown()
            _ = await runtime.shutdown()
        }) {
            try await runtime.withSessionHandle(deviceID: deviceID, owner: owner) { try await body($0.access) }
        }
    }
}

private actor RecordingMicrophoneProvider: MicrophoneProvider {
    enum Failure: Error { case unavailable }
    nonisolated let permission: String
    private var rollbackFailure = false
    private var initiallyActive = false
    private(set) var discarded: [DeviceID] = []

    init(native: Bool = false) {
        permission = native ? "managedBySimulator" : "notDetermined"
    }

    func failRollback() { rollbackFailure = true }
    func setActive() { initiallyActive = true }
    func discard(deviceID: DeviceID) async { discarded.append(deviceID) }

    let barrier = FakeStageBarrier()
    private var callbacks: [@Sendable (MicrophoneProviderEvent) -> Void] = []
    private var failing = false
    private(set) var selections: [MicrophoneSelection] = []
    private(set) var stopped: [DeviceID] = []

    nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        guard deviceID.namespace != .androidEmulator else { return [] }
        guard permission != "managedBySimulator", driverLoaded.withLock({ $0 }) else { return ["host"] }
        return ["silence", "host", "file", "speech"]
    }

    /// Whether the virtual input for file, speech and silence is loaded.
    nonisolated let driverLoaded = Mutex(true)

    nonisolated var hostInputs: [MicrophoneInput] { [MicrophoneInput(id: "built-in", name: "Built-in")] }
    nonisolated var defaultHostInput: String? { "built-in" }

    func failNext() { failing = true }

    func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        // A blocked preparation can finish only after the controller cancels it.
        await withTaskCancellationHandler {
            await barrier.arriveAndWait()
        } onCancel: { [barrier] in
            Task { await barrier.open() }
        }
        try Task.checkCancellation()
        if failing {
            failing = false
            throw Failure.unavailable
        }
        if rollbackFailure {
            throw TrailError(code: .actionOutcomeUnknown, message: "Could not restore the input.")
        }
        if initiallyActive { onEvent(.started) }
        selections.append(selection)
        callbacks.append(onEvent)
    }

    func emit(_ event: MicrophoneProviderEvent, at index: Int = 0) { callbacks[index](event) }

    func stop(deviceID: DeviceID) async throws {
        stopped.append(deviceID)
        if failing {
            failing = false
            throw Failure.unavailable
        }
    }
}
