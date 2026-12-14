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

        service.send(state(sources: ["host"]))
        try await waitUntil { controller.presentationState == .ready }
        #expect(controller.needsDriver)
        #expect(controller.offeredSources == [.host])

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

    private func state(
        sources: [String],
        source: String = "off",
        app: String? = nil,
        injecting: Bool = false
    ) -> MicrophoneState {
        MicrophoneState(
            deviceID: "device",
            supportedSources: sources,
            source: source,
            applicationID: app,
            injecting: injecting,
            pending: false,
            permission: "managedBySimulator",
            history: []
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
