import AppKit
import SwiftUI
import TrailClient

/// Crashes: every crash the daemon kept for the selected app on this device, so one that happened
/// with the inspector closed is still here. Scoped to the selected app, like the rest of the
/// inspector. Values are shown as the evidence wrote them; nothing is guessed: one row per
/// crash, sections by the reported version, frames in report order.
struct CrashesInspectorView: View {
    @Bindable var controller: CrashesController
    let applications: ApplicationController
    var showApplications: (() -> Void)?

    var body: some View {
        Group {
            if let crashID = controller.openCrashID {
                CrashDetailView(controller: controller, applications: applications, crashID: crashID)
            } else {
                CrashListView(controller: controller, applications: applications, showApplications: showApplications)
            }
        }
        .errorAlert(
            controller.operationFailure?.title ?? "crash.export_failed",
            error: controller.operationFailure?.error,
            onDismiss: controller.dismissOperationError
        )
    }

    /// The kind as a title, in the platform's own terms.
    static func title(_ kind: CrashKind) -> LocalizedStringResource {
        switch kind {
        case .signal: "crash.kind.signal"
        case .objcException: "crash.kind.objc_exception"
        case .swiftFatal: "crash.kind.swift_fatal"
        case .javaException: "crash.kind.java_exception"
        case .nativeSignal: "crash.kind.native_signal"
        case .anr: "crash.kind.anr"
        case .jsFatal: "crash.kind.js_fatal"
        case .unknown: "crash.kind.unknown"
        }
    }

    static func symbol(_ kind: CrashKind) -> String {
        switch kind {
        case .swiftFatal: "swift"
        case .objcException, .javaException: "exclamationmark.octagon"
        case .signal, .nativeSignal: "memorychip"
        case .jsFatal: "curlybraces"
        case .anr: "hourglass"
        case .unknown: "questionmark.circle"
        }
    }
}

private struct CrashListView: View {
    @Bindable var controller: CrashesController
    let applications: ApplicationController
    var showApplications: (() -> Void)?

    /// The version section whose crashes the person asked to delete, until they confirm.
    @State private var versionToClear: VersionSection?

    private var applicationName: String {
        applications.selectedApplication?.name ?? applications.selectedApplicationID ?? ""
    }

