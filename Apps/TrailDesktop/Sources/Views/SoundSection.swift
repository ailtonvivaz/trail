import SwiftUI
import TrailAppUI
import TrailClient

/// Info › Sound: where the device plays on this Mac and what its microphone hears.
struct SoundSection: View {
    let sound: SoundOutputController
    let microphone: MicrophoneController
    let applicationID: String?
    let needsDriver: () -> Void
    let openMicrophone: () -> Void

    var body: some View {
        if let state = sound.state {
            Section {
                input
                if state.unsupportedReason == nil { output(state) }
            } header: {
                Text("sound.section")
            } footer: {
                Text(footer(state))
            }
            .task(id: applicationID) { await microphone.activate(applicationID: applicationID) }
            .onDisappear { Task { await microphone.deactivate() } }
        }
    }

    // MARK: Output

    private func output(_ state: SoundOutputState) -> some View {
        Picker(selection: Binding(
            get: { sound.pendingOutput ?? checkedOutput(state) },
            set: { choose($0, state) }
        )) {
            Text(automaticTitle(state)).tag(SoundOutputState.automatic)
            Text(systemTitle(state)).tag(SoundOutputState.system)
            ForEach(state.outputs) { Text(verbatim: $0.name).tag($0.id) }
            if isDisconnected(state) { Text(verbatim: state.chosenName).tag(state.output) }
            Divider()
            Text("sound.output.none").tag(SoundOutputState.none)
        } label: {
            Text("sound.output")
        } currentValueLabel: {
            Text(currentTitle(state))
        }
        .disabled(sound.pendingOutput != nil || sound.pendingMuted != nil)
    }

    private func choose(_ value: String, _ state: SoundOutputState) {
        guard value == SoundOutputState.none else { return sound.setOutput(value) }
        guard !state.needsDriver else { return needsDriver() }
        sound.setOutput(SoundOutputState.none)
    }

    /// A chosen output that is connected but not playing yet stays unchecked, so choosing it again counts.
    private func checkedOutput(_ state: SoundOutputState) -> String {
        if state.muted { return SoundOutputState.none }
        return state.outputAvailable || isDisconnected(state) ? state.output : SoundOutputState.system
    }

    /// Where it plays now: while the chosen output is away that is the Mac's own, and the footer names the choice.
    private func currentTitle(_ state: SoundOutputState) -> LocalizedStringResource {
        switch sound.pendingOutput ?? checkedOutput(state) {
        case SoundOutputState.none: "sound.output.none"
        case SoundOutputState.automatic: automaticTitle(state)
        case SoundOutputState.system: systemTitle(state)
        case let id where id == state.output && !state.outputAvailable: systemTitle(state)
        case let id: "\(state.outputs.first { $0.id == id }?.name ?? state.chosenName)"
        }
    }

    private func isDisconnected(_ state: SoundOutputState) -> Bool {
        ![SoundOutputState.automatic, SoundOutputState.system].contains(state.output)
            && !state.outputs.contains { $0.id == state.output }
    }

    private func automaticTitle(_ state: SoundOutputState) -> LocalizedStringResource {
        if state.silence == "agent" { return "sound.output.automatic_silent" }
        guard let name = defaultName(state) else { return "sound.output.automatic_plain" }
        return "sound.output.automatic \(name)"
    }

    private func systemTitle(_ state: SoundOutputState) -> LocalizedStringResource {
        guard let name = defaultName(state) else { return "microphone.input.default_plain" }
        return "microphone.input.default \(name)"
    }

    private func defaultName(_ state: SoundOutputState) -> String? {
        state.outputs.first { $0.id == state.defaultOutput }?.name
    }

    private func footer(_ state: SoundOutputState) -> LocalizedStringResource {
        if state.unsupportedReason == "startedOutsideTrail" { return "sound.footer.outside" }
        if state.muted { return "sound.footer.muted" }
        if !state.outputAvailable { return "sound.footer.output_unavailable \(state.chosenName)" }
        if state.output != SoundOutputState.automatic { return "sound.footer.chosen" }
        if state.needsDriver { return "sound.footer.driver_required" }
        if state.agentUsing, state.silence == nil { return "sound.footer.unmuted_for_agent" }
        if let agent = state.recentAgent { return "sound.footer.recent_agent \(agent)" }
        return "sound.footer.automatic"
    }

    // MARK: Input

    private enum Input: Hashable {
        case system
        case host(String)
        case simulated
        case open
    }

    @ViewBuilder
    private var input: some View {
        if microphone.state != nil {
            Picker(selection: Binding(get: { currentInput }, set: choose)) {
                Text(defaultInputTitle).tag(Input.system)
                // A Mac input plays to one app: without one selected there is nothing to give it to.
                if applicationID != nil, microphone.offeredSources.contains(.host) {
                    ForEach(microphone.inputs) { Text(verbatim: $0.name).tag(Input.host($0.id)) }
                }
                Divider()
                if currentInput == .simulated { Text("sound.input.simulated").tag(Input.simulated) }
                Text(currentInput == .simulated
                    ? LocalizedStringResource("sound.input.change") : LocalizedStringResource("sound.input.simulate"))
                    .tag(Input.open)
            } label: {
                Text("sound.input")
            }
            .disabled(microphone.isBusy)
        }
    }

    private var currentInput: Input {
        switch microphone.activeSource {
        case .host: microphone.state?.selection?.input.map(Input.host) ?? .system
        case .speech, .file, .silence: .simulated
        case nil: .system
        }
    }

    private func choose(_ input: Input) {
        switch input {
        case .system: if microphone.isSimulating { microphone.turnOff() }
        case let .host(id):
            microphone.draft.source = .host
            microphone.draft.input = id
            microphone.apply(force: true)
        case .simulated: break
        case .open: openMicrophone()
        }
    }

    private var defaultInputTitle: LocalizedStringResource {
        if let name = microphone.defaultInputName { return "microphone.input.default \(name)" }
        return "microphone.input.default_plain"
    }
}

/// The quick mute as a menu item: the device's ⋯ menu and its row in the sidebar.
struct SoundMuteMenuItem: View {
    let sound: SoundOutputController?

    var body: some View {
        if let sound, sound.isAvailable {
            let silent = sound.isSilent
            Button(
                silent ? LocalizedStringResource("sound.unmute") : LocalizedStringResource("sound.mute"),
                systemImage: silent ? "speaker.wave.2" : "speaker.slash"
            ) { sound.setMuted(!silent) }
        }
    }
}
