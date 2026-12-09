import AppKit
import SwiftUI
import TrailClient

/// Apps: what is installed on the device, with its details and management. The pill picks the app
/// under test; here "Open" selects the app and opens it (one selection, shared by both).
struct ApplicationsInspectorView: View {
    @Bindable var controller: ApplicationController
    let reactNative: ReactNativeController
    let platform: DesktopDevicePlatform
    /// Opens a crash in the Crashes tab.
    let showCrash: (String) -> Void

    @State private var query = ""
    @State private var showsSystem = false
    @State private var openedID: String?
    @State private var installing = false
    @State private var actions = ApplicationActions()

    private var userApplications: [DesktopApplication] {
        filtered(controller.inventory?.applications.filter { !$0.isSystem } ?? [])
    }

    private var systemApplications: [DesktopApplication] {
        filtered(controller.inventory?.applications.filter(\.isSystem) ?? [])
    }

    var body: some View {
        Group {
            if let openedID, let application = controller.inventory?.applications.first(where: { $0.id == openedID }) {
                ApplicationDetailView(
                    controller: controller,
                    reactNative: reactNative,
                    actions: actions,
                    application: application,
                    platform: platform,
                    showCrash: showCrash,
                    siblings: application.isSystem ? systemApplications : userApplications,
                    open: { self.openedID = $0 },
                    close: { self.openedID = nil }
                )
            } else {
                list
            }
        }
        .modifier(ApplicationActionsPresenter(actions: actions, controller: controller) { uninstalledID in
            if openedID == uninstalledID { openedID = nil }
        })
    }

