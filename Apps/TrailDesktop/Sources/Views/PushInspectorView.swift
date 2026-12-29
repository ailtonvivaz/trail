import SwiftUI
import TrailAppUI
import TrailClient
import UniformTypeIdentifiers

private extension PushPayloadError {
    var message: LocalizedStringResource {
        switch self {
        case .invalid: "push.error.json"
        case .tooLarge: "push.error.size"
        case .missingKey: "push.error.key"
        case let .duplicate(key): "push.error.duplicate \(key)"
        case .invalidNumber: "push.error.number"
        }
    }
}

private extension PushField {
    static func template(android: Bool, dataOnly: Bool = false) -> Self {
        example(
            android: android,
            title: String(localized: "push.example.title"),
            body: String(localized: "push.example.body"),
            dataOnly: dataOnly
        )
    }
}

struct PushInspectorView: View {
    let applications: ApplicationController
    let isAndroid: Bool
    let isPhysical: Bool
    let showApplications: () -> Void

    var body: some View {
        if let app = applications.selectedApplication {
            PushEditor(applications: applications, app: app, android: isAndroid, physical: isPhysical)
                .id(app.id)
        } else if isPhysical && !isAndroid {
            ContentUnavailableView {
                Label("push.unavailable", symbol: "trail.warning")
            } description: {
                Text("error.push.simulator")
            }
        } else if applications.isLoadingInventory {
            ProgressView()
        } else {
            ContentUnavailableView {
                Label("push.choose_app", symbol: "trail.no-app")
            } description: {
                if let error = applications.inventoryError {
                    Text(error.localizationKey)
                } else if applications.selectedApplicationID != nil {
                    Text("push.not_installed")
                } else {
                    Text("push.choose_app.description")
                }
            } actions: {
                Button("push.show_apps", action: showApplications)
            }
        }
    }
}

private struct PushEditor: View {
    let applications: ApplicationController
    let app: DesktopApplication
    let android: Bool
    let physical: Bool

    private enum Mode { case tree, json }

    @State private var mode: Mode
    @State private var draft: PushDraft
    @State private var importing = false
    @State private var exporting = false
    @State private var fileError: LocalizedStringResource?
    @State private var unavailableReason: String?
    @State private var checkingBuild: Bool
    @State private var sending: Task<Void, Never>?
    @State private var outcome: Result<SimulatedPushReceipt, PresentationError>?
    @AppStorage private var savedData: Data
    @State private var saved: [URL] = []

    init(applications: ApplicationController, app: DesktopApplication, android: Bool, physical: Bool) {
        self.applications = applications
        self.app = app
        self.android = android
        self.physical = physical
        let initial = applications.pushDrafts[app.id] ?? PushDraft(.template(android: android))
        _checkingBuild = State(initialValue: android && !app.isSystem)
        _draft = State(initialValue: initial)
        _mode = State(initialValue: initial.incompleteJSON ? .json : .tree)
        _savedData = AppStorage(wrappedValue: Data(), PushFiles.savedKey(applicationID: app.id, android: android))
    }

    private var blocker: LocalizedStringResource? {
        if !android && physical { return "error.push.simulator" }
        if android && app.isSystem { return "error.push.debug" }
        return unavailableReason.flatMap(TrailErrorWording.reasonKey)
    }

    private var canSend: Bool {
        blocker == nil && !checkingBuild && draft.problem == nil && fileError == nil && sending == nil
    }

    private var fields: Binding<PushField> {
        Binding(get: { draft.fields }, set: { updated in
            clearFeedback()
            draft.edit(updated)
        })
    }

    private var json: Binding<String> {
        Binding(get: { draft.source }, set: { updated in
            clearFeedback()
            draft.type(updated)
        })
    }