    var body: some View {
        Form {
            switch controller.listState {
            case .requiresApplication:
                Section {
                    ContentUnavailableView {
                        Label("crashes.requires_application", systemImage: "app.dashed")
                    } description: {
                        Text("crashes.requires_application_description")
                    } actions: {
                        if let showApplications {
                            Button("crashes.open_applications", action: showApplications)
                        }
                    }
                }
            case .loading where controller.crashes.isEmpty:
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
            case let .failed(error) where controller.crashes.isEmpty:
                Section {
                    ContentUnavailableView {
                        Label("crashes.load_failed", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error.localizationKey)
                    }
                }
            default:
                if controller.crashes.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "crashes.empty.title",
                            systemImage: "checkmark.shield",
                            description: Text("crashes.empty.description \(applicationName)")
                        )
                    }
                } else {
                    let sections = controller.sections
                    ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                        Section {
                            ForEach(section.crashes) { crash in
                                Button {
                                    controller.openCrash(crash.id)
                                } label: {
                                    CrashRow(crash: crash)
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            HStack {
                                if let version = section.version {
                                    Text(verbatim: version)
                                } else {
                                    Text("crashes.section.no_version")
                                }
                                Spacer()
                                // Text, not a trash icon: a lone icon in a header reads as "delete this
                                // item"; "Clear…" says the whole group, and the ellipsis that it asks
                                // first. A borderless text button in the accent, as the Mac draws it
                                // (and as the rest of the inspector does); only the dialog's is red.
                                Button("crashes.clear_version") {
                                    versionToClear = VersionSection(version: section.version, crashIDs: section.crashes.map(\.id))
                                }
                                .buttonStyle(.borderless)
                                // A Form section header grays everything in it, the button too.
                                .foregroundStyle(.tint)
                                .help(Text("crashes.clear_version.help"))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(
            versionToClear?.version.map { Text("crashes.clear_version.confirm.title \($0)") }
                ?? Text("crashes.clear_no_version.confirm.title"),
            isPresented: Binding(
                get: { versionToClear != nil },
                set: { if !$0 { versionToClear = nil } }
            ),
            presenting: versionToClear
        ) { section in
            Button("crashes.clear.confirm", role: .destructive) {
                Task { await controller.delete(section.crashIDs) }
            }
        } message: { _ in
            Text("crashes.clear.confirm.message")
        }
    }
}

/// A version's section of the list, as the person asked to delete it.
private struct VersionSection: Equatable {
    let version: String?
    let crashIDs: [String]
}

/// Message first (what the person reads), then kind and time in one caption.
private struct CrashRow: View {
    let crash: CrashSummary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: CrashesInspectorView.symbol(crash.kind))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let headline = crash.headline {
                    Text(verbatim: headline)
                        .lineLimit(2)
                        .truncationMode(.tail)
                } else {
                    Text("crashes.no_message")
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Text(CrashesInspectorView.title(crash.kind))
                    Text(verbatim: "·")
                    Text(crash.occurredAt, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }
}

/// One crash on its own page: what happened first (message), then where (stack trace), then the
/// raw sources it was built from. Only here does Trail wait for the system's crash report.
private struct CrashDetailView: View {
    @Bindable var controller: CrashesController
    let applications: ApplicationController
    let crashID: String

    /// System frame groups the person opened, by their first frame's index.
    @State private var openSystemGroups: Set<Int> = []

    private var result: CrashReadResult? { controller.detail }
    private var summary: CrashSummary? {
        result?.summary ?? controller.crashes.first { $0.id == crashID }
    }

    var body: some View {
        Group {
            if let summary {
                content(summary)
            } else if case let .failed(error) = controller.detailState {
                ContentUnavailableView {
                    Label("crash.load_failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.localizationKey)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaBar(edge: .top) { header }
    }

    private func content(_ summary: CrashSummary) -> some View {
        let report = result?.report
        let thread = report?.crashedThread
        let allFrames = thread?.frames ?? summary.frames
        // The process's own binary, as the report names it: the only frames highlighted (a field
        // match, never a guess about which code is the app's). An Xcode Debug build moves the
        // app's code into `<name>.debug.dylib` beside a stub executable.
        let isProcessFrame: (CrashFrame) -> Bool = { frame in
            frame.image == summary.processName || frame.image == "\(summary.processName).debug.dylib"
        }
        let items = CrashStackItem.items(allFrames, isApplication: isProcessFrame)
        let waiting = summary.completeness == .provisional && summary.pendingReason == .awaitingSystemReport

        return Form {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: CrashesInspectorView.symbol(summary.kind))
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(CrashesInspectorView.title(summary.kind)).font(.headline)
                        if let exception = Self.exceptionLine(summary.exception) {
                            Text(verbatim: exception)
                                .font(.callout.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                if let message = report?.message ?? summary.message {
                    Text(verbatim: message)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("crash.no_message")
                        .foregroundStyle(.secondary)
                }
            }

            if let javascript = report?.javascriptFrames, !javascript.isEmpty {
                Section("crash.section.javascript") {
                    ForEach(Array(javascript.enumerated()), id: \.offset) { _, frame in
                        CrashJavaScriptFrameRow(frame: frame)
                    }
                }
            }

            Section {
                if waiting, thread == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("crash.waiting_report")
                            .foregroundStyle(.secondary)
                    }
                } else if items.isEmpty {
                    Text(summary.pendingReason == .systemReportNotFound ? "crash.report_not_found" : "crash.no_frames")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items) { item in
                        switch item {
                        case let .frame(frame, isApplication):
                            CrashFrameRow(frame: frame, isApplication: isApplication)
                        case let .system(frames):
                            let key = frames.first?.index ?? 0
                            CrashSystemFramesRow(
                                frames: frames,
                                isOpen: Binding(
                                    get: { openSystemGroups.contains(key) },
                                    set: { open in
                                        if open { openSystemGroups.insert(key) } else { openSystemGroups.remove(key) }
                                    }
                                )
                            )
                        }
                    }
                }
            } header: {
                HStack {
                    Text("crash.section.stack")
                    Spacer(minLength: 12)
                    // The crashed thread as the report names it, on the trailing side.
                    if let name = thread.flatMap({ $0.name ?? $0.queue }) {
                        Text(verbatim: name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: name))
                    }
                }
            }

            Section("crash.section.details") {
                LabeledContent("crash.detail.app") {
                    Text(verbatim: summary.applicationID ?? summary.processName)
                }
                if let version = CrashesController.version(of: summary) {
                    LabeledContent("crash.detail.version") { Text(verbatim: version) }
                }
                if let pid = summary.processID {
                    LabeledContent("crash.detail.process") { Text(verbatim: "pid \(pid)").monospacedDigit() }
                }
                if let os = report?.osVersion {
                    LabeledContent("crash.detail.os") { Text(verbatim: os) }
                }
                LabeledContent("crash.detail.when") {
                    Text(summary.occurredAt, format: .dateTime)
                }
            }

            if let report, let folder = result?.path {
                Section {
                    ForEach(Array(report.sources.enumerated()), id: \.offset) { _, source in
                        CrashSourceRow(source: source, folder: folder)
                    }
                } header: {
                    Text("crash.section.sources")
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaBar(edge: .bottom) { actions(summary) }
    }

    static func exceptionLine(_ exception: CrashException?) -> String? {
        guard let exception else { return nil }
        let parts = [exception.type, exception.signal.map { "(\($0))" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var index: Int? { controller.crashes.firstIndex { $0.id == crashID } }

    private func step(_ offset: Int) {
        guard let index, controller.crashes.indices.contains(index + offset) else { return }
        controller.closeCrash()
        controller.openCrash(controller.crashes[index + offset].id)
    }

    private var header: some View {
        HStack {
            Button("inspector.crashes", systemImage: "chevron.backward") { controller.closeCrash() }
                .buttonStyle(.borderless)
                .keyboardShortcut(.escape, modifiers: [])
            Spacer()
            ControlGroup {
                Button("crash.previous", systemImage: "chevron.up") { step(-1) }
                    .disabled(index == nil || index == 0)
                    .keyboardShortcut(.upArrow, modifiers: [.command])
                Button("crash.next", systemImage: "chevron.down") { step(1) }
                    .disabled(index == nil || index == controller.crashes.count - 1)
                    .keyboardShortcut(.downArrow, modifiers: [.command])
            }
            .controlGroupStyle(.navigation)
            .fixedSize()
            .help(Text("crash.navigation.help"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// Same shape as the log page: tools as icons on the right. Reopening only while this crash
    /// is the app's latest news (the pill's); with the app running again it would restart it.
    private func actions(_ summary: CrashSummary) -> some View {
        HStack(spacing: 8) {
            if controller.applicationDownCrashID == summary.id {
                Button("crash.relaunch", systemImage: "arrow.clockwise") {
                    applications.launch(relaunch: false)
                    controller.applicationRelaunched()
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
            Group {
                Button("crash.copy", systemImage: "doc.on.doc") { copy(summary) }
                    .help(Text("crash.copy.help"))
                Button("crash.export", systemImage: "square.and.arrow.up") { export(summary) }
                    .help(Text("crash.export.help"))
                // Opens the crash's own folder (crash.json and the raw reports), not its parent.
                Button("crash.open_folder", systemImage: "folder") {
                    guard let path = result?.path else { return }
                    NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
                }
                .disabled(result == nil)
                .help(Text("crash.open_folder.help"))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The crash as plain text, as written: headline, exception, then every frame.
    private func copy(_ summary: CrashSummary) {
        var lines: [String] = []
        if let message = result?.report?.message ?? summary.message { lines.append(message) }
        if let exception = Self.exceptionLine(summary.exception) { lines.append(exception) }
        let frames = result?.report?.crashedThread?.frames ?? summary.frames
        lines += frames.map(CrashFrameRow.text)
        if let javascript = result?.report?.javascriptFrames {
            lines += javascript.map(CrashJavaScriptFrameRow.text)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    private func export(_ summary: CrashSummary) {
        guard let directory = CrashExportPanel.chooseFolder() else { return }
        Task {
            if let folder = await controller.export([summary.id], to: directory) {
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }
        }
    }
}

/// The stack as the person reads it, in report order: the app's frames one by one, each run of
/// system frames folded into one row that opens in place. With no app frame in the stack (a
/// crash wholly in the system), every frame shows.
enum CrashStackItem: Identifiable {
    case frame(CrashFrame, isApplication: Bool)
    case system([CrashFrame])

    var id: Int {
        switch self {
        case let .frame(frame, _): frame.index
        case let .system(frames): -(frames.first?.index ?? 0) - 1
        }
    }

    static func items(_ frames: [CrashFrame], isApplication: (CrashFrame) -> Bool) -> [CrashStackItem] {
        guard frames.contains(where: isApplication) else {
            return frames.map { .frame($0, isApplication: false) }
        }
        var items: [CrashStackItem] = []
        var run: [CrashFrame] = []
        func flush() {
            // A lone system frame shows as itself: folding one line into one line saves nothing.
            if run.count == 1 { items.append(.frame(run[0], isApplication: false)) }
            if run.count > 1 { items.append(.system(run)) }
            run = []
        }
        for frame in frames {
            if isApplication(frame) {
                flush()
                items.append(.frame(frame, isApplication: true))
            } else {
                run.append(frame)
            }
        }
        flush()
        return items
    }
}

/// One frame on one line (cut in the middle, whole on hover and in Copy). Under it, the source
/// line when the report has a real one; a system frame names its library instead.
private struct CrashFrameRow: View {
    let frame: CrashFrame
    let isApplication: Bool

    static func text(_ frame: CrashFrame) -> String {
        var line = "#\(frame.index)  \(frame.symbol ?? frame.raw ?? "?")"
        if let image = frame.image { line += "  \(image)" }
        if let location = frame.sourceLocation { line += "  (\(location))" }
        return line
    }

    /// The report's file:line, unless the compiler made the code (`<compiler-generated>`: no file).
    static func sourceLocation(_ frame: CrashFrame) -> String? {
        guard let location = frame.sourceLocation, !location.contains("<compiler-generated>") else { return nil }
        return location
    }

    var body: some View {
        let symbol = frame.symbol ?? frame.raw ?? "#\(frame.index)"
        let caption = isApplication ? Self.sourceLocation(frame) : frame.image
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: symbol)
                .font(.callout.monospaced())
                .foregroundStyle(isApplication ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let caption {
                Text(verbatim: caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        // A DisclosureGroup in a Form centers its content: the stack always reads from the left.
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(Text(verbatim: [symbol, frame.image, Self.sourceLocation(frame)].compactMap(\.self).joined(separator: "\n")))
    }
}

/// A run of system frames as one row ("14 system frames"); opening it lists them in place.
private struct CrashSystemFramesRow: View {
    let frames: [CrashFrame]
    @Binding var isOpen: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            ForEach(frames, id: \.index) { frame in
                CrashFrameRow(frame: frame, isApplication: false)
            }
        } label: {
            Text("crash.system_frames_count \(frames.count)")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CrashJavaScriptFrameRow: View {
    let frame: JavaScriptStackFrame

    static func text(_ frame: JavaScriptStackFrame) -> String {
        var line = frame.functionName ?? "?"
        if let url = frame.url { line += "  \(url)" }
        if let number = frame.line { line += ":\(number)" }
        return line
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: frame.functionName ?? "?")
                .font(.callout.monospaced())
                .foregroundStyle(frame.isInternal ? .secondary : .primary)
            if let url = frame.url {
                Text(verbatim: frame.line.map { "\(url):\($0)" } ?? url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .textSelection(.enabled)
    }
}

private struct CrashSourceRow: View {
    let source: CrashSource
    let folder: String

    private var title: LocalizedStringResource {
        switch source.kind {
        case .processExit: "crash.source.process_exit"
        case .processLog: "crash.source.process_log"
        case .systemReport: "crash.source.system_report"
        case .crashBuffer: "crash.source.crash_buffer"
        case .dropbox: "crash.source.dropbox"
        case .tombstone: "crash.source.tombstone"
        }
    }

    private var symbol: String {
        switch source.kind {
        case .processExit: "bolt.horizontal"
        case .processLog, .crashBuffer: "text.alignleft"
        case .systemReport, .dropbox, .tombstone: "doc.text"
        }
    }

    var body: some View {
        LabeledContent {
            if let file = source.file {
                Button("crash.source.open") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: folder).appendingPathComponent(file))
                }
                .buttonStyle(.borderless)
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    if let detail = source.reference ?? source.excerpt?.split(separator: "\n").first.map(String.init) {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            } icon: {
                Image(systemName: symbol)
            }
        }
    }
}

/// Where an export goes: a folder the person picks; the crash's own folder is created inside.
@MainActor
enum CrashExportPanel {
    static func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "crashes.export.panel")
        return panel.runModal() == .OK ? panel.url : nil
    }
}
