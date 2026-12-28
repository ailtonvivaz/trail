import AppKit
import SwiftUI
import TrailMirror

/// What the selected app keeps on the device, read-only: a source picker on top, then its
/// key-value groups (a value opens in place) or, for databases, a table and its records paged
/// from the bottom bar.
struct AppDataInspectorView: View {
    @Bindable var controller: AppDataController
    let applicationID: String?
    var showApplications: (() -> Void)?

    @State private var query = ""
    @State private var openEntryID: Int?
    @State private var openRowID: Int?

    var body: some View {
        primaryContent
            .task(id: applicationID) {
                controller.setTarget(applicationID: applicationID)
            }
            .onDisappear {
                controller.deactivate()
            }
            .onChange(of: controller.selectedSourceID) {
                query = ""
                openEntryID = nil
                openRowID = nil
            }
            .onChange(of: controller.selectedTableID) { openRowID = nil }
            .onChange(of: controller.tablePage?.offset) { openRowID = nil }
    }

    @ViewBuilder
    private var primaryContent: some View {
        switch controller.presentationState {
        case .inactive, .loading:
            loadingContent("app_data.loading")
        case .requiresApplication:
            ContentUnavailableView {
                Label("app_data.requires_application", symbol: "trail.no-app")
            } description: {
                Text("app_data.requires_application_description")
            } actions: {
                if let showApplications {
                    Button("app_data.open_applications", action: showApplications)
                }
            }
        case let .unavailable(error):
            errorContent(title: "app_data.unavailable", error: error, systemImage: "nosign")
        case let .failed(error):
            errorContent(title: "app_data.failed", error: error, systemImage: "trail.warning")
        case .empty:
            ContentUnavailableView {
                Label("app_data.sources_empty", systemImage: "externaldrive")
            } description: {
                Text("app_data.sources_empty_description")
            }
        case .ready:
            Form {
                sourceSection
                notices
                contentSections
            }
            .formStyle(.grouped)
            .safeAreaBar(edge: .bottom) { bottomBar }
        }
    }

    private var isTables: Bool { controller.content?.kind == .tables }

    // MARK: Source

