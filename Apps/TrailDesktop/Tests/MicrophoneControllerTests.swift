import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Microphone tab", .timeLimit(.minutes(1)))
@MainActor
struct MicrophoneControllerTests {
    private static let app = "com.example.app"

    @Test("A fixed input follows the app recorder without offering host controls")
    func fixedInstanceInput() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service, isInstance: true)
        await controller.activate(applicationID: Self.app)
        func update(recording: Bool, completed: Int64) {
            service.send(MicrophoneState(
                deviceID: "device", supportedSources: [], source: "testSignal", applicationID: Self.app,
                injecting: recording, completedRecordings: completed, pending: false,
                permission: "unavailable", history: []
            ))
        }
        update(recording: true, completed: 0)
        try await waitUntil { controller.isRecording }
        #expect(controller.offeredSources.isEmpty)
        #expect(controller.isSimulating)
        #expect(controller.meteredInput == nil)
        controller.setSimulating(false)
        controller.turnOff()
        controller.apply(force: true)
        update(recording: false, completed: 1)
        try await waitUntil { controller.state?.completedRecordings == 1 }
        #expect(!controller.isRecording)
        #expect(controller.pendingSimulating == nil)
        #expect(service.sets.isEmpty)
        #expect(service.confirmations.isEmpty)
        await controller.stop()
    }

    @Test("A draft becomes a selection only with the fields its source needs")
    func draftSelection() {
        var draft = DesktopMicrophoneDraft(language: "en-US")
        draft.text = "  "
        #expect(draft.selection(applicationID: Self.app) == nil)
        draft.text = " Hello "
        #expect(draft.selection(applicationID: Self.app)
            == MicrophoneSelection(source: "speech", applicationID: Self.app, text: "Hello", language: "en-US"))
        // A saved source without a language speaks in the default one.
        #expect(DesktopMicrophoneDraft(MicrophoneSelection(source: "speech", text: "Oi"), defaultLanguage: "pt-BR").language
            == "pt-BR")

        draft.source = .file
        #expect(draft.selection(applicationID: Self.app) == nil)
        draft.fileURL = URL(fileURLWithPath: "/tmp/test.wav")
        draft.loop = true
        #expect(draft.selection(applicationID: Self.app)
            == MicrophoneSelection(source: "file", applicationID: Self.app, path: "/tmp/test.wav", loop: true))

        draft.source = .silence
        #expect(draft.selection(applicationID: Self.app) == MicrophoneSelection(source: "silence", applicationID: Self.app))
        #expect(!draft.canSave)
    }

    @Test("A saved source loads back into the draft")
    func draftFromPreset() {
        let selection = MicrophoneSelection(source: "file", applicationID: Self.app, path: "/tmp/a.wav", loop: true)
        let draft = DesktopMicrophoneDraft(selection)
        #expect(draft.source == .file)
        #expect(draft.fileURL?.path == "/tmp/a.wav")
        #expect(draft.loop)
        #expect(draft.selection(applicationID: Self.app) == selection)
    }

    @Test("The tab follows the observed state: driver missing, active source and another app")
    func observedState() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)

        service.send(state(sources: [], unsupportedReason: "driverRequired"))
        try await waitUntil { controller.presentationState == .ready }
        #expect(controller.needsDriver)
        #expect(controller.offeredSources.isEmpty)

        service.send(state(sources: ["host", "file", "speech", "silence"], source: "speech", app: Self.app, injecting: true))
        try await waitUntil { controller.activeSource == .speech }
        #expect(!controller.needsDriver)
        #expect(controller.isRecording)
        #expect(controller.offeredSources == [.speech, .file, .host])

        service.send(state(sources: ["host", "file", "speech", "silence"], source: "file", app: "com.example.other"))
        try await waitUntil { controller.followsOtherApplication == "com.example.other" }
        #expect(controller.activeSource == nil)
        await controller.stop()
    }

    @Test("The switch plays silence until the draft is complete, and a newer choice waits for the one on its way")
    func appliesAtOnce() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        service.send(state(sources: ["file", "speech", "silence"]))
        try await waitUntil { controller.presentationState == .ready }
        #expect(controller.offeredSources == [.speech, .file], "Silence is never a choice in the picker.")

        // Off: changing the draft sends nothing.
        controller.draft.text = "Hi"
        controller.apply()
        #expect(service.sets.isEmpty)

        var sent = service.setEvents.makeAsyncIterator()
        service.holdsSets = true
        controller.draft.text = ""
        controller.setSimulating(true)
        #expect(await sent.next()?.source == "silence")

        controller.draft.text = "Hi"
        controller.apply()
        controller.draft.text = "Hello"
        controller.apply()
        service.holdsSets = false
        service.release()
        #expect(await sent.next()?.text == "Hello", "Only the newest waiting choice goes out.")
        try await waitUntil { !controller.isApplying }
        #expect(service.sets.count == 2, "Nothing else went out while a choice was on its way.")
        await controller.stop()
    }

    @Test("Platforms sends the simulators shown at confirmation even if the live list changes")
    func confirmedSimulators() async throws {
        let service = FakeMicrophoneService()
        let first = MicrophoneDriverState.Simulator(deviceID: "first", name: "iPhone")
        let other = MicrophoneDriverState.Simulator(deviceID: "other", name: "iPhone")
        service.driverBeforeChange = .init(status: .outdated, openSimulators: [first])
        let controller = MicrophoneDriverController(service: service)
        await controller.follow()
        controller.confirmChange()
        service.driverBeforeChange = .init(status: .outdated, openSimulators: [first, other])
        await controller.follow()
        #expect(controller.state?.openSimulators == [first, other])
        #expect(controller.openSimulatorNames == [first.name])
        controller.perform(.update, restartSimulators: true)
        try await waitUntil { !controller.isWorking }
        #expect(service.confirmations == [["first"]])
    }

    @Test("After an install that restarts the simulator, the switch turns on once its sources arrive")
    func turnsOnAfterRestart() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        service.send(state(sources: [], unsupportedReason: "driverRequired"))
        try await waitUntil { controller.needsDriver }

        var sent = service.setEvents.makeAsyncIterator()
        service.driverBeforeChange = .init(status: .missing, openSimulators: [.init(deviceID: "device", name: "iPhone")])
        controller.setSimulating(true)
        try await waitUntil { controller.driverChange != nil }
        controller.installDriverAndSimulate(restartSimulators: true)
        try await waitUntil { !controller.isInstallingDriver }
        #expect(service.confirmations == [["device"]])
        #expect(controller.pendingSimulating == true, "The switch keeps its intent while the simulator boots.")

        service.send(state(sources: ["file", "speech", "silence"]))
        #expect(await sent.next()?.source == "silence")
        await controller.stop()
    }

    @Test("After an install that leaves the simulator without sound, the switch goes back off at once")
    func staysOffWithoutSound() async throws {
        let service = FakeMicrophoneService()
        service.driverAfterChange = MicrophoneDriverState(
            status: .installed,
            simulatorsWithoutSound: [.init(deviceID: "device", name: "iPhone")]
        )
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        service.send(state(sources: [], unsupportedReason: "driverRequired"))
        try await waitUntil { controller.needsDriver }

        controller.installDriverAndSimulate(restartSimulators: false)
        try await waitUntil { !controller.isInstallingDriver }
        #expect(controller.pendingSimulating == nil)
        #expect(controller.presentedError == nil)
        #expect(service.sets.isEmpty)
        await controller.stop()
    }

    @Test("A source chosen elsewhere shows in the picker once, without being sent again")
    func adoptsChoiceFromElsewhere() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        let selected = MicrophoneSelection(source: "speech", applicationID: Self.app, text: "Hi", language: "en-US")
        service.send(state(sources: ["file", "speech", "silence", "host"], source: "speech", app: Self.app, selection: selected))
        try await waitUntil { controller.draft.text == "Hi" }
        #expect(controller.draft.source == .speech)
        controller.apply()
        #expect(service.sets.isEmpty, "The adopted choice is already what the app hears.")

        // The person edits; a later update of the same choice leaves the edit alone.
        controller.draft.source = .host
        service.send(state(sources: ["file", "speech", "silence", "host"], source: "speech", app: Self.app, injecting: true, selection: selected))
        try await waitUntil { controller.isRecording }
        #expect(controller.draft.source == .host)
        await controller.stop()
    }

    @Test("Only speech this window chose, still the device's source, plays along on the Mac")
    func playedAlong() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        let sources = ["host", "file", "speech", "silence"]
        func selected(_ text: String) -> MicrophoneSelection {
            MicrophoneSelection(source: "speech", applicationID: Self.app, text: text, language: "en-US")
        }

        // An agent's choice: this window used nothing.
        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: true, selection: selected("Hi")))
        try await waitUntil { controller.isRecording }
        #expect(controller.playedAlong == nil)

        controller.draft = DesktopMicrophoneDraft(language: "en-US")
        controller.draft.text = "Hi"
        // The same text, now chosen in this window.
        controller.setSimulating(true)
        #expect(controller.playedAlong == controller.draft)

        // Replaced by other text from elsewhere.
        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: true, selection: selected("Bye")))
        try await waitUntil { controller.playedAlong == nil }

        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: false, selection: selected("Hi")))
        try await waitUntil { !controller.isRecording }
        #expect(controller.playedAlong == nil)
        await controller.stop()
    }

    private func state(
        sources: [String],
        unsupportedReason: String? = nil,
        source: String = "off",
        app: String? = nil,
        injecting: Bool = false,
        history: [MicrophoneEvent] = [],
        selection: MicrophoneSelection? = nil
    ) -> MicrophoneState {
        MicrophoneState(
            deviceID: "device",
            supportedSources: sources,
            unsupportedReason: unsupportedReason,
            source: source,
            applicationID: app,
            injecting: injecting,
            pending: false,
            permission: "notDetermined",
            history: history,
            selection: selection
        )
    }

    /// Waits for the controller's observed state to satisfy `condition`; the suite's time limit
    /// fails a wait that never ends.
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for await met in Observations({ condition() }) where met { return }
    }
}

