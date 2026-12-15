import AVFoundation
import Foundation
import Observation
import TrailClient
import TrailLogging

/// A microphone source the tab offers: the daemon's source names, in the picker's order.
enum DesktopMicrophoneSource: String, CaseIterable, Hashable, Sendable {
    case speech
    case file
    case silence
    case host

    /// Sources that play through Trail Microphone and need it installed.
    var needsDriver: Bool { self != .host }
}

/// The languages the Mac can speak, and the one speech starts in.
enum DesktopSpeechLanguage {
    /// BCP 47 codes of the installed voices' languages.
    static func available() -> [String] {
        Array(Set(AVSpeechSynthesisVoice.speechVoices().map(\.language))).sorted()
    }

    /// Trail's own language, as the language of the voice the Mac would use for it.
    static var trailDefault: String? {
        let preferred = Bundle.main.preferredLocalizations.first ?? "en"
        // Voices name Chinese by region, not by script.
        let language = preferred == "zh-Hans" ? "zh-CN" : preferred
        return AVSpeechSynthesisVoice(language: language)?.language
    }
}

/// What the person is preparing in the tab before using it: one source with its own fields.
struct DesktopMicrophoneDraft: Equatable, Sendable {
    var source: DesktopMicrophoneSource = .speech
    var text = ""
    /// The speech's language; nil leaves it to the Mac's default voice.
    var language: String?
    var fileURL: URL?
    var loop = false

    /// The selection for `applicationID`, or nil while a required field is empty.
    func selection(applicationID: String) -> MicrophoneSelection? {
        switch source {
        case .speech:
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return MicrophoneSelection(source: "speech", applicationID: applicationID, text: text, language: language)
        case .file:
            guard let fileURL else { return nil }
            return MicrophoneSelection(source: "file", applicationID: applicationID, path: fileURL.path, loop: loop)
        case .silence, .host:
            return MicrophoneSelection(source: source.rawValue, applicationID: applicationID)
        }
    }

    /// Only files and speech can be saved.
    var canSave: Bool { source == .speech || source == .file }

    init(language: String? = DesktopSpeechLanguage.trailDefault) {
        self.language = language
    }

    init(_ selection: MicrophoneSelection, defaultLanguage: String? = DesktopSpeechLanguage.trailDefault) {
        source = DesktopMicrophoneSource(rawValue: selection.source) ?? .speech
        text = selection.text ?? ""
        language = selection.language ?? defaultLanguage
        fileURL = selection.path.map { URL(fileURLWithPath: $0) }
        loop = selection.loop ?? false
    }
}

/// The Microphone tab's controller. It follows the `microphone` topic of the device and the
/// `microphonePresets` topic of the selected app: each delivers a snapshot on subscribe and every
/// later change, whoever made it (CLI, MCP, another window). Actions only send; the result arrives
/// through the topics.
@MainActor
@Observable
final class MicrophoneController {
    private(set) var presentationState: LocationPresentationState = .inactive
    /// The device's microphone as last observed.
    private(set) var state: MicrophoneState?
    /// The selected app's saved sources, newest first as the daemon keeps them.
    private(set) var presets: [MicrophonePreset] = []
    private(set) var isReconnecting = false
    private(set) var pendingActions = 0
    private(set) var isInstallingDriver = false
    /// The last action's error. Cleared by `dismissError()` and by the next action.
    var presentedError: PresentationError?
    var draft = DesktopMicrophoneDraft()
    /// The draft this window last used.
    private(set) var usedDraft: DesktopMicrophoneDraft?

    let deviceID: String
    private(set) var applicationID: String?

    private let service: any DesktopMicrophoneServicing
    private var followTasks: [Task<Void, Never>] = []
    private var lifecycleRevision: UInt64 = 0

