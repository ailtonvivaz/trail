import AppKit
import SwiftUI
import TrailMirror

/// One log entry on its own page (pushed like a Network flow): compact header, then the message in
/// a text view that only lays out what is visible, so a 2 MB JSON scrolls like a short line.
struct LogsDetailView: View {
    @Bindable var controller: LogsController
    let recordID: UInt64
    @Binding var path: [UInt64]

    @State private var mode: Mode = .text
    @State private var formatted = true
    @State private var wraps = true
    @State private var shown: Shown?

    private enum Mode: Hashable { case text, tree }

    /// The text currently in the view, decided off the main thread.
    private struct Shown: Sendable {
        let text: String
        let isJSON: Bool
    }

    private struct LoadKey: Hashable {
        let id: UInt64
        let formatted: Bool
    }

    /// Display order (newest last), for ⌘↑ / ⌘↓.
    private var rows: [DesktopLogRecord] { controller.presentedRecords.reversed() }
    private var record: DesktopLogRecord? { controller.presentationRecords.first { $0.id == recordID } }
    private var index: Int? { rows.firstIndex { $0.id == recordID } }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            if let record {
                header(record.entry)
                if let javascript = record.entry.javascript, !javascript.stack.isEmpty {
                    LogsStackView(detail: javascript)
                }
                Divider()
                if record.entry.shape.isLarge {
                    largeNotice(record.entry)
                    Divider()
                }
                message(record.entry)
            } else {
                ContentUnavailableView("logs.record_gone", systemImage: "text.badge.xmark")
            }
        }
        .safeAreaBar(edge: .bottom) {
            if let record { actionBar(record.entry) }
        }
        .navigationBarBackButtonHidden()
        .task(id: LoadKey(id: recordID, formatted: formatted)) { await load() }
        .accessibilityIdentifier("logs.detail")
    }

    // MARK: Header

    private var navigationBar: some View {
        HStack {
            Button("logs.title", systemImage: "chevron.backward") { path.removeAll() }
                .buttonStyle(.borderless)
                .keyboardShortcut(.escape, modifiers: [])
                .accessibilityIdentifier("logs.detail.close")
            Spacer()
            ControlGroup {
                Button("logs.previous", systemImage: "chevron.up") { step(-1) }
                    .disabled(index == nil || index == 0)
                    .keyboardShortcut(.upArrow, modifiers: [.command])
                Button("logs.next", systemImage: "chevron.down") { step(1) }
                    .disabled(index == nil || index == rows.count - 1)
                    .keyboardShortcut(.downArrow, modifiers: [.command])
            }
            .controlGroupStyle(.navigation)
            .fixedSize()
            .help(Text("logs.navigate_help"))
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func header(_ entry: DesktopLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(entry.severity.localizedTitle)
                } icon: {
                    Image(symbol: entry.severity.systemImage)
                }
                .foregroundStyle(entry.severity.color)
                .fontWeight(.semibold)
                Spacer()
                Text(verbatim: entry.shortTimestamp)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    if entry.source == .javascript {
                        Label {
                            Text(entry.javascript?.isException == true ? "logs.uncaught_exception" : "logs.javascript_console")
                        } icon: {
                            Image(systemName: "curlybraces")
                        }
                    } else {
                        Text(verbatim: [entry.subsystem, entry.category ?? entry.tag].compactMap { $0 }.joined(separator: " · "))
                    }
                    Spacer()
                    if let badge = entry.shape.badge {
                        Text(badge)
                    } else {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(entry.shape.bytes), countStyle: .file))
                    }
                }
                Text(verbatim: processLine(entry))
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func processLine(_ entry: DesktopLogEntry) -> String {
        var parts: [String] = []
        if let process = entry.process {
            parts.append(entry.processID.map { "\(process) (\($0))" } ?? process)
        }
        if let thread = entry.threadID {
            parts.append("thread 0x\(String(thread, radix: 16))")
        }
        return parts.joined(separator: " · ")
    }

    private func largeNotice(_ entry: DesktopLogEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("logs.showing_head \(Self.size(DesktopLogMessageShape.headBytes)) \(Self.size(entry.shape.bytes))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("logs.open_in_editor") { LogsEditor.open(entry, id: recordID) }
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    // MARK: Message

    @ViewBuilder
    private func message(_ entry: DesktopLogEntry) -> some View {
        if mode == .tree, entry.shape.isJSON {
            if entry.shape.isLarge {
                ContentUnavailableView {
                    Label("logs.tree_too_large", symbol: "trail.elements")
                } description: {
                    Text("logs.tree_too_large_description \(Self.size(entry.shape.bytes))")
                } actions: {
                    Button("logs.open_in_editor") { LogsEditor.open(entry, id: recordID) }
                }
            } else {
                LogsJSONTree(entry: entry, id: recordID)
            }
        } else if let shown {
            LogsMessageView(text: shown.text, highlightsJSON: shown.isJSON, wraps: wraps)
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func actionBar(_ entry: DesktopLogEntry) -> some View {
        HStack(spacing: 8) {
            if entry.shape.isJSON {
                Picker("logs.view_mode", selection: $mode) {
                    Label("logs.view.text", symbol: "trail.logs").tag(Mode.text)
                    Label("logs.view.tree", symbol: "trail.elements").tag(Mode.tree)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(Text("logs.view_help"))
            }

            Spacer()

            Group {
                if entry.shape.isJSON {
                    Toggle(isOn: $formatted) { Label("logs.format_json", systemImage: "curlybraces") }
                        .help(Text(formatted ? "logs.show_as_received" : "logs.format_json"))
                        .disabled(mode == .tree)
                }
                Toggle(isOn: $wraps) { Label("logs.wrap", systemImage: "arrow.turn.down.left") }
                    .help(Text(wraps ? "logs.no_wrap" : "logs.wrap"))
                    .disabled(mode == .tree)

                Button { LogsPasteboard.copy(entry.message) } label: {
                    Label("logs.copy_message", systemImage: "doc.on.doc")
                }
                .help(Text("logs.copy_message"))

                Menu {
                    Button("logs.copy_raw", systemImage: "doc.plaintext") { LogsPasteboard.copy(entry.raw) }
                    Button("logs.open_in_editor", symbol: "trail.open") {
                        LogsEditor.open(entry, id: recordID)
                    }
                } label: {
                    Label("logs.more", systemImage: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .help(Text("logs.more"))
            }
            .toggleStyle(.button)
            .labelStyle(LogsIconLabelStyle())
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Helpers

    private static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func step(_ offset: Int) {
        guard let index, rows.indices.contains(index + offset) else { return }
        path = [rows[index + offset].id]
    }

    private func load() async {
        guard let entry = record?.entry else { return }
        let message = entry.message
        let shape = entry.shape
        let pretty = formatted
        shown = await Task.detached(priority: .userInitiated) {
            var text = message
            var json = false
            if case let .json(offset) = shape.payload {
                json = true
                if pretty { text = LogsJSON.pretty(message, offset: offset) ?? message }
            }
            if shape.isLarge, text.utf8.count > DesktopLogMessageShape.headBytes {
                text = String(decoding: text.utf8.prefix(DesktopLogMessageShape.headBytes), as: UTF8.self) + "\n…"
            }
            return Shown(text: text, isJSON: json)
        }.value
    }
}

// MARK: - JSON

enum LogsJSON {
    /// Keeps the text before the JSON ("Response /v2/…:") on its own line and re-indents the rest
    /// token by token: re-serializing would rewrite values (189.90 came back as 189.90000000000001)
    /// and reorder keys, and the log must show what the app wrote.
    static func pretty(_ message: String, offset: Int) -> String? {
        let utf8 = Array(message.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count * 2)
        var depth = 0
        var inString = false
        var escaped = false
        func newline() {
            out.append(UInt8(ascii: "\n"))
            out.append(contentsOf: repeatElement(UInt8(ascii: " "), count: depth * 2))
        }
        var index = offset
        while index < utf8.count {
            let byte = utf8[index]
            index += 1
            if inString {
                out.append(byte)
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""):
                inString = true
                out.append(byte)
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                out.append(byte)
                // An empty container stays on one line.
                let close: UInt8 = byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
                if index < utf8.count, utf8[index] == close {
                    out.append(close)
                    index += 1
                } else {
                    depth += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth = max(0, depth - 1)
                newline()
                out.append(byte)
            case UInt8(ascii: ","):
                out.append(byte)
                newline()
            case UInt8(ascii: ":"):
                out.append(contentsOf: [byte, UInt8(ascii: " ")])
            case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                break
            default:
                out.append(byte)
            }
        }
        guard !inString, depth == 0 else { return nil }
        let prefix = String(decoding: utf8[..<offset], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let body = String(decoding: out, as: UTF8.self)
        return prefix.isEmpty ? body : prefix + "\n" + body
    }

    static func object(_ entry: DesktopLogEntry) -> Any? {
        guard case let .json(offset) = entry.shape.payload else { return nil }
        return try? JSONSerialization.jsonObject(
            with: Data(entry.message.utf8.dropFirst(offset)),
            options: [.fragmentsAllowed]
        )
    }
}

/// Collapsible tree of the JSON; children are built only when a node opens.
/// The call stack of a JavaScript entry: the app's frames first-class, React and polyfill
/// frames dimmed. Collapsed to its first app frame until opened.
private struct LogsStackView: View {
    let detail: DesktopJavaScriptDetail
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(detail.stack.enumerated()), id: \.offset) { _, frame in
                    LogsStackFrameRow(frame: frame)
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 4) {
                Text("logs.stack")
                if let origin = detail.origin, let location = origin.shortLocation {
                    Text(verbatim: "·")
                    Text(verbatim: location).monospaced()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .accessibilityIdentifier("logs.detail.stack")
    }
}

private struct LogsStackFrameRow: View {
    let frame: DesktopJavaScriptFrame

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: frame.functionName ?? "(anonymous)")
                .fontWeight(frame.isInternal ? .regular : .medium)
            Spacer(minLength: 8)
            Text(verbatim: frame.shortLocation ?? "—")
                .foregroundStyle(.secondary)
        }
        .font(.caption.monospaced())
        .foregroundStyle(frame.isInternal ? .tertiary : .primary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(frame.fullLocation ?? "")
        .contextMenu {
            if let location = frame.fullLocation {
                Button("logs.copy_location", systemImage: "doc.on.doc") { LogsPasteboard.copy(location) }
            }
            if let file = LogsSourceFile(frame.path) {
                Button("logs.open_source", systemImage: "folder") { file.open() }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A stack frame's file, opened only when it is a plain JavaScript/TypeScript source file.
///
/// The path comes from the app's inspector and Metro, so it is not trusted: symlinks are
/// resolved, and bundles, directories, executables and any other extension are refused, so a
/// forged frame cannot make the Desktop launch an app or a script.
struct LogsSourceFile {
    static let sourceExtensions: Set<String> = ["js", "jsx", "ts", "tsx", "mjs", "cjs", "json"]

    let url: URL

    init?(_ path: String?) {
        guard let path, path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard Self.sourceExtensions.contains(url.pathExtension.lowercased()),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey, .isExecutableKey]),
              values.isRegularFile == true, values.isPackage != true, values.isExecutable != true
        else { return nil }
        self.url = url
    }

    /// Shows the file in Finder rather than handing it to whatever app claims the type.
    func open() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

private struct LogsJSONTree: View {
    let entry: DesktopLogEntry
    let id: UInt64
    @State private var root: [LogsJSONNode] = []

    var body: some View {
        List {
            OutlineGroup(root, children: \.children) { node in
                HStack(spacing: 6) {
                    Text(verbatim: node.key)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(verbatim: node.summary)
                        .foregroundStyle(node.valueColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .font(.caption.monospaced())
                .contextMenu {
                    Button("logs.copy_value", systemImage: "doc.on.doc") { LogsPasteboard.copy(node.copyText) }
                    Button("logs.copy_path", symbol: "trail.route") {
                        LogsPasteboard.copy(node.id)
                    }
                }
            }
        }
        .listStyle(.inset)
        .task(id: id) {
            root = LogsJSON.object(entry).map { LogsJSONNode.children(of: $0, path: "$") ?? [] } ?? []
        }
    }
}

private struct LogsJSONNode: Identifiable {
    let id: String
    let key: String
    let value: Any

    var children: [LogsJSONNode]? { Self.children(of: value, path: id) }

    static func children(of value: Any, path: String) -> [LogsJSONNode]? {
        if let object = value as? [String: Any] {
            return object.keys.sorted().map { LogsJSONNode(id: "\(path).\($0)", key: $0, value: object[$0] as Any) }
        }
        if let array = value as? [Any] {
            return array.enumerated().map {
                LogsJSONNode(id: "\(path)[\($0.offset)]", key: "[\($0.offset)]", value: $0.element)
            }
        }
        return nil
    }

    var summary: String {
        switch value {
        case let object as [String: Any]: "{ \(object.count) }"
        case let array as [Any]: "[ \(array.count) ]"
        case let string as String: "\"\(string)\""
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): number.boolValue ? "true" : "false"
        case let number as NSNumber: number.stringValue
        case is NSNull: "null"
        default: "\(value)"
        }
    }

    var valueColor: Color {
        switch value {
        case is [String: Any], is [Any], is NSNull: .secondary
        case is String: .red
        default: .blue
        }
    }

    var copyText: String {
        if value is [String: Any] || value is [Any],
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        return (value as? String) ?? summary
    }
}

// MARK: - Text view

/// `NSTextView` (TextKit 2): lays out only the visible part, find bar with ⌘F, real selection.
struct LogsMessageView: NSViewRepresentable {
    let text: String
    let highlightsJSON: Bool
    let wraps: Bool

    var editor: Binding<String>? = nil

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: String?
        var wraps: Bool?
        var editor: Binding<String>?
        var applying = false
        var highlightsJSON = false

        func textDidChange(_ notification: Notification) {
            guard !applying, let editor, let view = notification.object as? NSTextView,
                  !view.hasMarkedText() else { return }
            let source = view.string
            text = source
            editor.wrappedValue = source
            // Change only the attributes, preserving the insertion point and undo history.
            guard let storage = view.textStorage else { return }
            applying = true
            defer { applying = false }
            let styled = LogsMessageView.styled(source, json: highlightsJSON)
            storage.beginEditing()
            styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { style, range, _ in
                storage.setAttributes(style, range: range)
            }
            storage.endEditing()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        let view = scroll.documentView as! NSTextView
        view.isEditable = editor != nil
        if editor != nil {
            context.coordinator.editor = editor
            view.delegate = context.coordinator
            view.isRichText = false
            view.allowsUndo = true
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false
            view.isContinuousSpellCheckingEnabled = false
            view.setAccessibilityLabel(String(localized: "push.json_editor"))
        }
        view.isSelectable = true
        view.drawsBackground = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = editor == nil ? NSSize(width: 8, height: 10) : NSSize(width: 0, height: 8)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        context.coordinator.editor = editor
        context.coordinator.highlightsJSON = highlightsJSON
        if context.coordinator.text != text, editor == nil || !view.hasMarkedText() {
            context.coordinator.applying = true
            context.coordinator.text = text
            view.textStorage?.setAttributedString(Self.styled(text, json: highlightsJSON))
            context.coordinator.applying = false
            view.scroll(.zero)
        }
        if context.coordinator.wraps != wraps, let container = view.textContainer {
            context.coordinator.wraps = wraps
            scroll.hasHorizontalScroller = !wraps
            view.isHorizontallyResizable = !wraps
            container.widthTracksTextView = wraps
            if wraps {
                container.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
                view.frame.size.width = scroll.contentSize.width
            } else {
                container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            }
        }
    }

    private static let keyPattern = try! NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*"(?=\s*:)"#)
    private static let stringPattern = try! NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
    private static let literalPattern = try! NSRegularExpression(
        pattern: #"(?<![\w"])(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null)(?![\w"])"#
    )

    /// Xcode-like: strings red, numbers and literals blue, keys plain.
    private static func styled(_ text: String, json: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ])
        guard json else { return result }
        let range = NSRange(location: 0, length: result.length)
        for match in literalPattern.matches(in: text, range: range) {
            result.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: match.range)
        }
        for match in stringPattern.matches(in: text, range: range) {
            result.addAttribute(.foregroundColor, value: NSColor.systemRed, range: match.range)
        }
        for match in keyPattern.matches(in: text, range: range) {
            result.addAttribute(.foregroundColor, value: NSColor.labelColor, range: match.range)
        }
        return result
    }
}

// MARK: - Editor

enum LogsEditor {
    /// Writes the whole message to a temporary file and opens it in the default app for its type.
    static func open(_ entry: DesktopLogEntry, id: UInt64) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Trail-log-\(id).\(entry.shape.isJSON ? "json" : "txt")")
        var text = entry.message
        if case let .json(offset) = entry.shape.payload, let pretty = LogsJSON.pretty(text, offset: offset) {
            text = pretty
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.open(url)
        } catch {
            DesktopLog.runtime.debug(
                "Could not write log entry for the editor error=\(error: error)"
            )
        }
    }
}