    private var list: some View {
        Form {
            if controller.inventory == nil {
                Section {
                    if let error = controller.inventoryError {
                        ContentUnavailableView {
                            Label("apps.load_failed", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error.localizationKey)
                        } actions: {
                            if error.retryable {
                                Button("action.retry", action: controller.retryInventory)
                            }
                        }
                    } else if controller.isLoadingInventory {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
            } else {
                Section {
                    if userApplications.isEmpty {
                        if query.isEmpty {
                            ContentUnavailableView {
                                Label("apps.empty.title", systemImage: "square.grid.2x2")
                            } description: {
                                Text("apps.empty.description")
                            }
                        } else {
                            ContentUnavailableView.search(text: query)
                        }
                    } else {
                        ForEach(userApplications) { application in
                            row(application)
                        }
                    }
                } header: {
                    HStack {
                        Text("apps.installed")
                        Spacer()
                        Button("apps.install", systemImage: "plus") { installing = true }
                            .buttonStyle(.borderless)
                            // A Form section header grays everything in it, the button too.
                            .foregroundStyle(.tint)
                            .controlSize(.small)
                            .disabled(controller.isBusy)
                            .help(Text("app_pill.install"))
                    }
                } footer: {
                    Text(platform == .iOS ? "apps.install.footer_ios" : "apps.install.footer_android")
                }

                if showsSystem {
                    Section {
                        ForEach(systemApplications) { application in
                            row(application)
                        }
                    } header: {
                        Text("apps.system")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaBar(edge: .bottom) { controls }
        .fileImporter(
            isPresented: $installing,
            allowedContentTypes: ApplicationArtifactPolicy.contentTypes(for: platform),
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result {
                controller.install(candidates: urls, platform: platform)
            }
        }
    }

    /// A click opens the detail; the context menu acts without leaving the list.
    private func row(_ application: DesktopApplication) -> some View {
        Button {
            openedID = application.id
        } label: {
            ApplicationRow(
                application: application,
                icon: controller.icons[application.id],
                selected: application.id == controller.selectedApplicationID,
                running: application.id == controller.selectedApplicationID && controller.selectedIsRunning
            )
        }
        .buttonStyle(.plain)
        .task(id: application.id) { await controller.loadIcon(application.id) }
        .contextMenu {
            ApplicationActionMenu(controller: controller, actions: actions, application: application)
        }
    }

    /// Same bottom bar as Logs and Elements: search and the list options.
    private var controls: some View {
        HStack(spacing: 8) {
            FilterSearchField(prompt: "apps.search", text: $query)
            Menu {
                Toggle("apps.show_system", isOn: $showsSystem.animation())
            } label: {
                Image(systemName: showsSystem
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
                    .accessibilityLabel(Text("apps.filter"))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("apps.list_options"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func filtered(_ applications: [DesktopApplication]) -> [DesktopApplication] {
        guard !query.isEmpty else { return applications }
        return applications.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
    }
}

extension ApplicationController {
    /// The selected app is running (in front, behind, or under a system sheet).
    var selectedIsRunning: Bool {
        [.foreground, .background, .obscured].contains(selectedPresence)
    }
}

private struct ApplicationRow: View {
    let application: DesktopApplication
    let icon: DesktopApplicationIcon?
    let selected: Bool
    let running: Bool

    var body: some View {
        HStack(spacing: 10) {
            // The pill's icon: square and rounded, the placeholder too.
            ApplicationIcon(icon: icon, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: application.name)
                    .lineLimit(1)
                // The version only: builds run long and squeeze the identifier; the build lives in
                // the detail.
                Text(verbatim: [application.version, application.id].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if selected {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
                    .help(Text("apps.selected"))
                    .accessibilityLabel(Text("apps.selected"))
            }
            if running {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.green)
                    .help(Text("apps.running"))
                    .accessibilityLabel(Text("apps.running"))
            }
        }
        .contentShape(.rect)
    }
}

// MARK: - Actions shared by the row menu and the detail

/// The destructive action waiting for the person's yes, the app a folder is being picked for, and
/// the last failure, shared by the row menu and the detail.
@MainActor
@Observable
final class ApplicationActions {
    enum Destructive: Hashable {
        case clearData, reset, uninstall
    }

    struct Pending: Identifiable, Hashable {
        let action: Destructive
        let application: DesktopApplication
        var id: String { "\(action)-\(application.id)" }
    }

    var confirming: Pending?
    var exporting: DesktopApplication?
    var failure: PresentationError?
}

/// Every action on one app, as menu items: the row's context menu, and the detail's "…" (which
/// leaves out the ones the detail shows as buttons).
private struct ApplicationActionMenu: View {
    let controller: ApplicationController
    let actions: ApplicationActions
    let application: DesktopApplication
    var includesPrimary = true

    private var isSelected: Bool { application.id == controller.selectedApplicationID }

    var body: some View {
        if includesPrimary {
            if isSelected && controller.selectedIsRunning {
                Button("apps.terminate", systemImage: "xmark.circle") { controller.terminate(application.id) }
            } else {
                Button("apps.open", systemImage: "arrow.up.forward.app") { controller.selectAndOpen(application.id) }
            }
            if !application.isSystem {
                // Only an iOS Simulator app keeps its data on this Mac.
                if application.bundlePath != nil {
                    Button("apps.open_data_folder", systemImage: "folder") { openDataFolder() }
                }
                Button("apps.export", systemImage: "square.and.arrow.up") { actions.exporting = application }
            }
            Divider()
        }
        if !application.isSystem {
            if controller.canClearData {
                Button("apps.clear_data", systemImage: "eraser") {
                    actions.confirming = .init(action: .clearData, application: application)
                }
            }
            Button(ApplicationPillAction.reset.menuTitle, systemImage: "arrow.counterclockwise") {
                actions.confirming = .init(action: .reset, application: application)
            }
            Divider()
            Button("apps.uninstall", systemImage: "trash", role: .destructive) {
                actions.confirming = .init(action: .uninstall, application: application)
            }
        }
    }

    /// Opens the folder itself (Finder inside it), as Crashes does.
    private func openDataFolder() {
        Task {
            do {
                let details = try await controller.details(application.id, includeDataSize: false)
                guard let folder = details.dataContainerURL else {
                    DesktopLog.application.debug("No data folder to show app=\(application.id, privacy: .id)")
                    return
                }
                NSWorkspace.shared.open(folder)
            } catch {
                actions.failure = PresentationError.map(error)
            }
        }
    }
}

/// The confirmations, the export folder picker and the error of every action, presented once for
/// the whole tab.
private struct ApplicationActionsPresenter: ViewModifier {
    @Bindable var actions: ApplicationActions
    let controller: ApplicationController
    let uninstalled: (String) -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                actions.confirming.map { Text(title($0)) } ?? Text(verbatim: ""),
                isPresented: Binding(get: { actions.confirming != nil }, set: { if !$0 { actions.confirming = nil } }),
                presenting: actions.confirming
            ) { pending in
                Button(confirm(pending.action), role: .destructive) { run(pending) }
                Button("action.cancel", role: .cancel) {}
            } message: { pending in
                Text(message(pending.action))
            }
            .errorAlert("apps.action_failed", error: actions.failure) { actions.failure = nil }
            .fileImporter(
                isPresented: Binding(get: { actions.exporting != nil }, set: { if !$0 { actions.exporting = nil } }),
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                guard let application = actions.exporting else { return }
                actions.exporting = nil
                guard case let .success(urls) = result, let folder = urls.first else { return }
                export(application, to: folder)
            }
    }

    private func title(_ pending: ApplicationActions.Pending) -> LocalizedStringResource {
        let name = pending.application.name
        return switch pending.action {
        case .clearData: "apps.clear_data.title \(name)"
        case .reset: "app_pill.reset.title \(name)"
        case .uninstall: "app_pill.uninstall.title \(name)"
        }
    }

    private func message(_ action: ApplicationActions.Destructive) -> LocalizedStringResource {
        switch action {
        case .clearData: "apps.clear_data.message"
        case .reset: "app_pill.reset.message"
        case .uninstall: "app_pill.uninstall.message"
        }
    }

    private func confirm(_ action: ApplicationActions.Destructive) -> LocalizedStringResource {
        switch action {
        case .clearData: "apps.clear_data.confirm"
        case .reset: "app_pill.reset.confirm"
        case .uninstall: "app_pill.uninstall.confirm"
        }
    }

    private func run(_ pending: ApplicationActions.Pending) {
        let applicationID = pending.application.id
        switch pending.action {
        case .clearData: controller.clearData(applicationID)
        case .reset: controller.reset(applicationID)
        case .uninstall:
            controller.uninstall(applicationID)
            uninstalled(applicationID)
        }
    }

    private func export(_ application: DesktopApplication, to folder: URL) {
        Task {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            do {
                let files = try await controller.export(application.id, to: folder)
                NSWorkspace.shared.activateFileViewerSelecting(files)
            } catch {
                actions.failure = PresentationError.map(error)
            }
        }
    }
}

// MARK: - Detail

/// One installed app: what the row cannot show and someone testing wants to know (which build is
/// this, how much it holds, how healthy it is, what it opens, what it may do), and every action.
private struct ApplicationDetailView: View {
    @Bindable var controller: ApplicationController
    let reactNative: ReactNativeController
    let actions: ApplicationActions
    let application: DesktopApplication
    let platform: DesktopDevicePlatform
    let showCrash: (String) -> Void
    /// The list as shown, for previous/next.
    let siblings: [DesktopApplication]
    let open: (String) -> Void
    let close: () -> Void

    @State private var details: DesktopApplicationDetails?
    @State private var detailsFailed = false
    @State private var measuring = false
    @State private var crashes: [CrashSummary]?

    private var isSelected: Bool { application.id == controller.selectedApplicationID }
    private var isRunning: Bool { isSelected && controller.selectedIsRunning }
    private var index: Int? { siblings.firstIndex { $0.id == application.id } }

    private func step(_ offset: Int) {
        guard let index, siblings.indices.contains(index + offset) else { return }
        open(siblings[index + offset].id)
    }

    /// Reloads when the app changes and after each finished operation (clear data and reset
    /// change what it holds).
    private struct LoadKey: Hashable {
        let applicationID: String
        let feedback: UInt64?
    }

    var body: some View {
        Form {
            header
            launchSection
            if isSelected, reactNative.isReactNativeApp, let status = reactNative.status {
                ApplicationReactNativeSection(status: status) { await reactNative.reconnect() }
            }
            buildSection
            storageSection
            healthSection
            linksSection
            if detailsFailed && details == nil {
                Section {
                    Label("apps.details_failed", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaBar(edge: .top) { navigation }
        .safeAreaBar(edge: .bottom) { actionBar }
        .task(id: LoadKey(applicationID: application.id, feedback: controller.lifecycleFeedback?.generation)) {
            await load()
        }
    }

    // MARK: Sections

    private var header: some View {
        Section {
            HStack(spacing: 12) {
                ApplicationIcon(icon: controller.icons[application.id], size: 48)
                    .task(id: application.id) { await controller.loadIcon(application.id) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: application.name)
                        .font(.headline)
                        .lineLimit(2)
                    // An identifier never wraps (it would hyphenate); the middle gives way.
                    Text(verbatim: application.id)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Text(verbatim: application.id))
                        .textSelection(.enabled)
                    // Only the selected app is followed on the device.
                    if isSelected {
                        Label(controller.selectedPresence.localizationKey, systemImage: "circle.fill")
                            .foregroundStyle(controller.selectedPresence == .foreground ? .green : .secondary)
                            .labelStyle(InfoStatusLabelStyle())
                            .font(.callout)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// What every open or reopen of this app passes to it, whoever asks (pill, this tab, Crashes).
    private var launchSection: some View {
        Section("apps.section.launch") {
            TextField("apps.arguments", text: argumentsBinding, prompt: Text("apps.arguments_none"))
                .help(Text("apps.arguments_help"))
        }
    }

    private var argumentsBinding: Binding<String> {
        Binding(
            get: { controller.launchArgumentsByApplication[application.id] ?? "" },
            set: { controller.launchArgumentsByApplication[application.id] = $0.isEmpty ? nil : $0 }
        )
    }

    /// Which build is on the device: did the new one land, and is it a Debug build (which decides
    /// whether its data can be read).
    private var buildSection: some View {
        Section("apps.section.build") {
            LabeledContent("apps.version") {
                let version = [application.version, application.build.map { "(\($0))" }].compactMap { $0 }
                if version.isEmpty { placeholder } else { Text(verbatim: version.joined(separator: " ")) }
            }
            LabeledContent("apps.build_type") {
                switch details?.buildType {
                case .debug?: Text("apps.build_type.debug")
                case .profile?: Text("apps.build_type.profile")
                case .release?: Text("apps.build_type.release")
                case nil: placeholder
                }
            }
            LabeledContent("apps.installed_at") { date(details?.installedAt) }
            if let updatedAt = details?.updatedAt, updatedAt != details?.installedAt {
                LabeledContent("apps.updated_at") { date(updatedAt) }
            }
            LabeledContent(platform == .iOS ? "apps.minimum_ios" : "apps.minimum_android") {
                if let minimum = details?.minimumOSVersion {
                    if platform == .iOS { Text(verbatim: minimum) } else { Text("apps.api_level \(minimum)") }
                } else { placeholder }
            }
            if let path = application.bundlePath {
                ApplicationPathRow(title: "apps.bundle_path", path: path)
            }
            if platform == .iOS {
                if let sdk = details?.targetSDKVersion {
                    LabeledContent("apps.sdk") { Text("apps.sdk.ios \(sdk)") }
                }
                if let xcode = details?.xcodeVersion {
                    LabeledContent("apps.xcode") {
                        Text(verbatim: [xcode, details?.xcodeBuild.map { "(\($0))" }].compactMap { $0 }.joined(separator: " "))
                    }
                }
            } else {
                if let target = details?.targetSDKVersion {
                    LabeledContent("apps.target_sdk") { Text("apps.api_level \(target)") }
                }
                if let compile = details?.compileSDKVersion {
                    LabeledContent("apps.compile_sdk") { Text("apps.api_level \(compile)") }
                }
            }
        }
    }

    /// Measured on open, in the background: only this app, cancelled when another one opens.
    private var storageSection: some View {
        Section("apps.section.storage") {
            LabeledContent("apps.size.app") { size(details?.bundleSizeBytes) }
            LabeledContent("apps.size.data") {
                if let bytes = details?.dataSizeBytes {
                    Text(bytes, format: .byteCount(style: .file))
                } else if measuring {
                    ProgressView().controlSize(.small)
                } else if platform == .android, details.map({ $0.buildType != .debug }) == true {
                    placeholder.help(Text("apps.size.data.debug_only"))
                } else {
                    placeholder
                }
            }
        }
    }

    private var healthSection: some View {
        Section("apps.section.health") {
            if let crashes, let last = crashes.first {
                Button {
                    showCrash(last.id)
                } label: {
                    LabeledContent {
                        Text(last.occurredAt, format: .relative(presentation: .named))
                            .foregroundStyle(.secondary)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("apps.last_crash")
                                if let headline = last.headline {
                                    Text(verbatim: headline)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                        } icon: {
                            Image(systemName: "bolt.trianglebadge.exclamationmark")
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                LabeledContent("apps.version_crashes") {
                    Text(versionCrashCount(crashes), format: .number)
                }
            } else if crashes != nil {
                Label("apps.no_crash", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary)
            } else {
                placeholder
            }
        }
    }

    /// What the app opens: its custom schemes and the web domains it claims.
    private var linksSection: some View {
        Section {
            if let details {
                if details.urlSchemes.isEmpty && details.linkDomains.isEmpty {
                    Text("apps.links.none").foregroundStyle(.secondary)
                }
                ForEach(details.urlSchemes, id: \.self) { scheme in
                    linkRow("\(scheme)://", kind: "apps.link.deep_link", systemImage: "link")
                }
                ForEach(details.linkDomains, id: \.self) { domain in
                    linkRow(domain, kind: platform == .iOS ? "apps.link.universal_link" : "apps.link.app_link", systemImage: "globe")
                }
            } else {
                placeholder
            }
        } header: {
            Text("apps.section.links")
        }
    }

    /// One scheme or domain per row, never cut; the icon tells a deep link from a universal or
    /// app link.
    private func linkRow(_ value: String, kind: LocalizedStringResource, systemImage: String) -> some View {
        Label {
            // Whole, wrapping as needed: SDK schemes differ only past the middle.
            Text(verbatim: value)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(.secondary)
        }
        .help(Text("apps.link.help \(Text(kind)) \(value)"))
        .accessibilityLabel(Text("apps.link.help \(Text(kind)) \(value)"))
        .contextMenu {
            Button("apps.link.copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
        }
    }

    private func versionCrashCount(_ crashes: [CrashSummary]) -> Int {
        guard let version = application.version else { return crashes.count }
        return crashes.filter { CrashesController.version(of: $0) == version }.count
    }

    // MARK: Pieces

    @ViewBuilder
    private func size(_ bytes: Int64?) -> some View {
        if let bytes { Text(bytes, format: .byteCount(style: .file)) } else { placeholder }
    }

    @ViewBuilder
    private func date(_ value: Date?) -> some View {
        if let value {
            Text(value, format: .dateTime.day().month().year().hour().minute())
        } else { placeholder }
    }

    private var placeholder: some View {
        Text(verbatim: "—").foregroundStyle(.secondary)
    }

    /// Same header as the crash and log pages: back, then previous/next.
    private var navigation: some View {
        HStack {
            Button("apps.back", systemImage: "chevron.backward", action: close)
                .buttonStyle(.borderless)
                .keyboardShortcut(.escape, modifiers: [])
            Spacer()
            ControlGroup {
                Button("apps.previous", systemImage: "chevron.up") { step(-1) }
                    .disabled(index == nil || index == 0)
                    .keyboardShortcut(.upArrow, modifiers: [.command])
                    .help(Text("apps.previous"))
                Button("apps.next", systemImage: "chevron.down") { step(1) }
                    .disabled(index == nil || index == siblings.count - 1)
                    .keyboardShortcut(.downArrow, modifiers: [.command])
                    .help(Text("apps.next"))
            }
            .controlGroupStyle(.navigation)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// The one action that fits the app's state, with text, on the left; tools as icons on the
    /// right; the destructive ones together behind a menu, confirmed.
    private var actionBar: some View {
        HStack(spacing: 8) {
            if isRunning {
                Button("apps.terminate", systemImage: "xmark.circle") { controller.terminate(application.id) }
            } else {
                // Opening makes it the selection: the pill and the other tools follow it.
                Button("apps.open", systemImage: "arrow.up.forward.app") { controller.selectAndOpen(application.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy)
            }
            Spacer()
            Group {
                if let folder = details?.dataContainerURL {
                    Button("apps.open_data_folder", systemImage: "folder") {
                        NSWorkspace.shared.open(folder)
                    }
                    .help(Text("apps.open_data_folder.help"))
                }
                if !application.isSystem {
                    Button("apps.export", systemImage: "square.and.arrow.up") { actions.exporting = application }
                        .help(Text("apps.export.help"))
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            if !application.isSystem {
                Menu {
                    ApplicationActionMenu(
                        controller: controller,
                        actions: actions,
                        application: application,
                        includesPrimary: false
                    )
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel(Text("apps.more_help"))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(Text("apps.more_help"))
            }
        }
        .disabled(controller.isBusy)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Loading

    /// Details first (fast), then the data size and crashes. `.task(id:)` cancels
    /// all of it when another app opens, so a slow walk never lands on the wrong page.
    private func load() async {
        details = nil
        detailsFailed = false
        crashes = nil
        do {
            let read = try await controller.details(application.id, includeDataSize: false)
            guard !Task.isCancelled else { return }
            details = read
        } catch is CancellationError {
            return
        } catch {
            // A read cancelled by a newer one can fail late (the client maps the cancel to its own
            // error); only the current read may say the details failed.
            guard !Task.isCancelled else {
                DesktopLog.application.debug(
                    "App details read cancelled app=\(application.id, privacy: .id) error=\(error: error)"
                )
                return
            }
            DesktopLog.application.debug(
                "App details failed app=\(application.id, privacy: .id) error=\(error: error)"
            )
            detailsFailed = true
        }
        guard !Task.isCancelled else { return }
        async let crashList = controller.crashes(application.id)
        await measureData()
        let crashes = await crashList
        guard !Task.isCancelled else { return }
        self.crashes = crashes
    }

    private func measureData() async {
        // Android reads the data only through a Debug build (`run-as`); a release build has none.
        guard details != nil, !application.isSystem,
              !(platform == .android && details?.buildType != .debug)
        else { return }
        measuring = true
        defer { measuring = false }
        do {
            let measured = try await controller.details(application.id, includeDataSize: true)
            guard !Task.isCancelled else { return }
            details = measured
        } catch is CancellationError {
            return
        } catch {
            DesktopLog.application.debug(
                "App data size failed app=\(application.id, privacy: .id) error=\(error: error)"
            )
        }
    }
}
