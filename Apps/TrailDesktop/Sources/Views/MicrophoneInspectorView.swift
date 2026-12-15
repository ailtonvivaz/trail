import AppKit
import SwiftUI
import TrailClient
import UniformTypeIdentifiers

/// Simulate > Microphone: what the selected app hears when it records. Speech, an audio file and
/// silence play through Trail Microphone; the Mac's microphone is the simulator's own input.
struct MicrophoneInspectorView: View {
    let controller: MicrophoneController
    let applicationID: String?
    var showApplications: (() -> Void)?

    @State private var confirmingInstall = false
    @State private var saving = false
    @State private var presetName = ""
    @State private var preview = MicrophonePreview()
    @State private var languages: [String] = []
    /// A choice of this Mac, not of the device: agents never play audio on the Mac.
    @AppStorage("microphone.playAlong") private var playAlong = false

    var body: some View {
        content
            .task(id: applicationID) {
                await controller.activate(applicationID: applicationID)
            }
            .onDisappear {
                preview.stop()
                Task { await controller.deactivate() }
            }
            .onChange(of: controller.draft) { preview.stop() }
            .onChange(of: controller.playedAlong) { _, played in
                if playAlong, let played {
                    // The device hears half a second of silence before the audio.
                    preview.play(played, after: .milliseconds(500))
                } else {
                    preview.stop()
                }
            }
            .errorAlert(
                "microphone.error.title",
                error: controller.presentedError,
                dismissTitle: "action.dismiss",
                onDismiss: controller.dismissError
            )
    }

