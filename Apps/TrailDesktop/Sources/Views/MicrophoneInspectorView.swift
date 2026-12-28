import AppKit
import SwiftUI
import TrailClient
import UniformTypeIdentifiers
import TrailMirror

/// Simulate > Microphone: what the selected app hears when it records. On a simulator every
/// source, the Mac's microphone included, plays through Trail Microphone.
struct MicrophoneInspectorView: View {
    let controller: MicrophoneController
    let applicationID: String?
    var showApplications: (() -> Void)?

    /// The source being renamed, and the name typed for it.
    @State private var renaming: MicrophonePreset?
    @State private var newName = ""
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
            .onChange(of: controller.draft.input) { controller.apply() }
            .task(id: controller.meteredInput) {
                if let metered = controller.meteredInput { await controller.followInputLevel(metered) }
            }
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
                Label { Text("microphone.requires_application") } icon: { Image(symbol: "trail.no-app") }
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
                    Label { Text("microphone.loading") } icon: { Image(symbol: "trail.microphone") }
                } actions: {
                    ProgressView().controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .failed(error):
                ContentUnavailableView {
                    Label { Text("microphone.failed") } icon: { Image(symbol: "trail.warning") }
                } description: {
                    Text(error.localizationKey)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready where controller.isInstance && !controller.isSimulating:
                ContentUnavailableView {
                    Label { Text("microphone.failed") } icon: { Image(symbol: "trail.warning") }
                }
            case .ready:
                form
            }
        }
    }

    private var form: some View {
        Form {
            if controller.isInstance, controller.isSimulating {
                Section {
                    LabeledContent("microphone.source") { Text("instance.microphone.source") }
                    LabeledContent("permissions.status") {
                        if controller.isRecording {
                            Text("captures.recording")
                        } else {
                            Text("instance.microphone.idle")
                        }
                    }
                    if let count = controller.state?.completedRecordings {
                        LabeledContent("instance.microphone.completed") {
                            Text(count, format: .number)
                                .monospacedDigit()
                                .contentTransition(.numericText())
                        }
                    }
                } footer: {
                    Text("instance.microphone.help")
                }
            } else {
                sourceSection
                if controller.isSimulating || !controller.presets.isEmpty {
                    recentsSection
                }
            }
        }
        .formStyle(.grouped)
    }

    private var draft: Binding<DesktopMicrophoneDraft> {
        Binding(get: { controller.draft }, set: { controller.draft = $0 })
    }

    /// As the Camera tab: the switch, the source and its rows in one group; what the app hears
    /// below it.
    private var sourceSection: some View {
        Section {
            PendingToggle(
                isOn: controller.isSimulating,
                pending: controller.pendingSimulating,
                set: { controller.setSimulating($0) }
            ) {
                Text("microphone.simulate")
            }
            .disabled((controller.offeredSources.isEmpty && !controller.needsDriver) || controller.pendingSimulating != nil)
            .microphoneDriverConfirmation(
                Bindable(controller).driverChange,
                simulators: controller.driverOpenSimulators
            ) { _, restartSimulators in
                controller.installDriverAndSimulate(restartSimulators: restartSimulators)
            }
            if controller.pendingSimulating ?? controller.isSimulating {
                // While the switch is still settling (installing Trail Microphone, restarting simulators),
                // the source and its rows wait with it.
                Group {
                    Picker(selection: draft.source) {
                        ForEach(DesktopMicrophoneSource.picked, id: \.self) { source in
                            Label { Text(source.title) } icon: { Image(symbol: source.systemImage) }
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
                .disabled(controller.pendingSimulating != nil)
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
        case .host:
            Picker(selection: draft.input) {
                Text(defaultInputTitle).tag(String?.none)
                ForEach(controller.inputs) { input in
                    Text(verbatim: input.name).tag(Optional(input.id))
                }
            } label: {
                Text("microphone.input")
            }
            if let level = controller.inputLevel ?? (controller.isRecording ? controller.state?.level : nil) {
                LabeledContent {
                    ProgressView(value: level).progressViewStyle(.linear).frame(maxWidth: 160)
                } label: {
                    Text("microphone.level")
                }
            }
        case .silence:
            EmptyView()
        }
    }

    /// The default input, with the device macOS uses for it now.
    private var defaultInputTitle: LocalizedStringResource {
        if let name = controller.defaultInputName { return "microphone.input.default \(name)" }
        return "microphone.input.default_plain"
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
        TimelineView(.animation(paused: !preview.isPlaying && !controller.isRecording)) { context in
            HStack(spacing: 8) {
                Button {
                    if preview.isPlaying { preview.stop() } else { preview.play(controller.draft) }
                } label: {
                    Image(symbol: preview.isPlaying ? "trail.stop" : "trail.play").frame(width: 16)
                }
                .buttonStyle(.borderless)
                .disabled(!MicrophonePreview.canPlay(controller.draft))
                .help(Text(previewTitle))
                .accessibilityLabel(Text(previewTitle))
                // While the app records, where the audio it hears is; otherwise the listen on this Mac.
                ProgressView(value: preview.isPlaying
                             ? preview.progress(at: context.date)
                             : controller.listeningProgress(at: context.date) ?? 0)
                    .progressViewStyle(.linear)
                if let duration = preview.duration ?? (controller.draft == controller.usedDraft ? controller.state?.audioDuration : nil) {
                    Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $playAlong) {
                    Image(symbol: playAlong ? "trail.sound" : "trail.sound-off").frame(width: 18)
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
        } else if controller.inputDisconnected {
            Label { Text("microphone.input.lost") } icon: { Image(symbol: "trail.warning") }
        } else if controller.needsRestart {
            Text("microphone.footer.restart_required")
        } else if !controller.isSimulating, controller.isInstallingDriver {
            Text("microphone.footer.installing")
        } else if !controller.isSimulating, controller.driverNotLoaded {
            Text("microphone.footer.driver_not_loaded")
        } else if !controller.isSimulating, controller.needsDriver, controller.pendingSimulating == nil {
            Text("microphone.footer.driver_required")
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
            Label { Text("microphone.status.listening") } icon: { Image(symbol: "trail.audio") }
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

    /// The app's sources: pinned first, then the ones it heard most recently. A click uses one.
    private var recentsSection: some View {
        Section {
            if controller.recents.isEmpty {
                Text("microphone.recents.empty").foregroundStyle(.secondary)
            }
            ForEach(controller.recents) { preset in
                MicrophonePresetRow(
                    preset: preset,
                    canUse: controller.offeredSources.contains(DesktopMicrophoneSource(rawValue: preset.selection.source) ?? .speech),
                    use: { use(preset) },
                    pin: { controller.setPinned(!preset.pinned, preset) },
                    rename: {
                        newName = preset.name
                        renaming = preset
                    },
                    remove: { controller.delete(preset) }
                )
            }
        } header: {
            Text("microphone.recents")
        }
        .alert(
            Text("microphone.recents.rename.title"),
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
        ) {
            TextField(text: $newName) { Text("microphone.recents.rename.title") }
            Button(role: .cancel) {} label: { Text("action.cancel") }
            Button {
                if let renaming { controller.rename(renaming, to: newName) }
            } label: {
                Text("microphone.recents.rename.confirm")
            }
        }
    }

    /// Plays a recent source. Its text replaces what the field holds first, so the field losing
    /// focus to the click has nothing of its own left to send.
    private func use(_ preset: MicrophonePreset) {
        editingText = preset.selection.text ?? ""
        textFocused = false
        controller.use(preset)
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
        case .speech: "trail.spoken-text"
        case .file: "trail.audio"
        case .silence: "trail.microphone-off"
        case .host: "trail.microphone"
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
    let pin: () -> Void
    let rename: () -> Void
    let remove: () -> Void

    private var source: DesktopMicrophoneSource {
        DesktopMicrophoneSource(rawValue: preset.selection.source) ?? .speech
    }

    /// A file deleted or moved since: it can no longer play.
    private var missing: Bool {
        preset.selection.path.map { !FileManager.default.fileExists(atPath: $0) } ?? false
    }

    private var usable: Bool { canUse && !missing }

    var body: some View {
        HStack(spacing: 10) {
            Image(symbol: source.systemImage).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: preset.name)
                    .lineLimit(1)
                    .foregroundStyle(missing ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                subtitle.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: pin) {
                Image(systemName: preset.pinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.borderless)
            .help(Text(preset.pinned ? "microphone.recents.unpin" : "microphone.recents.pin"))
            .accessibilityLabel(Text(preset.pinned ? "microphone.recents.unpin" : "microphone.recents.pin"))
        }
        .contentShape(.rect)
        .onTapGesture(count: 2, perform: rename)
        .onTapGesture { if usable { use() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if usable { use() } }
        .contextMenu {
            Button(action: use) { Text("microphone.use") }
                .disabled(!usable)
            Button(action: pin) { Text(preset.pinned ? "microphone.recents.unpin" : "microphone.recents.pin") }
            Button(action: rename) { Text("microphone.recents.rename") }
            Divider()
            Button(role: .destructive, action: remove) { Text("microphone.recents.remove") }
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        if missing {
            Text("microphone.recents.missing")
        } else if let usedAt = preset.usedAt {
            Text(Date(timeIntervalSince1970: usedAt), format: .relative(presentation: .named))
        } else if let language = preset.selection.language {
            Text(verbatim: Locale.current.localizedString(forIdentifier: language) ?? language)
        }
    }
}