    var body: some View {
        Form {
            if let blocker {
                Section("push.unavailable") { warning(blocker) }
            }
            preview
            editor
            if !saved.isEmpty {
                Section("push.saved") {
                    ForEach(saved, id: \.self) { savedRow($0) }
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: android ? [.json] : PushDocument.readableContentTypes
        ) { result in
            switch result {
            case let .success(url): load(url)
            case let .failure(error): fileFailure(error, saving: false)
            }
        }
        .fileExporter(
            isPresented: $exporting,
            document: PushDocument(json: draft.source),
            contentTypes: android ? [.json] : PushDocument.readableContentTypes,
            defaultFilename: app.id + ".json"
        ) { result in
            switch result {
            case let .success(url):
                do {
                    savedData = try PushFiles.remember(url, in: saved)
                    fileError = nil
                } catch {
                    fileFailure(error, saving: true)
                }
            case let .failure(error): fileFailure(error, saving: true)
            }
        }
        .onChange(of: savedData, initial: true) {
            do {
                saved = try PushFiles.savedURLs(from: savedData)
            } catch {
                DesktopLog.tools.debug("Could not load saved push file references")
                fileError = "push.error.history"
            }
        }
        .task(id: applications.inventoryRevision) {
            guard android, !app.isSystem else { return }
            checkingBuild = true
            unavailableReason = nil
            outcome = nil
            do {
                let details = try await applications.details(app.id, includeDataSize: false)
                guard !Task.isCancelled else { return }
                unavailableReason = details.pushUnavailableReason
            } catch {
                // The daemon checks the installed build and receiver again for each send.
                DesktopLog.tools.debug("Could not check whether this app can receive pushes")
            }
            if !Task.isCancelled { checkingBuild = false }
        }
        .onDisappear {
            applications.pushDrafts[app.id] = draft
            sending?.cancel()
            sending = nil
        }
    }

    private var preview: some View {
        let alert = draft.fields.alert(android: android)
        let title = alert?["title"]?.text ?? ""
        let subtitle = alert?["subtitle"]?.text ?? ""
        let body = alert?["body"]?.text ?? ""
        return Section {
            if title.isEmpty && subtitle.isEmpty && body.isEmpty {
                if !android, let background = draft.fields["aps"]?["content-available"],
                    background.kind == .number, Double(background.value) == 1, alert == nil
                    && draft.fields["aps"]?["sound"] == nil && draft.fields["aps"]?["badge"] == nil {
                    Text("push.preview.background").foregroundStyle(.secondary)
                } else if android && alert == nil && draft.fields["data"]?.children.isEmpty == false {
                    Text("push.preview.data").foregroundStyle(.secondary)
                } else {
                    Text("push.preview.empty").foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    ApplicationIcon(icon: applications.selectedApplicationIcon, size: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: app.name).lineLimit(1)
                            Spacer()
                            Text("push.now")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if !title.isEmpty { Text(verbatim: title).fontWeight(.semibold).lineLimit(2) }
                        if !subtitle.isEmpty { Text(verbatim: subtitle).fontWeight(.medium).lineLimit(2) }
                        if !body.isEmpty { Text(verbatim: body).lineLimit(3) }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("push.preview")
        }
    }

    private var editor: some View {
        Section {
            Picker("push.view", selection: $mode) {
                Text("push.tree").tag(Mode.tree).disabled(draft.incompleteJSON)
                Text("push.json").tag(Mode.json).disabled(mode == .tree && draft.problem != nil)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            if mode == .json {
                LogsMessageView(text: draft.source, highlightsJSON: true, wraps: true, editor: json)
                    .frame(height: 240)
            } else {
                PushFields(parent: fields, android: android, protectedAPSID: draft.protectedAPSID)
            }
            actions
        } header: {
            HStack {
                Text("push.payload")
                Spacer()
                if mode == .json {
                    let pretty = draft.problem == nil ? LogsJSON.pretty(draft.source, offset: 0) : nil
                    Button("push.format") {
                        if let pretty { json.wrappedValue = pretty }
                    }
                    .buttonStyle(.borderless)
                    .disabled(pretty == nil || pretty == draft.source)
                }
                Button("push.import") { importing = true }
                    .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        if let error = fileError ?? draft.problem?.message {
            HStack {
                warning(error)
                if fileError != nil {
                    Button("action.dismiss") { fileError = nil }
                } else if draft.incompleteJSON {
                    Button("push.revert") { fields.wrappedValue = draft.fields }
                }
            }
        } else if let outcome {
            switch outcome {
            case let .success(receipt):
                if receipt.notificationsAllowed == false {
                    warning("push.accepted.disabled")
                } else {
                    Label {
                        if android { Text("push.accepted.android") } else { Text("push.accepted.ios") }
                    } icon: {
                        Image(symbol: "trail.success")
                    }
                    .foregroundStyle(.secondary)
                }
            case let .failure(failure):
                warning(failure.localizationKey)
            }
        }
        HStack {
            examples
            Spacer()
            if sending != nil { ProgressView().controlSize(.small) }
            Button("push.save") { exporting = true }
                .disabled(draft.problem != nil || fileError != nil)
            Button("push.send", action: send)
                .buttonStyle(.borderedProminent)
                .disabled(!canSend)
                .help("push.send_to \(app.name)")
        }
    }

    private var examples: some View {
        Menu {
            Section("push.examples") {
                Button("push.example.alert") { fields.wrappedValue = .template(android: android) }
                Button {
                    fields.wrappedValue = .template(android: android, dataOnly: true)
                } label: {
                    if android { Text("push.example.data") } else { Text("push.example.background") }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("push.more")
        .help("push.more")
    }

    private func savedRow(_ url: URL) -> some View {
        HStack {
            Button { load(url) } label: {
                Text(verbatim: url.lastPathComponent)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: url.path))
            Button("push.forget", systemImage: "minus.circle") {
                do {
                    savedData = try PropertyListEncoder().encode(saved.filter { $0 != url })
                } catch {
                    fileFailure(error, saving: true)
                }
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .help("push.forget")
        }
    }

    private func warning(_ message: LocalizedStringResource) -> some View {
        Label { Text(message) } icon: { Image(symbol: "trail.warning") }
            .fixedSize(horizontal: false, vertical: true)
    }

    private func load(_ url: URL) {
        do {
            let next = try PushFiles.read(url)
            guard next.problem == nil else {
                fileError = next.problem?.message
                return
            }
            fields.wrappedValue = next
        } catch let problem as PushPayloadError {
            fileError = problem.message
        } catch is DecodingError {
            fileError = "push.error.json"
        } catch {
            fileFailure(error, saving: false)
        }
    }

    private func fileFailure(_ error: any Error, saving: Bool) {
        DesktopLog.tools.debug("Push document operation failed or was cancelled")
        guard (error as? CocoaError)?.code != .userCancelled, !(error is CancellationError) else { return }
        fileError = saving ? "push.error.save" : "push.error.open"
    }

    private func clearFeedback() {
        outcome = nil
        fileError = nil
    }

    private func send() {
        guard canSend else { return }
        let source = draft.source
        outcome = nil
        sending = Task { @MainActor in
            let result: Result<SimulatedPushReceipt, PresentationError>
            do {
                result = .success(try await applications.sendPush(Data(source.utf8), to: app.id))
            } catch {
                result = .failure(PresentationError.map(error))
            }
            guard !Task.isCancelled else { return }
            sending = nil
            guard applications.selectedApplicationID == app.id, draft.source == source, draft.problem == nil else { return }
            outcome = result
        }
    }
}
