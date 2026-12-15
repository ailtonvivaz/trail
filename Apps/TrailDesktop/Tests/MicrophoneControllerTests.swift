import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Microphone tab", .timeLimit(.minutes(1)))
@MainActor
struct MicrophoneControllerTests {
    private static let app = "com.example.app"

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
        #expect(controller.offeredSources == [.speech, .file, .silence, .host])

        service.send(state(sources: ["host", "file", "speech", "silence"], source: "file", app: "com.example.other"))
        try await waitUntil { controller.followsOtherApplication == "com.example.other" }
        #expect(controller.activeSource == nil)
        await controller.stop()
    }

    @Test("Only speech this window chose, still the device's source, plays along on the Mac")
    func playedAlong() async throws {
        let service = FakeMicrophoneService()
        let controller = MicrophoneController(deviceID: "device", service: service)
        await controller.activate(applicationID: Self.app)
        let sources = ["host", "file", "speech", "silence"]
        func selected(_ text: String) -> [MicrophoneEvent] {
            [MicrophoneEvent(source: "speech", kind: "selected", timestamp: 1, duration: nil, text: text, fileName: nil)]
        }

        // An agent's choice: this window used nothing.
        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: true, history: selected("Hi")))
        try await waitUntil { controller.isRecording }
        #expect(controller.playedAlong == nil)

        controller.draft = DesktopMicrophoneDraft(language: "en-US")
        controller.draft.text = "Hi"
        controller.use()
        #expect(controller.playedAlong == controller.draft)

        // Replaced by other text from elsewhere.
        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: true, history: selected("Bye")))
        try await waitUntil { controller.playedAlong == nil }

        service.send(state(sources: sources, source: "speech", app: Self.app, injecting: false, history: selected("Hi")))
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
        history: [MicrophoneEvent] = []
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
            history: history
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
}
