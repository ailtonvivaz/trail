import AVFoundation
import Foundation
import Observation
import TrailClient
import TrailLogging

/// A microphone source: the daemon's source names, in the picker's order.
enum DesktopMicrophoneSource: String, CaseIterable, Hashable, Sendable {
    case speech
    case file
    case silence
    case host

    /// What the picker offers. Silence is what the switch gives before a source is complete,
    /// never a choice of its own.
    static let picked: [DesktopMicrophoneSource] = [.speech, .file, .host]
}

/// The most text speech plays.
let microphoneSpeechLimit = 256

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
    /// For the Mac's microphone, the input by ID; nil follows the Mac's default input.
    var input: String?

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
        case .host:
            return MicrophoneSelection(source: "host", applicationID: applicationID, input: input)
        case .silence:
            return MicrophoneSelection(source: "silence", applicationID: applicationID)
        }
    }

    /// Only files and speech can be saved.
    var canSave: Bool { source == .speech || source == .file }

    /// Has what its source needs: text for speech, a file for a file.
    var isComplete: Bool { selection(applicationID: "") != nil }

    init(language: String? = DesktopSpeechLanguage.trailDefault) {
        self.language = language
    }

    init(_ selection: MicrophoneSelection, defaultLanguage: String? = DesktopSpeechLanguage.trailDefault) {
        source = DesktopMicrophoneSource(rawValue: selection.source) ?? .speech
        text = selection.text ?? ""
        language = selection.language ?? defaultLanguage
        fileURL = selection.path.map { URL(fileURLWithPath: $0) }
        loop = selection.loop ?? false
        input = selection.input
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
    /// The selected app's pinned sources and the ones it heard most recently, as the daemon keeps them.
    private(set) var presets: [MicrophonePreset] = []
    private(set) var isReconnecting = false
    private(set) var pendingActions = 0
    private(set) var isInstallingDriver = false
    /// The last action's error. Cleared by `dismissError()` and by the next action.
    var presentedError: PresentationError?
    var draft = DesktopMicrophoneDraft()
    /// The draft this window last used.
    private(set) var usedDraft: DesktopMicrophoneDraft?
    /// A choice on its way to the daemon; a newer one waits for it.
    private(set) var isApplying = false
    /// The value the person moved the switch to, while the daemon applies it; nil when nothing is pending.
    private(set) var pendingSimulating: Bool?
    /// Turning the switch on without Trail Microphone asks first: installing it needs an
    /// administrator password and interrupts the Mac's sound.
    var driverChange: MicrophoneDriverChange?
    /// The simulators open when the confirmation was prepared; they lose sound with the change.
    private var confirmationSimulators: [MicrophoneDriverState.Simulator] = []
    var driverOpenSimulators: [String] { confirmationSimulators.map(\.name) }
    /// Installed, but Core Audio has not loaded it yet (a restart of the Mac may be needed).
    private(set) var driverNotLoaded = false
    /// The switch turns on once the installed driver shows up in the state.
    private var simulateWhenDriverLoads = false
    /// The open simulators are being read for the install confirmation; another turn of the switch waits.
    private var isReadingDriver = false
    private var applyAgain = false
    /// The draft as taken from a source chosen elsewhere; applying it again would only repeat it.
    private var adoptedDraft: DesktopMicrophoneDraft?
    /// The choice last adopted, so a later state update never undoes what the person typed since.
    private var adoptedChoice: MicrophoneSelection?

    let deviceID: String
    let isInstance: Bool
    private(set) var applicationID: String?

    private let service: any DesktopMicrophoneServicing
    private var followTasks: [Task<Void, Never>] = []
    private var lifecycleRevision: UInt64 = 0

    init(deviceID: String, service: any DesktopMicrophoneServicing, isInstance: Bool = false) {
        self.isInstance = isInstance
        self.deviceID = deviceID
        self.service = service
    }

    // MARK: Derived

    var isBusy: Bool { pendingActions > 0 || isInstallingDriver }

    /// The sources the device offers now, in the picker's order.
    var offeredSources: [DesktopMicrophoneSource] {
        let supported = Set(state?.supportedSources ?? [])
        return DesktopMicrophoneSource.picked.filter { supported.contains($0.rawValue) }
    }

    /// The switch: on while a source follows the selected app.
    var isSimulating: Bool {
        if isInstance { return state?.source == "testSignal" && state?.applicationID == applicationID }
        return activeSource != nil
    }

    /// Speech this window chose is being prepared (the first one of a daemon run takes about a second).
    var isPreparingSpeech: Bool { isApplying && usedDraft?.source == .speech && usedDraft?.isComplete == true }

    /// The simulator lost its sound when the Mac's sound restarted; it offers no source until it restarts.
    var needsRestart: Bool { state?.unsupportedReason == "restartRequired" }

    /// Every source plays through Trail Microphone, and it is not installed.
    var needsDriver: Bool { state?.unsupportedReason == "driverRequired" }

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

    var isRecording: Bool {
        if isInstance {
            return state?.source == "testSignal" && state?.applicationID == applicationID && state?.injecting == true
        }
        return activeSource != nil && state?.injecting == true
    }

    /// The source the app hears is the one this window chose last, not one from an agent, the CLI
    /// or another window.
    var isChosenHere: Bool {
        guard activeSource != nil, let used = usedDraft, let applicationID, let current = state?.selection else { return false }
        // An incomplete draft plays silence.
        let expected = used.selection(applicationID: applicationID)
            ?? MicrophoneSelection(source: DesktopMicrophoneSource.silence.rawValue, applicationID: applicationID)
        return current == expected
    }

    /// Recent and pinned sources: pinned first, then the most recently heard.
    var recents: [MicrophonePreset] {
        presets.filter(\.pinned) + presets.filter { !$0.pinned }.sorted { ($0.usedAt ?? 0) > ($1.usedAt ?? 0) }
    }

    /// The Mac's inputs the Microphone source can play.
    var inputs: [MicrophoneInput] { state?.inputs ?? [] }

    /// The name of the input the Mac uses by default.
    var defaultInputName: String? {
        guard let id = state?.defaultInput else { return nil }
        return inputs.first { $0.id == id }?.name
    }

    /// The input the Level row measures: the Microphone source the app hears, once the Mac granted
    /// access. Shown while the tab is, the app recording or not, as System Settings' Sound input does.
    struct MeteredInput: Hashable {
        let id: String?
    }

    var meteredInput: MeteredInput? {
        guard activeSource == .host, draft.source == .host, state?.permission == "authorized" else { return nil }
        return MeteredInput(id: state?.selection?.input)
    }

    /// The metered input's level, 0...1; nil until the first reading or while it cannot be read.
    private(set) var inputLevel: Double?

    /// Follows the metered input's level until the task is cancelled (the tab went away, or the input
    /// or source changed).
    func followInputLevel(_ metered: MeteredInput) async {
        inputLevel = nil
        defer { inputLevel = nil }
        do {
            for try await observed in await service.observeMicrophoneInputLevel(input: metered.id) {
                if case let .value(reading) = observed { inputLevel = reading.level }
            }
        } catch is CancellationError {
            DesktopLog.application.debug("Microphone input level follow cancelled")
        } catch {
            DesktopLog.application.debug("Microphone input level follow ended code=\(error: error)")
        }
    }

    /// The chosen input is no longer connected to the Mac.
    var inputDisconnected: Bool {
        guard let input = state?.selection?.input, activeSource == .host else { return false }
        return !inputs.contains { $0.id == input }
    }

    /// Where the audio the app hears is, 0 to 1, while it records speech or a file.
    func listeningProgress(at date: Date) -> Double? {
        guard isRecording, activeSource == .speech || activeSource == .file,
              let duration = state?.audioDuration, duration > 0,
              let started = state?.history.last(where: { $0.kind == "started" })?.timestamp else { return nil }
        let elapsed = date.timeIntervalSince1970 - started
        return state?.selection?.loop == true
            ? elapsed.truncatingRemainder(dividingBy: duration) / duration
            : min(1, max(0, elapsed / duration))
    }

    /// What the Mac can play along while the app records: speech or a file this window chose and
    /// the device still uses. A source chosen elsewhere is never played on the Mac.
    var playedAlong: DesktopMicrophoneDraft? {
        guard isRecording, isChosenHere, let used = usedDraft, used.source == .speech || used.source == .file else { return nil }
        return used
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
        let saved = if let applicationID, !isInstance {
            await service.observeMicrophonePresets(applicationID: applicationID)
        } else {
            AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error> { $0.finish() }
        }
        guard revision == lifecycleRevision else { return }
        followTasks = [
            follow(microphone, name: "microphone") { controller, state in
                controller.state = state
                controller.presentationState = .ready
                controller.adoptChoiceFromElsewhere()
                controller.simulateIfDriverLoaded()
            },
            follow(saved, name: "microphonePresets") { controller, collection in
                guard collection.applicationID == controller.applicationID else { return }
                controller.presets = collection.presets
            },
        ]
    }

    /// Shows a source chosen elsewhere (an agent, the CLI, another window) in the picker, so the
    /// tab never offers one source while the app hears another.
    private func adoptChoiceFromElsewhere() {
        guard !isApplying, let active = activeSource, active != .silence, !isChosenHere,
              let current = state?.selection, current != adoptedChoice
        else { return }
        adoptedChoice = current
        let adopted = DesktopMicrophoneDraft(current, defaultLanguage: draft.language)
        adoptedDraft = adopted
        draft = adopted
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

    /// The switch. On plays the draft (silence while it is incomplete); off gives the device its
    /// input back.
    func setSimulating(_ on: Bool) {
        guard !isInstance, pendingSimulating == nil else { return }
        if on, needsDriver {
            confirmDriverInstall()
            return
        }
        pendingSimulating = on
        if on { apply(force: true) } else { turnOff() }
    }

    /// Plays the draft at once, as the Camera tab does, while the switch is on. An incomplete
    /// draft plays silence. A choice made while another is on its way waits for it, so the
    /// daemon never sees two at once.
    func apply(force: Bool = false) {
        guard !isInstance, force || isSimulating || isApplying, let applicationID, offeredSources.contains(draft.source) else { return }
        guard !isApplying else {
            applyAgain = true
            return
        }
        guard force || draft != usedDraft || !isChosenHere else { return }
        guard force || draft != adoptedDraft else { return }
        let selection = draft.selection(applicationID: applicationID)
            ?? MicrophoneSelection(source: DesktopMicrophoneSource.silence.rawValue, applicationID: applicationID)
        usedDraft = draft
        isApplying = true
        perform("set") { service, deviceID in try await service.setMicrophone(selection, deviceID: deviceID) } done: { controller in
            controller.isApplying = false
            controller.pendingSimulating = nil
            if controller.applyAgain {
                controller.applyAgain = false
                if controller.draft != controller.usedDraft { controller.apply(force: true) }
            }
        }
    }

    /// Loads a saved source into the draft and plays it.
    func use(_ preset: MicrophonePreset) {
        draft = DesktopMicrophoneDraft(preset.selection)
        apply(force: true)
    }


    /// Gives the simulator its own input back.
    func turnOff() {
        guard !isInstance else { return }
        let selection = MicrophoneSelection(source: "off")
        perform("off") { service, deviceID in try await service.setMicrophone(selection, deviceID: deviceID) } done: { controller in
            controller.pendingSimulating = nil
        }
    }

    /// Pins a source (kept until removed) or returns it to the recent ones.
    func setPinned(_ pinned: Bool, _ preset: MicrophonePreset) {
        let changed = MicrophonePreset(id: preset.id, name: preset.name, selection: preset.selection, pinned: pinned)
        perform("pin_preset") { service, _ in try await service.saveMicrophonePreset(changed) }
    }

    /// Names a source; an empty name keeps the current one.
    func rename(_ preset: MicrophonePreset, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != preset.name else { return }
        let changed = MicrophonePreset(id: preset.id, name: name, selection: preset.selection, pinned: preset.pinned)
        perform("rename_preset") { service, _ in try await service.saveMicrophonePreset(changed) }
    }

    func delete(_ preset: MicrophonePreset) {
        guard let applicationID else { return }
        perform("delete_preset") { service, _ in
            try await service.deleteMicrophonePreset(id: preset.id, applicationID: applicationID)
        }
    }

    /// Reads the open simulators just before asking, so the confirmation names the ones that lose sound.
    private func confirmDriverInstall() {
        guard !isReadingDriver else { return }
        isReadingDriver = true
        presentedError = nil
        let service = self.service
        Task { [weak self] in
            do {
                let driver = try await service.microphoneDriver()
                self?.confirmationSimulators = driver.openSimulators
                self?.driverChange = .installing(over: driver.status)
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone driver read cancelled")
            } catch {
                DesktopLog.application.error("Microphone driver read failed code=\(error: error)")
                self?.presentedError = PresentationError.map(error)
            }
            self?.isReadingDriver = false
        }
    }

    /// Installs Trail Microphone, then turns the switch on. macOS asks for an administrator
    /// password; the person confirmed that when turning the switch on, and chose whether the
    /// simulators that lose sound restart. The switch stays pending until the `microphone` topic
    /// reports the new sources.
    func installDriverAndSimulate(restartSimulators: Bool) {
        guard !isInstallingDriver else { return }
        presentedError = nil
        driverNotLoaded = false
        isInstallingDriver = true
        pendingSimulating = true
        let service = self.service
        let confirmedIDs = confirmationSimulators.map(\.deviceID)
        Task { [weak self] in
            do {
                let status = try await service.changeMicrophoneDriver(
                    .install, restartSimulators: restartSimulators, confirmedSimulatorIDs: confirmedIDs
                )
                guard let self else { return }
                isInstallingDriver = false
                guard status.status == .installed else {
                    driverNotLoaded = status.status == .notLoaded
                    pendingSimulating = nil
                    return
                }
                guard !status.simulatorsWithoutSound.contains(where: { $0.deviceID == self.deviceID }) else {
                    // Kept open, or its restart failed: it offers no source until it restarts, as the footer says.
                    DesktopLog.application.debug("Microphone stays off: the simulator has no sound until it restarts")
                    pendingSimulating = nil
                    return
                }
                // The daemon saw the driver loaded. The switch turns on once this device offers its
                // sources, which waits for the device to boot again when the install restarted it.
                simulateWhenDriverLoads = true
                simulateIfDriverLoaded()
                try await Task.sleep(for: .seconds(60))
                guard simulateWhenDriverLoads else { return }
                DesktopLog.application.debug("Microphone sources did not arrive after the driver install")
                simulateWhenDriverLoads = false
                pendingSimulating = nil
                return
            } catch is CancellationError {
                DesktopLog.application.debug("Microphone driver install cancelled")
            } catch {
                let presented = PresentationError.map(error)
                if presented.reason == "authorization_cancelled" {
                    // The person dismissed the administrator prompt: nothing to report.
                    DesktopLog.application.debug("Microphone driver install not authorized")
                } else {
                    DesktopLog.application.error("Microphone driver install failed code=\(error: error)")
                    self?.presentedError = presented
                }
            }
            self?.isInstallingDriver = false
            self?.pendingSimulating = nil
        }
    }

    /// After an install, turns the switch on as soon as the device offers sources.
    private func simulateIfDriverLoaded() {
        guard simulateWhenDriverLoads, !needsDriver, !offeredSources.isEmpty else { return }
        simulateWhenDriverLoads = false
        pendingSimulating = nil
        setSimulating(true)
    }

    // MARK: Internals

    private func perform(
        _ name: StaticString,
        _ operation: @escaping @Sendable (any DesktopMicrophoneServicing, String) async throws -> Void,
        done: @escaping @MainActor (MicrophoneController) -> Void = { _ in }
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
            if let self { done(self) }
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