    @ViewBuilder
    private var content: some View {
        if applicationID == nil {
            ContentUnavailableView {
                Label { Text("microphone.requires_application") } icon: { Image(systemName: "app.dashed") }
            } description: {
                Text("microphone.requires_application_description")
            } actions: {
                if let showApplications {
                    Button { showApplications() } label: { Text("microphone.open_applications") }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch controller.presentationState {
            case .inactive, .loading:
                ContentUnavailableView {
                    Label { Text("microphone.loading") } icon: { Image(systemName: "microphone") }
                } actions: {
                    ProgressView().controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(error):
                ContentUnavailableView {
                    Label { Text("microphone.failed") } icon: { Image(systemName: "exclamationmark.triangle") }
                } description: {
                    Text(error.localizationKey)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                form
            }
        }
    }

    private var form: some View {
        Form {
            if controller.needsDriver {
                driverSection
            }
            sourceSection
            if controller.draft.canSave || !controller.presets.isEmpty {
                savedSection
            }
        }
        .formStyle(.grouped)
    }

    private var driverSection: some View {
        Section {
            LabeledContent {
                if controller.isInstallingDriver {
                    ProgressView().controlSize(.small)
                } else {
                    Button { confirmingInstall = true } label: { Text("microphone.driver.install") }
                }
            } label: {
                Text("microphone.driver.title")
                Text("microphone.driver.description")
            }
            .confirmationDialog(
                Text("microphone.driver.confirm.title"),
                isPresented: $confirmingInstall
            ) {
                Button { controller.installDriver() } label: { Text("microphone.driver.confirm.install") }
            } message: {
                Text("microphone.driver.confirm.message")
            }
        }
    }

    private var draft: Binding<DesktopMicrophoneDraft> {
        Binding(get: { controller.draft }, set: { controller.draft = $0 })
    }

    private var sourceSection: some View {
        Section {
            Picker(selection: draft.source) {
                ForEach(DesktopMicrophoneSource.allCases, id: \.self) { source in
                    Label { Text(source.title) } icon: { Image(systemName: source.systemImage) }
                        .tag(source)
                        .selectionDisabled(!controller.offeredSources.contains(source))
                }
            } label: {
                Text("microphone.source")
            }
            editor
            HStack {
                status
                Spacer()
                if controller.activeSource != nil || controller.followsOtherApplication != nil {
                    Button { controller.turnOff() } label: { Text("microphone.turn_off") }
                        .disabled(controller.isBusy)
                }
                Button { controller.use() } label: { Text("microphone.use") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.canUse)
            }
        } footer: {
            footer
        }
    }

    @ViewBuilder
    private var editor: some View {
        switch controller.draft.source {
        case .speech:
            TextField(text: draft.text, prompt: Text("microphone.speech.placeholder"), axis: .vertical) {
                Text("microphone.speech.text")
            }
            .labelsHidden()
            .lineLimit(3...7)
            Picker(selection: draft.language) {
                ForEach(languageOptions, id: \.self) { language in
                    Text(verbatim: Self.languageName(language)).tag(Optional(language))
                }
            } label: {
                Text("microphone.speech.language")
            }
            .task { languages = DesktopSpeechLanguage.available() }
            previewButton
            Toggle(isOn: $playAlong) { Text("microphone.play_along") }
        case .file:
            LabeledContent {
                Button { chooseFile() } label: { Text("microphone.file.choose") }
            } label: {
                if let url = controller.draft.fileURL {
                    Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("microphone.file.none").foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: draft.loop) { Text("microphone.file.repeat") }
            previewButton
            Toggle(isOn: $playAlong) { Text("microphone.play_along") }
        case .silence, .host:
            EmptyView()
        }
    }

    /// The installed voices' languages, by name, with the draft's own first if no voice has it.
    private var languageOptions: [String] {
        var options = languages
        if let current = controller.draft.language, !options.contains(current) { options.append(current) }
        return options.sorted { Self.languageName($0).localizedStandardCompare(Self.languageName($1)) == .orderedAscending }
    }

    private static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }

    private var previewButton: some View {
        Button {
            if preview.isPlaying { preview.stop() } else { preview.play(controller.draft) }
        } label: {
            if preview.isPlaying {
                Label { Text("microphone.preview.stop") } icon: { Image(systemName: "stop.fill") }
            } else {
                Label { Text("microphone.preview.play") } icon: { Image(systemName: "play.fill") }
            }
        }
        .disabled(!MicrophonePreview.canPlay(controller.draft))
    }

    @ViewBuilder
    private var status: some View {
        if controller.isRecording {
            Label { Text("microphone.status.recording") } icon: { Image(systemName: "waveform") }
                .foregroundStyle(.secondary)
        } else if controller.activeSource != nil {
            Label { Text("microphone.status.waiting") } icon: { Image(systemName: "clock") }
                .foregroundStyle(.secondary)
        } else if controller.pendingActions > 0 {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let active = controller.activeSource {
            Text(active.activeDescription)
        } else if let other = controller.followsOtherApplication {
            Text("microphone.footer.other_application \(other)")
        } else {
            Text("microphone.footer.off")
        }
    }

    private var savedSection: some View {
        Section {
            if controller.presets.isEmpty {
                Text("microphone.saved.empty").foregroundStyle(.secondary)
            }
            ForEach(controller.presets) { preset in
                MicrophonePresetRow(
                    preset: preset,
                    canUse: !controller.isBusy
                        && controller.offeredSources.contains(DesktopMicrophoneSource(rawValue: preset.selection.source) ?? .speech),
                    use: { controller.use(preset) },
                    edit: { controller.edit(preset) },
                    delete: { controller.delete(preset) }
                )
            }
        } header: {
            HStack {
                Text("microphone.saved")
                Spacer()
                Button {
                    presetName = ""
                    saving = true
                } label: {
                    Label { Text("microphone.save") } icon: { Image(systemName: "plus") }
                }
                .buttonStyle(.borderless)
                .disabled(!controller.draft.canSave || !controller.canUse)
                .popover(isPresented: $saving, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField(text: $presetName) { Text("microphone.save.name") }
                            .onSubmit(save)
                        HStack {
                            Spacer()
                            Button { saving = false } label: { Text("action.cancel") }
                                .keyboardShortcut(.cancelAction)
                            Button(action: save) { Text("microphone.save.confirm") }
                                .keyboardShortcut(.defaultAction)
                                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding()
                    .frame(width: 240)
                }
            }
        }
    }

    private func save() {
        guard !presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        controller.save(name: presetName)
        saving = false
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            controller.draft.fileURL = url
        }
    }
}

extension DesktopMicrophoneSource {
    var title: LocalizedStringResource {
        switch self {
        case .speech: "microphone.source.speech"
        case .file: "microphone.source.file"
        case .silence: "microphone.source.silence"
        case .host: "microphone.source.host"
        }
    }

    var systemImage: String {
        switch self {
        case .speech: "text.bubble"
        case .file: "waveform"
        case .silence: "microphone.slash"
        case .host: "microphone"
        }
    }

    /// The footer while this source follows the selected app.
    var activeDescription: LocalizedStringResource {
        switch self {
        case .speech, .file: "microphone.footer.plays"
        case .silence: "microphone.footer.silence"
        case .host: "microphone.footer.host"
        }
    }
}

private struct MicrophonePresetRow: View {
    let preset: MicrophonePreset
    let canUse: Bool
    let use: () -> Void
    let edit: () -> Void
    let delete: () -> Void

    private var source: DesktopMicrophoneSource {
        DesktopMicrophoneSource(rawValue: preset.selection.source) ?? .speech
    }

    private var summary: String {
        preset.selection.text ?? preset.selection.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: source.systemImage).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: preset.name).lineLimit(1)
                Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: use) { Text("microphone.use") }
                .disabled(!canUse)
        }
        .contextMenu {
            Button(action: edit) {
                Label { Text("microphone.saved.edit") } icon: { Image(systemName: "pencil") }
            }
            Divider()
            Button(role: .destructive, action: delete) {
                Label { Text("microphone.saved.delete") } icon: { Image(systemName: "trash") }
            }
        }
    }
}
