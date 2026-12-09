import AppKit
import SwiftUI

/// Logs: oldest on top and newest at the bottom (Xcode and Console order), following the tail
/// while the list is at the bottom. A row opens its entry on a page of its own; filter, state and
/// actions sit in a bottom bar like Xcode's navigator filter bars.
struct LogsInspectorView: View {
    @Bindable var controller: LogsController
    let applicationID: String?
    /// A physical iPhone: its own log archive can be exported.
    var isPhysicalIPhone = false
    @State private var path: [UInt64] = []

    var body: some View {
        NavigationStack(path: $path) {
            LogsListView(
                controller: controller,
                applicationID: applicationID,
                isPhysicalIPhone: isPhysicalIPhone
            )
                .navigationDestination(for: UInt64.self) { id in
                    LogsDetailView(controller: controller, recordID: id, path: $path)
                }
        }
        // The open entry anchors the stream: rows stop moving under it while it is read.
        .onChange(of: path) { _, path in
            controller.selectRecord(path.last)
        }
        .onChange(of: applicationID) { _, _ in
            path.removeAll()
        }
    }
}

private struct LogsListView: View {
    @Bindable var controller: LogsController
    let applicationID: String?
    let isPhysicalIPhone: Bool
    @State private var showsDiagnostics = false
    @State private var scrollTarget: UInt64?