    init(deviceID: String, service: any DesktopMicrophoneServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    // MARK: Derived

    var isBusy: Bool { pendingActions > 0 || isInstallingDriver }

    /// The sources the device offers now, in the picker's order.
    var offeredSources: [DesktopMicrophoneSource] {
        let supported = Set(state?.supportedSources ?? [])
        return DesktopMicrophoneSource.allCases.filter { supported.contains($0.rawValue) }
    }

    /// Files, speech and silence need Trail Microphone, and the device offers none of them.
    var needsDriver: Bool {
        guard let state, state.unsupportedReason == nil else { return false }
        return !state.supportedSources.contains(DesktopMicrophoneSource.speech.rawValue)
    }

    /// The source playing for the selected app, or nil when the microphone is off or follows
    /// another app.
    var activeSource: DesktopMicrophoneSource? {
        guard let state, state.applicationID == applicationID else { return nil }
        return DesktopMicrophoneSource(rawValue: state.source)
    }

    /// The device's source follows an app other than the selected one.
    var followsOtherApplication: String? {
        guard let state, let other = state.applicationID, other != applicationID,
              DesktopMicrophoneSource(rawValue: state.source) != nil else { return nil }
        return other
    }

    var isRecording: Bool { activeSource != nil && state?.injecting == true }

    /// What the Mac can play along while the app records: speech or a file this window chose and
    /// the device still uses. A source an agent chose is never played on the Mac.
    var playedAlong: DesktopMicrophoneDraft? {
        guard isRecording, let used = usedDraft, activeSource == used.source,
              let selected = state?.history.last(where: { $0.kind == "selected" }), selected.source == used.source.rawValue
        else { return nil }
        switch used.source {
        case .speech:
            return selected.text == used.text.trimmingCharacters(in: .whitespacesAndNewlines) ? used : nil
        case .file:
            return selected.fileName != nil && selected.fileName == used.fileURL?.lastPathComponent ? used : nil
        case .silence, .host:
            return nil
        }
    }

    var canUse: Bool {
        guard !isBusy, let applicationID, offeredSources.contains(draft.source) else { return false }
        return draft.selection(applicationID: applicationID) != nil
    }

    // MARK: Lifecycle

    /// Follows the device and the app's saved sources; a new app replaces the old subscription.
    func activate(applicationID: String?) async {
        guard presentationState == .inactive || applicationID != self.applicationID else { return }
        await cancelFollows()
        if applicationID != self.applicationID {
            draft = DesktopMicrophoneDraft()
            presets = []
        }
        self.applicationID = applicationID
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        presentationState = .loading
        presentedError = nil
        let service = self.service
        let microphone = await service.observeMicrophone(deviceID: deviceID)
        let saved = if let applicationID { await service.observeMicrophonePresets(applicationID: applicationID) } else {
            AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error> { $0.finish() }
        }
        guard revision == lifecycleRevision else { return }
        followTasks = [
            follow(microphone, name: "microphone") { controller, state in
                controller.state = state
                controller.presentationState = .ready
            },
            follow(saved, name: "microphonePresets") { controller, collection in
                guard collection.applicationID == controller.applicationID else { return }
                controller.presets = collection.presets
            },
        ]
    }

    func deactivate() async {
        await cancelFollows()
        presentationState = .inactive
        presentedError = nil
    }

    /// Device removed or workspace closed: forgets everything.
    func stop() async {
        await deactivate()
        state = nil
        presets = []
        applicationID = nil
        draft = DesktopMicrophoneDraft()
        usedDraft = nil
        isReconnecting = false
    }

    func dismissError() { presentedError = nil }

    // MARK: Actions

    /// Plays the draft into the selected app's next recordings.
    func use() {
        guard let applicationID, let selection = draft.selection(applicationID: applicationID) else { return }
        usedDraft = draft
        perform("set") { service, deviceID in try await service.setMicrophone(selection, deviceID: deviceID) }
    }

    /// Loads a saved source into the draft and plays it.
    func use(_ preset: MicrophonePreset) {
        draft = DesktopMicrophoneDraft(preset.selection)
        use()
    }

    func edit(_ preset: MicrophonePreset) {
        draft = DesktopMicrophoneDraft(preset.selection)
    }

    /// Gives the simulator its own input back.
    func turnOff() {
        let selection = MicrophoneSelection(source: "off")
        perform("off") { service, deviceID in try await service.setMicrophone(selection, deviceID: deviceID) }
    }

    func save(name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, draft.canSave, let applicationID,
              let selection = draft.selection(applicationID: applicationID) else { return }
        let preset = MicrophonePreset(name: name, selection: selection)
        perform("save_preset") { service, _ in try await service.saveMicrophonePreset(preset) }
    }

    func delete(_ preset: MicrophonePreset) {
        guard let applicationID else { return }
        perform("delete_preset") { service, _ in
            try await service.deleteMicrophonePreset(id: preset.id, applicationID: applicationID)
        }
    }

    /// Installs Trail Microphone. macOS asks for an administrator password; the person confirmed
    /// that in the tab first. The `microphone` topic reports the new sources.
    func installDriver() {
        guard !isInstallingDriver else { return }
        presentedError = nil
        isInstallingDriver = true
        let service = self.service
        Task { [weak self] in
            do {
                try await service.installMicrophoneDriver()
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone driver install cancelled")
            } catch {
                DesktopLog.application.error("Microphone driver install failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
            self?.isInstallingDriver = false
        }
    }

    // MARK: Internals

    private func perform(
        _ name: StaticString,
        _ operation: @escaping @Sendable (any DesktopMicrophoneServicing, String) async throws -> Void
    ) {
        presentedError = nil
        pendingActions += 1
        let service = self.service
        let deviceID = self.deviceID
        Task { [weak self] in
            do {
                try await operation(service, deviceID)
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone action cancelled action=\(name, privacy: .public)")
            } catch {
                DesktopLog.application.error("Microphone action failed action=\(name, privacy: .public) code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
            self?.pendingActions -= 1
        }
    }

    private func follow<Value: Sendable>(
        _ stream: AsyncThrowingStream<DesktopObserved<Value>, any Error>,
        name: StaticString,
        adopt: @escaping @MainActor (MicrophoneController, Value) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await observed in stream {
                    guard let self else { return }
                    switch observed {
                    case let .value(value):
                        isReconnecting = false
                        adopt(self, value)
                    case let .stale(error):
                        isReconnecting = true
                        DesktopLog.application.debug("Microphone follow is reconnecting topic=\(name, privacy: .public) code=\(error: error)")
                    case .current:
                        isReconnecting = false
                    case .gap:
                        DesktopLog.application.debug("Microphone follow gap topic=\(name, privacy: .public)")
                    }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone follow cancelled topic=\(name, privacy: .public)")
            } catch {
                DesktopLog.application.error("Microphone follow ended topic=\(name, privacy: .public) code=\(error: error)")
                self?.presentationState = .failed(PresentationError.map(error))
            }
        }
    }

    private func cancelFollows() async {
        lifecycleRevision &+= 1
        let tasks = followTasks
        followTasks = []
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }
}