    private var sourceSection: some View {
        Section {
            Picker(selection: Binding(
                get: { controller.selectedSourceID ?? "" },
                set: { controller.selectSource($0) }
            )) {
                ForEach(controller.sources) { source in
                    Label {
                        Text(verbatim: source.name)
                    } icon: {
                        Image(symbol: source.kind.systemImage)
                    }
                    .tag(source.id)
                }
            } label: {
                Text("app_data.source")
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("app_data.source")
        } header: {
            if let applicationID {
                Text("app_data.storage_of \(applicationID)")
            }
        } footer: {
            if let kind = controller.selectedSource?.kind {
                Text("app_data.source_footer \(Text(kind.localizedTitle)) \(Text(kind.summary))")
            }
        }
    }

    @ViewBuilder
    private var notices: some View {
        let listIsDegraded = controller.capability?.listSources.status == .degraded
        let contentIsDegraded = controller.capability?.readContent.status == .degraded
        let tableIsDegraded = isTables && controller.capability?.readTable.status == .degraded
        let isTruncated = controller.sourceCatalog?.truncated == true || controller.content?.truncated == true
        let note = controller.content?.note ?? controller.sourceCatalog?.note

        if listIsDegraded || contentIsDegraded || tableIsDegraded || isTruncated || note != nil {
            Section {
                // The provider reports one reason for the three operations (run-as needs a debug build), so one note.
                if listIsDegraded || contentIsDegraded || tableIsDegraded {
                    Label("app_data.list_sources_degraded", symbol: "trail.info")
                }
                if isTruncated { Label("app_data.truncated", symbol: "trail.warning") }
                if let note {
                    Label {
                        Text(verbatim: note).textSelection(.enabled)
                    } icon: {
                        Image(symbol: "trail.info")
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Content

    @ViewBuilder
    private var contentSections: some View {
        switch controller.contentState {
        case .idle, .loading:
            Section { inlineProgress("app_data.loading") }
        case let .unavailable(error):
            Section {
                ContentUnavailableView {
                    Label("app_data.content_unavailable", systemImage: "nosign")
                } description: {
                    Text(error.localizationKey)
                }
            }
        case let .failed(error):
            Section {
                ContentUnavailableView {
                    Label("app_data.content_failed", symbol: "trail.warning")
                } description: {
                    Text(error.localizationKey)
                }
            }
        case .empty:
            if isTables, controller.content?.hiddenInternalTableCount ?? 0 > 0 {
                tableSections
            } else {
                Section {
                    ContentUnavailableView(
                        "app_data.content_empty",
                        systemImage: "tray",
                        description: Text("app_data.content_empty_description")
                    )
                    .frame(maxWidth: .infinity)
                }
            }
        case .ready:
            if isTables { tableSections } else { keyValueSections }
        }
    }

    private var filteredGroups: [DesktopAppDataGroup] {
        let groups = controller.content?.groups ?? []
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return groups }
        return groups.compactMap { group in
            let hits = group.entries.filter {
                $0.key.localizedCaseInsensitiveContains(trimmed) || $0.value.localizedCaseInsensitiveContains(trimmed)
            }
            return hits.isEmpty ? nil : DesktopAppDataGroup(
                id: group.id, name: group.name, entries: hits, truncated: group.truncated
            )
        }
    }

    @ViewBuilder
    private var keyValueSections: some View {
        let groups = filteredGroups
        if groups.isEmpty {
            Section { ContentUnavailableView.search(text: query) }
        }
        ForEach(groups) { group in
            Section {
                ForEach(group.entries) { entry in
                    AppDataEntryRow(entry: entry, isOpen: openEntryID == entry.id) {
                        openEntryID = openEntryID == entry.id ? nil : entry.id
                    }
                }
            } header: {
                if group.name.isEmpty { Text("app_data.default_group") } else { Text(verbatim: group.name) }
            } footer: {
                if group.truncated {
                    Label("app_data.group_truncated", symbol: "trail.warning")
                }
            }
        }
    }

    @ViewBuilder
    private var tableSections: some View {
        Section {
            Picker(selection: Binding(
                get: { controller.selectedTableID ?? "" },
                set: { controller.selectTable($0) }
            )) {
                ForEach(controller.visibleTables) { table in
                    if table.rowCountIsLowerBound {
                        Text(verbatim: table.id).tag(table.id)
                    } else {
                        Text("app_data.table_option \(table.id) \(table.rowCount)").tag(table.id)
                    }
                }
            } label: {
                Label("app_data.table", systemImage: "tablecells")
            }
            .accessibilityIdentifier("app_data.table")
            if controller.content?.hiddenInternalTableCount ?? 0 > 0 {
                Toggle(isOn: $controller.showsInternalTables) {
                    Label("app_data.show_internal_tables", systemImage: "eye")
                }
            }
        } footer: {
            let hidden = controller.hiddenInternalTableCount
            if hidden > 0 {
                Text("app_data.internal_tables_hidden_count \(hidden)")
            }
        }

        Section("app_data.records") {
            switch controller.tableState {
            case .idle, .loading:
                inlineProgress("app_data.table_loading")
            case let .unavailable(error):
                Label { Text(error.localizationKey) } icon: { Image(systemName: "nosign") }
                    .foregroundStyle(.secondary)
            case let .failed(error):
                Label { Text(error.localizationKey) } icon: { Image(symbol: "trail.warning") }
                    .foregroundStyle(.secondary)
            case .empty:
                Text("app_data.table_empty_description").foregroundStyle(.secondary)
            case .ready:
                if let page = controller.tablePage {
                    if page.columns.isEmpty {
                        Text("app_data.table_no_columns").foregroundStyle(.secondary)
                    }
                    ForEach(page.rows) { row in
                        AppDataRecordRow(columns: page.columns, values: row.values, isOpen: openRowID == row.id) {
                            openRowID = openRowID == row.id ? nil : row.id
                        }
                    }
                    if page.truncated {
                        Label("app_data.table_truncated", symbol: "trail.warning")
                            .foregroundStyle(.secondary)
                    }
                    if let note = page.note {
                        Label { Text(verbatim: note) } icon: { Image(symbol: "trail.info") }
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
            if isTables {
                pager
            } else {
                FilterSearchField(prompt: "app_data.search", text: $query)
            }
            if controller.isBusy {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var pager: some View {
        if let page = controller.tablePage {
            let start = page.rows.isEmpty ? Int64(0) : Int64(page.offset + 1)
            let end = Int64(page.offset + page.rows.count)
            Group {
                if page.totalRowsIsLowerBound {
                    Text("instance.data.page_range \(start) \(end)")
                } else {
                    Text("app_data.page_range \(start) \(end) \(page.totalRows)")
                }
            }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            Group {
                Button("app_data.previous_page", systemImage: "chevron.left", action: controller.previousPage)
                    .disabled(!page.hasPreviousPage || controller.isBusy)
                Button("app_data.next_page", systemImage: "chevron.right", action: controller.nextPage)
                    .disabled(!page.hasNextPage || controller.isBusy)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        } else {
            Spacer()
        }
    }

    // MARK: States

    private func loadingContent(_ title: LocalizedStringResource) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "externaldrive")
        } actions: {
            ProgressView().controlSize(.small)
        }
    }

    private func inlineProgress(_ title: LocalizedStringResource) -> some View {
        LabeledContent {
            ProgressView().controlSize(.small)
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
    }

    private func errorContent(
        title: LocalizedStringResource,
        error: PresentationError,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label(title, symbol: systemImage)
        } description: {
            Text(error.localizationKey)
        }
    }
}

// MARK: - Rows

private enum AppDataPasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A key and the start of its value; clicking opens the whole value in place.
private struct AppDataEntryRow: View {
    let entry: DesktopAppDataEntry
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(symbol: typeSymbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .help(Text(verbatim: entry.type ?? ""))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.key)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !isOpen {
                            Text(verbatim: entry.value)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Text(verbatim: entry.value)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    if let type = entry.type {
                        Text(verbatim: type)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if entry.truncated {
                        Label("app_data.entry_truncated", systemImage: "ellipsis.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("app_data.copy_value", systemImage: "doc.on.doc") { AppDataPasteboard.copy(entry.value) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("app_data.copy_value")
                }
            }
        }
        .contextMenu {
            Button("app_data.copy_key") { AppDataPasteboard.copy(entry.key) }
            Button("app_data.copy_value") { AppDataPasteboard.copy(entry.value) }
        }
    }

    private var typeSymbol: String {
        switch entry.type?.lowercased() {
        case "bool", "boolean": "trail.switch"
        case "int", "integer", "float", "double", "real", "number": "number"
        case "date": "calendar"
        case "json", "dictionary", "array", "object", "data": "curlybraces"
        default: "trail.text"
        }
    }
}

/// A record: its first values on one line; clicking lists every column.
private struct AppDataRecordRow: View {
    let columns: [String]
    let values: [String]
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: values.count > 1 ? values[1] : values.first ?? "")
                            .font(.callout.monospaced())
                            .lineLimit(1)
                        if !isOpen, values.count > 2 {
                            Text(verbatim: values.dropFirst(2).prefix(2).joined(separator: " · "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if let first = values.first, values.count > 1 {
                        Text(verbatim: "#\(first)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                ForEach(Array(zip(columns, values).enumerated()), id: \.offset) { _, pair in
                    LabeledContent {
                        Text(verbatim: pair.1)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(pair.1 == "NULL" ? .tertiary : .primary)
                    } label: {
                        Text(verbatim: pair.0)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .contextMenu {
            Button("app_data.copy_row") {
                AppDataPasteboard.copy(zip(columns, values).map { "\($0): \($1)" }.joined(separator: "\n"))
            }
        }
    }
}

private extension DesktopAppDataSourceKind {
    var systemImage: String {
        switch self {
        case .userDefaults: "slider.horizontal.3"
        case .asyncStorage: "shippingbox"
        case .mmkv: "bolt.horizontal"
        case .file: "doc"
        case .sqlite, .room, .coreData: "trail.app-data"
        }
    }

    var summary: LocalizedStringResource {
        switch self {
        case .userDefaults: "app_data.kind.user_defaults.summary"
        case .asyncStorage: "app_data.kind.async_storage.summary"
        case .mmkv: "app_data.kind.mmkv.summary"
        case .file: "instance.data.file.summary"
        case .sqlite, .room, .coreData: "app_data.kind.database.summary"
        }
    }
}
