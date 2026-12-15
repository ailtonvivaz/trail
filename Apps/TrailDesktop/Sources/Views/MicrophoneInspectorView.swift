import AppKit
import SwiftUI
import TrailClient
import UniformTypeIdentifiers

/// Simulate > Microphone: what the selected app hears when it records. On a simulator every
/// source, the Mac's microphone included, plays through Trail Microphone.
struct MicrophoneInspectorView: View {
    let controller: MicrophoneController
    let applicationID: String?
    var showApplications: (() -> Void)?

    @State private var confirmingInstall = false
    @State private var saving = false
    @State private var presetName = ""
    @State private var preview = MicrophonePreview()
    @State private var languages: [String] = []
    /// The text being typed; it becomes the draft's when the field loses focus or on Return.
    @State private var editingText = ""
    @FocusState private var textFocused: Bool
    /// "Preparing speech" shows only when preparing takes long enough to notice.
    @State private var showsPreparing = false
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
            .onChange(of: controller.draft.text, initial: true) { _, text in
                if !textFocused { editingText = text }
            }
            .onChange(of: controller.draft.source) { controller.apply() }
            .onChange(of: controller.draft.language) { controller.apply() }
            .onChange(of: controller.draft.fileURL) { controller.apply() }
            .onChange(of: controller.draft.loop) { controller.apply() }
            .task(id: controller.isPreparingSpeech) {
                showsPreparing = false
                guard controller.isPreparingSpeech else { return }
                try? await Task.sleep(for: .milliseconds(300))
                showsPreparing = controller.isPreparingSpeech
            }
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

    /// As the Camera tab: the switch, the source and its rows in one group; what the app hears
    /// below it.
    private var sourceSection: some View {
        Section {
            Toggle(isOn: Binding(get: { controller.isSimulating }, set: { controller.setSimulating($0) })) {
                Text("microphone.simulate")
            }
            .disabled(controller.offeredSources.isEmpty)
            if controller.isSimulating {
                Picker(selection: draft.source) {
                    ForEach(DesktopMicrophoneSource.picked, id: \.self) { source in
                        Label { Text(source.title) } icon: { Image(systemName: source.systemImage) }
                            .tag(source)
                            .selectionDisabled(!controller.offeredSources.contains(source))
                    }
                } label: {
                    Text("microphone.source")
                }
                editor
                if controller.draft.source == .speech || controller.draft.source == .file {
                    player
                }
            }
        } footer: {
            footer
        }
    }

    @ViewBuilder
    private var editor: some View {
        switch controller.draft.source {
        case .speech:
            VStack(alignment: .trailing, spacing: 4) {
                TextField(text: $editingText, prompt: Text("microphone.speech.placeholder"), axis: .vertical) {
                    Text("microphone.speech.text")
                }
                .labelsHidden()
                .lineLimit(3...)
                .focused($textFocused)
                .onSubmit(commitText)
                .onChange(of: textFocused) { _, focused in if !focused { commitText() } }
                .onChange(of: editingText) { _, text in
                    if text.count > microphoneSpeechLimit { editingText = String(text.prefix(microphoneSpeechLimit)) }
                }
                Text(verbatim: "\(editingText.count)/\(microphoneSpeechLimit)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(editingText.count >= microphoneSpeechLimit ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
            Picker(selection: draft.language) {
                ForEach(languageOptions, id: \.self) { language in
                    Text(verbatim: Self.languageName(language)).tag(Optional(language))
                }
            } label: {
                Text("microphone.speech.language")
            }
            .task { languages = DesktopSpeechLanguage.available() }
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
        case .silence, .host:
            EmptyView()
        }
    }

    /// The typed text becomes the draft's, and the source when the switch is on.
    private func commitText() {
        guard controller.draft.text != editingText else { return }
        controller.draft.text = editingText
        controller.apply()
    }

    /// Typed but not yet what the app hears.
    private var textPending: Bool {
        controller.draft.source == .speech && editingText != controller.draft.text
    }

    /// One row for speech and a file: listen on this Mac, where the audio is, and whether this Mac
    /// also plays it when the app listens.
    private var player: some View {
        TimelineView(.animation(paused: !preview.isPlaying)) { context in
            HStack(spacing: 8) {
                Button {
                    if preview.isPlaying { preview.stop() } else { preview.play(controller.draft) }
                } label: {
                    Image(systemName: preview.isPlaying ? "stop.fill" : "play.fill").frame(width: 16)
                }
                .buttonStyle(.borderless)
                .disabled(!MicrophonePreview.canPlay(controller.draft))
                .help(Text(previewTitle))
                .accessibilityLabel(Text(previewTitle))
                ProgressView(value: preview.progress(at: context.date))
                    .progressViewStyle(.linear)
                if let duration = preview.duration {
                    Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $playAlong) {
                    Image(systemName: playAlong ? "speaker.wave.2.fill" : "speaker.slash").frame(width: 18)
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .disabled(controller.isSimulating && !controller.isChosenHere)
                .help(Text(playAlongHelp))
                .accessibilityLabel(Text("microphone.play_along"))
            }
        }
    }

    private var previewTitle: LocalizedStringResource {
        preview.isPlaying ? "microphone.preview.stop" : "microphone.preview.play"
    }

    private var playAlongHelp: LocalizedStringResource {
        if controller.isSimulating && !controller.isChosenHere { return "microphone.play_along.elsewhere" }
        return playAlong ? "microphone.play_along.on" : "microphone.play_along.off"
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

    @ViewBuilder
    private var footer: some View {
        if let other = controller.followsOtherApplication {
            Text("microphone.footer.other_application \(other)")
        } else if !controller.isSimulating {
            Text("microphone.footer.off")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if !controller.isChosenHere, !controller.isApplying { Text("microphone.footer.chosen_elsewhere") }
                status
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if showsPreparing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("microphone.status.preparing")
            }
        } else if textPending {
            Label {
                Text(controller.activeSource == .speech
                     ? LocalizedStringResource("microphone.status.pending_text")
                     : LocalizedStringResource("microphone.status.pending_silence"))
            } icon: {
                Image(systemName: "pencil")
            }
        } else if controller.isRecording {
            Label { Text("microphone.status.listening") } icon: { Image(systemName: "waveform") }
                .symbolEffect(.variableColor.iterative, isActive: true)
                .foregroundStyle(.tint)
        } else if controller.activeSource == .silence {
            Text(controller.draft.source == .file
                 ? LocalizedStringResource("microphone.status.silence_file")
                 : LocalizedStringResource("microphone.status.silence_text"))
        } else if let active = controller.activeSource {
            Text(active.activeDescription)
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
                    canUse: controller.offeredSources.contains(DesktopMicrophoneSource(rawValue: preset.selection.source) ?? .speech),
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
                .disabled(!controller.draft.canSave || !controller.draft.isComplete || controller.isBusy)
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

    /// The footer while this source follows the selected app and nothing records.
    var activeDescription: LocalizedStringResource {
        switch self {
        case .speech, .file: "microphone.footer.plays"
        case .silence: "microphone.status.silence_text"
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
        }
        .contentShape(.rect)
        .onTapGesture { if canUse { use() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if canUse { use() } }
        .contextMenu {
            Button(action: use) { Text("microphone.use") }
                .disabled(!canUse)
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