    /// Newest last, so the stream grows downward. A reversed view, not a copy: the body reads it
    /// several times per render.
    private var rows: ReversedCollection<[DesktopLogRecord]> {
        controller.presentedRecords.reversed()
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: 0) {
                    archiveStatus
                    coverageNotice
                    filterBar
                    statusBar
                }
            }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if applicationID == nil {
            unavailable("logs.requires_application", "logs.requires_application_description", "app.dashed")
        } else {
            switch controller.presentationState {
            case .requiresApplication:
                unavailable("logs.requires_application", "logs.requires_application_description", "app.dashed")
            case .idle, .loading:
                ContentUnavailableView {
                    Label("logs.loading", systemImage: "clock")
                } actions: {
                    ProgressView().controlSize(.small)
                }
            case let .unavailable(error):
                failure("logs.capability_unavailable", error, "nosign")
            case let .failed(error):
                failure("logs.failed", error, "exclamationmark.triangle")
            case .live, .reconnecting, .finite, .closed:
                if rows.isEmpty {
                    if controller.hasActiveFilter {
                        unavailable("logs.filter_empty", "logs.filter_empty_description", "line.3.horizontal.decrease.circle")
                    } else {
                        unavailable("logs.empty", "logs.empty_description", "text.alignleft")
                    }
                } else {
                    list
                }
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(rows) { record in
                    NavigationLink(value: record.id) { LogRow(entry: record.entry) }
                        .contextMenu { rowMenu(record) }
                        .listRowSeparator(.visible)
                        .id(record.id)
                }
            }
            .listStyle(.inset)
            .accessibilityIdentifier("logs.list")
            .overlay(alignment: .bottom) {
                // Scrolled up (or held by hover), one click back to the end, where new logs arrive
                // and are followed again.
                if !controller.isAtNewest || controller.pendingCount > 0 {
                    ScrollJumpButton(
                        edge: .bottom,
                        count: controller.pendingCount,
                        edgeTitle: "scroll_jump.end",
                        countTitle: { LocalizedStringResource("logs.new_count \($0)") }
                    ) {
                        controller.revealPending()
                        scrollTarget = rows.last?.id
                    }
                    .padding(.bottom, 8)
                    .help(Text("logs.new_help"))
                    .accessibilityIdentifier("logs.pending")
                }
            }
            .animation(.default, value: !controller.isAtNewest || controller.pendingCount > 0)
            .onHover(perform: controller.setHovering)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height
                    >= geometry.contentSize.height - geometry.contentInsets.bottom - 24
            } action: { _, atBottom in
                controller.setAtNewest(atBottom)
            }
            // The List ignores defaultScrollAnchor on first layout; jump once it has rows.
            .task {
                await Task.yield()
                proxy.scrollTo(rows.last?.id, anchor: .bottom)
            }
            .onChange(of: rows.last?.id) { _, newest in
                guard let newest, !controller.isPresentationPaused else { return }
                proxy.scrollTo(newest, anchor: .bottom)
            }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                withAnimation(.smooth) { proxy.scrollTo(target, anchor: .bottom) }
                scrollTarget = nil
            }
        }
    }

    @ViewBuilder
    private func rowMenu(_ record: DesktopLogRecord) -> some View {
        Button("logs.copy_message", systemImage: "doc.on.doc") { LogsPasteboard.copy(record.entry.message) }
        Button("logs.copy_raw", systemImage: "doc.plaintext") { LogsPasteboard.copy(record.entry.raw) }
        if let category = record.entry.category {
            Divider()
            Button(
                LocalizedStringResource("logs.filter_category \(category)"),
                systemImage: "line.3.horizontal.decrease"
            ) {
                controller.toggleFilterToken("category:\(category)")
            }
        }
    }

    // MARK: Bars

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FilterSearchField(
                    prompt: "logs.filter",
                    text: $controller.filterDraft,
                    onSubmit: controller.commitFilterDraft
                )
                .accessibilityIdentifier("logs.filter")
                .disabled(applicationID == nil)

                filterMenu
            }

            if !controller.filterTokens.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(controller.filterTokens) { token in
                            Button {
                                controller.removeFilterToken(id: token.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: token.value)
                                    Image(systemName: "xmark").imageScale(.small)
                                }
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .accessibilityLabel(Text("logs.remove_filter \(token.value)"))
                            .accessibilityIdentifier("logs.filter-token")
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var filterMenu: some View {
        Menu {
            // Only offered once JavaScript lines exist: a native app has a single source.
            if controller.fieldValues.sources.contains(.javascript) {
                Picker("logs.source", selection: sourceBinding) {
                    Text("logs.source.all").tag(DesktopLogSource?.none)
                    ForEach(DesktopLogSource.allCases) { source in
                        Text(source.localizedTitle).tag(DesktopLogSource?.some(source))
                    }
                }
                .pickerStyle(.inline)
            }
            Section("logs.severity") {
                ForEach(DesktopLogSeverity.allCases) { level in
                    Toggle(isOn: tokenBinding("level:\(level.rawValue)")) {
                        Text(level.localizedTitle)
                    }
                }
            }
            let categories = controller.fieldValues.values(for: .category).sorted()
            if !categories.isEmpty {
                Section("logs.category") {
                    ForEach(categories, id: \.self) { category in
                        Toggle(isOn: tokenBinding("category:\(category)")) {
                            Text(verbatim: category)
                        }
                    }
                }
            }
        } label: {
            Label(
                "logs.filters",
                systemImage: controller.filterTokens.isEmpty
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("logs.filter_help"))
        .disabled(applicationID == nil)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Label {
                Text(statusTitle)
            } icon: {
                Image(systemName: statusSymbol)
                    .foregroundStyle(controller.presentationState == .live && !controller.isPresentationPaused
                        ? Color.green : Color.secondary)
                    .imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Text("logs.count \(controller.presentedRecords.count) \(controller.records.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Group {
                // Only while the stream reports a problem, tinted so it reads as a warning.
                if hasDiagnostics {
                    Button { showsDiagnostics.toggle() } label: {
                        Label("logs.diagnostic_codes", systemImage: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(.yellow)
                    .popover(isPresented: $showsDiagnostics) { diagnostics }
                    .help(Text("logs.diagnostic_codes"))
                }

                Button(action: controller.togglePause) {
                    Label(pauseTitle, systemImage: controller.isExplicitlyPaused ? "play.fill" : "pause.fill")
                }
                .help(Text(pauseTitle))
                .accessibilityIdentifier("logs.pause-resume")
                .disabled(!canPause)

                Button(action: controller.clear) {
                    Label("logs.clear", systemImage: "trash")
                }
                .help(Text("logs.clear"))
                .keyboardShortcut("k", modifiers: .command)
                .accessibilityIdentifier("logs.clear")
                .disabled(!hasClearableContent)

                Menu {
                    Button("logs.export_visible", systemImage: "square.and.arrow.down", action: exportVisibleLogs)
                        .accessibilityIdentifier("logs.export")
                        .disabled(controller.presentedRecords.isEmpty)
                    Button("logs.copy_visible", systemImage: "doc.on.doc") {
                        LogsPasteboard.copy(rows.map(\.entry.raw).joined(separator: "\n"))
                    }
                    .disabled(controller.presentedRecords.isEmpty)
                    if isPhysicalIPhone {
                        Divider()
                        Button("logs.archive.export", systemImage: "archivebox", action: exportArchive)
                            .accessibilityIdentifier("logs.archive-export")
                            .disabled(controller.archiveExport == .exporting)
                    }
                } label: {
                    Label("logs.more", systemImage: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help(Text("logs.more"))
                .disabled(controller.presentedRecords.isEmpty && !isPhysicalIPhone)
            }
            // Same box for every glyph, so triangle, pause and trash share one center line.
            .labelStyle(LogsIconLabelStyle())
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// What Trail kept of a physical iPhone's log starts here; older lines are in the archive.
    @ViewBuilder
    private var coverageNotice: some View {
        if let start = controller.coverageStart {
            Text("logs.coverage \(Text(start, format: .dateTime.hour().minute().second()))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .accessibilityIdentifier("logs.coverage")
        }
    }

    @ViewBuilder
    private var archiveStatus: some View {
        switch controller.archiveExport {
        case .idle:
            EmptyView()
        case .exporting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("logs.archive.exporting")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        case let .exported(export):
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text("logs.archive.done \(Int64(export.bytes).formatted(.byteCount(style: .file)))")
                } icon: {
                    Image(systemName: "checkmark.circle")
                }
                Text(verbatim: export.path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack {
                    Button("logs.archive.reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: export.path)])
                    }
                    Button("action.dismiss", action: controller.dismissArchiveExport)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        case let .failed(error):
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(error.localizationKey)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                Button("action.dismiss", action: controller.dismissArchiveExport)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private func exportArchive() {
        guard let directory = LogArchivePanel.chooseFolder() else { return }
        controller.exportArchive(to: directory)
    }

    private var diagnostics: some View {
        Form {
            if controller.isTruncated {
                Label("logs.backfill_truncated", systemImage: "exclamationmark.triangle")
            }
            if controller.droppedLineCount > 0 {
                Text("logs.dropped \(controller.droppedLineCount)")
            }
            if !controller.diagnosticCodes.isEmpty {
                LabeledContent("logs.diagnostic_codes") {
                    Text(verbatim: controller.diagnosticCodes.joined(separator: ", "))
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 300)
        .scrollDisabled(true)
    }

    // MARK: Helpers

    private func unavailable(
        _ title: LocalizedStringResource,
        _ description: LocalizedStringResource,
        _ systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label { Text(title) } icon: { Image(systemName: systemImage) }
        } description: {
            Text(description)
        }
    }

    private func failure(_ title: LocalizedStringResource, _ error: PresentationError, _ systemImage: String) -> some View {
        ContentUnavailableView {
            Label { Text(title) } icon: { Image(systemName: systemImage) }
        } description: {
            Text(error.localizationKey)
        } actions: {
            if error.retryable {
                Button("logs.retry") { Task { await controller.retry() } }
                    .accessibilityIdentifier("logs.retry")
            }
        }
    }

    private var sourceBinding: Binding<DesktopLogSource?> {
        Binding(get: { controller.sourceFilter }, set: { controller.setSourceFilter($0) })
    }

    private func tokenBinding(_ value: String) -> Binding<Bool> {
        Binding(
            get: { controller.filterTokens.contains { $0.id == value.lowercased() } },
            set: { _ in controller.toggleFilterToken(value) }
        )
    }

    private var hasDiagnostics: Bool {
        controller.isTruncated || controller.droppedLineCount > 0 || !controller.diagnosticCodes.isEmpty
    }

    private var hasClearableContent: Bool {
        !controller.records.isEmpty || controller.pendingCount > 0 || hasDiagnostics
    }

    private var canPause: Bool {
        switch controller.presentationState {
        case .live, .reconnecting: true
        default: false
        }
    }

    private var pauseTitle: LocalizedStringResource {
        controller.isExplicitlyPaused ? "logs.resume" : "logs.pause"
    }

    private var statusTitle: LocalizedStringResource {
        if controller.isExplicitlyPaused { return "logs.status.paused" }
        if controller.isPresentationPaused { return "logs.status.viewing_earlier" }
        switch controller.presentationState {
        case .idle, .requiresApplication, .loading: return "logs.status.loading"
        case .live: return "logs.status.live"
        case let .reconnecting(attempt): return LocalizedStringResource("logs.status.reconnecting \(attempt)")
        case .finite: return "logs.status.finite"
        case .closed, .unavailable, .failed: return "logs.status.closed"
        }
    }

    private var statusSymbol: String {
        if controller.isExplicitlyPaused { return "pause.circle" }
        if controller.isPresentationPaused { return "clock.arrow.circlepath" }
        switch controller.presentationState {
        case .idle, .requiresApplication, .loading: return "clock"
        case .live: return "circle.fill"
        case .reconnecting: return "arrow.clockwise"
        case .finite: return "clock.arrow.circlepath"
        case .closed, .unavailable, .failed: return "stop.circle"
        }
    }

    private func exportVisibleLogs() {
        DesktopLogExporter.save(
            recordsNewestFirst: controller.presentedRecords,
            title: "logs.export_title",
            prompt: "logs.export",
            errorTitle: "error.title",
            errorMessage: "logs.export_failed"
        )
    }
}

/// Where the device's log archive goes: a folder the person picks; the `.logarchive` is created inside.
@MainActor
enum LogArchivePanel {
    static func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "logs.archive.panel")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Icon-only in a fixed 22pt box: SF Symbols differ in height, which broke the row's alignment.
struct LogsIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.icon
            .frame(width: 22, height: 22)
            .contentShape(.rect)
    }
}

enum LogsPasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Row

private struct LogRow: View {
    let entry: DesktopLogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.severity.systemImage)
                .foregroundStyle(entry.severity.color)
                .imageScale(.small)
                .frame(width: 16)
                .help(Text(entry.severity.localizedTitle))
                .accessibilityLabel(Text(entry.severity.localizedTitle))

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: entry.shape.preview)
                    .font(.caption.monospaced())
                    .lineLimit(2)

                HStack(spacing: 4) {
                    if entry.source == .javascript {
                        Image(systemName: "curlybraces")
                            .help(Text("logs.javascript_console"))
                            .accessibilityHidden(true)
                        if let location = entry.javascript?.origin?.shortLocation {
                            Text(verbatim: location)
                        } else {
                            Text("logs.source.javascript")
                        }
                        Text(verbatim: "·")
                    } else if let context = entry.context {
                        Text(verbatim: context)
                        Text(verbatim: "·")
                    }
                    Text(verbatim: entry.shortTimestamp).monospacedDigit()
                    if let badge = entry.shape.badge {
                        Text(verbatim: "·")
                        Text(badge).monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

extension DesktopLogSeverity {
    var systemImage: String {
        switch self {
        case .critical: "xmark.octagon.fill"
        case .error: "exclamationmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .notice: "bell.fill"
        case .info: "info.circle.fill"
        case .debug: "ladybug.fill"
        case .trace: "point.topleft.down.to.point.bottomright.curvepath.fill"
        case .unknown: "questionmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .critical, .error: .red
        case .warning: .orange
        case .notice: .yellow
        case .info: .blue
        case .debug, .trace, .unknown: .secondary
        }
    }
}

extension DesktopLogEntry {
    /// "14:32:08.412" out of the source timestamp.
    var shortTimestamp: String {
        guard let timestamp = sourceTimestamp else { return "—" }
        let component = timestamp.split(whereSeparator: \Character.isWhitespace).first { $0.contains(":") }
        return component.map { String($0.prefix(12)) } ?? timestamp
    }
}

extension DesktopLogMessageShape {
    /// "JSON · 48 KB", "38 lines · 3 KB"; nil for an ordinary one-liner.
    var badge: LocalizedStringResource? {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        switch payload {
        case .json: return LocalizedStringResource("logs.badge.json \(size)")
        case let .text(lines): return LocalizedStringResource("logs.badge.lines \(lines) \(size)")
        case .line: return bytes > Self.previewCharacters ? LocalizedStringResource("logs.badge.size \(size)") : nil
        }
    }
}