private final class FakeMicrophoneService: DesktopMicrophoneServicing, @unchecked Sendable {
    private let stream: AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error>
    private let continuation: AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error>.Continuation

    init() {
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func send(_ state: MicrophoneState) {
        continuation.yield(.value(state))
    }

    func observeMicrophone(deviceID: String) async -> AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error> {
        stream
    }

    func observeMicrophonePresets(
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error> {
        AsyncThrowingStream { $0.yield(.value(MicrophonePresetCollection(applicationID: applicationID, presets: []))) }
    }

    var driverBeforeChange = MicrophoneDriverState(status: .missing)
    private var recordedConfirmations: [[String]] = []
    var confirmations: [[String]] { lock.withLock { recordedConfirmations } }

    func microphoneDriver() async throws -> MicrophoneDriverState { driverBeforeChange }

    func microphoneDriverChanges() async -> AsyncThrowingStream<DesktopObserved<MicrophoneDriverState>, any Error> {
        AsyncThrowingStream {
            $0.yield(.value(driverBeforeChange))
            $0.finish()
        }
    }

    /// What a driver change answers; set it before the change.
    var driverAfterChange = MicrophoneDriverState(status: .installed)

    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]
    ) async throws -> MicrophoneDriverState {
        lock.withLock { recordedConfirmations.append(confirmedSimulatorIDs) }
        return driverAfterChange
    }

    private let lock = NSLock()
    private var recorded: [MicrophoneSelection] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding = false

    /// While true, a set is recorded and then waits for `release()`; turn it off before releasing.
    var holdsSets: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }

    var sets: [MicrophoneSelection] { lock.withLock { recorded } }
    /// Each set as it arrives.
    let (setEvents, setSink) = AsyncStream<MicrophoneSelection>.makeStream()

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws {
        let hold = lock.withLock {
            recorded.append(selection)
            return holding
        }
        setSink.yield(selection)
        guard hold else { return }
        // A release that came first (holding already off) lets it through at once.
        await withCheckedContinuation { continuation in
            let wait = lock.withLock {
                if holding { held.append(continuation) }
                return holding
            }
            if !wait { continuation.resume() }
        }
    }

    func release() {
        let waiting = lock.withLock {
            defer { held = [] }
            return held
        }
        waiting.forEach { $0.resume() }
    }
}
