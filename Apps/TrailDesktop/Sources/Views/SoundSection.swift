import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror

/// Info › Sound: where the device plays on this Mac, and whether agents are heard.
struct SoundSection: View {
    let sound: SoundOutputController
    let needsDriver: () -> Void

    var body: some View {
        if let state = sound.state, state.unsupportedReason == nil || startedOutside(state) {
            Section {
                if state.unsupportedReason == nil {
                    output(state)
                    PendingToggle(
                        // Nothing can be silent without the driver: turning it on offers to install it.
                        isOn: state.muteForAgents && !state.needsDriver, pending: sound.pendingMuteForAgents,
                        set: sound.setMuteForAgents
                    ) { Text("sound.mute_for_agents") }
                        .disabled(state.muted)
                } else {
                    Text("sound.footer.outside").foregroundStyle(.secondary)
                }
            } header: {
                Text("sound.section")
            } footer: {
                if let footer = footer(state) { Text(footer) }
            }
        }
    }

    private func startedOutside(_ state: SoundOutputState) -> Bool { state.unsupportedReason == "startedOutsideTrail" }

    // MARK: Output

    private func output(_ state: SoundOutputState) -> some View {
        Picker(selection: Binding(
            get: { sound.pendingOutput ?? checkedOutput(state) },
            set: { choose($0, state) }
        )) {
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
        case SoundOutputState.system: systemTitle(state)
        case let id where id == state.output && !state.outputAvailable: systemTitle(state)
        case let id: "\(state.outputs.first { $0.id == id }?.name ?? state.chosenName)"
        }
    }

    private func isDisconnected(_ state: SoundOutputState) -> Bool {
        state.output != SoundOutputState.system
            && !state.outputs.contains { $0.id == state.output }
    }

    private func systemTitle(_ state: SoundOutputState) -> LocalizedStringResource {
        guard let name = defaultName(state) else { return "microphone.input.default_plain" }
        return "microphone.input.default \(name)"
    }

    private func defaultName(_ state: SoundOutputState) -> String? {
        state.outputs.first { $0.id == state.defaultOutput }?.name
    }

    /// Only what the rows cannot say.
    private func footer(_ state: SoundOutputState) -> LocalizedStringResource? {
        guard state.unsupportedReason == nil else { return nil }
        if state.muted { return "sound.footer.muted" }
        if state.silence == "agent", let agent = state.recentAgent { return "sound.footer.recent_agent \(agent)" }
        if !state.outputAvailable { return "sound.footer.output_unavailable \(state.chosenName)" }
        return nil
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
                symbol: silent ? "trail.sound" : "trail.sound-off"
            ) { sound.setMuted(!silent) }
        }
    }
}
