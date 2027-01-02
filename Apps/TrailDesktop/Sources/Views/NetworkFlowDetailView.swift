import AppKit
import Charts
import SwiftUI
import TrailMirror

/// One request, pushed over the list: back and copy on top, then failure, summary, timing,
/// headers and bodies. Events carry a body summary; the bytes are read from the daemon on demand.
struct NetworkFlowDetailView: View {
    let flow: DesktopNetworkFlow
    var readBody: (DesktopNetworkBodyReference) async throws -> Data
    var close: () -> Void

    var body: some View {
        Form {
            Section {
                Button("network.requests", systemImage: "chevron.backward", action: close)
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.escape, modifiers: [])
                if flow.url != nil || flow.requestHeadersText != nil || flow.responseHeadersText != nil {
                    copyMenu
                }
            }

            if let failure = flow.failure {
                Section("network.detail.error") {
                    LabeledContent("network.detail.failure_stage") { Text(verbatim: failure.stage.rawValue) }
                    if let kind = failure.kind {
                        LabeledContent("network.detail.failure_kind") { Text(verbatim: kind.rawValue) }
                    }
                    if let code = failure.code {
                        LabeledContent("network.detail.error_code") {
                            Text(verbatim: code).textSelection(.enabled)
                        }
                    }
                    Text(verbatim: failure.message)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            summary

            if let timing = flow.timing, !timing.phases.isEmpty {
                Section("network.detail.timing") {
                    NetworkTimingChart(timing: timing)
                }
            }

            if let headers = flow.requestHeaders, !headers.isEmpty {
                NetworkHeadersSection(title: "network.detail.request_headers", headers: headers)
            }
            if let body = flow.requestBody {
                NetworkBodySection(title: "network.detail.request_body", summary: body, readBody: readBody)
            }
            if let headers = flow.responseHeaders, !headers.isEmpty {
                NetworkHeadersSection(title: "network.detail.response_headers", headers: headers)
            }
            if let body = flow.responseBody {
                NetworkBodySection(title: "network.detail.response_body", summary: body, readBody: readBody)
            }
        }
        .formStyle(.grouped)
        .navigationBarBackButtonHidden()
    }

    private var copyMenu: some View {
        Menu("network.copy", systemImage: "doc.on.doc") {
            if let url = flow.url {
                Button("network.copy.url") { NetworkPasteboard.copy(url) }
            }
            if let headers = flow.requestHeadersText {
                Button("network.copy.request_headers") { NetworkPasteboard.copy(headers) }
            }
            if let headers = flow.responseHeadersText {
                Button("network.copy.response_headers") { NetworkPasteboard.copy(headers) }
            }
            if let command = flow.cURLCommandWithoutBody {
                Divider()
                Button("network.copy.curl_without_body") { NetworkPasteboard.copy(command) }
            }
        }
        .menuStyle(.borderlessButton)
    }

    private var summary: some View {
        Section("network.detail.summary") {
            if let url = flow.url {
                LabeledContent("network.detail.url") {
                    Text(verbatim: url)
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            } else if flow.addressWithheld {
                LabeledContent("network.detail.url") {
                    Text("instance.network.hidden").foregroundStyle(.secondary)
                }
            }
            if let method = flow.method {
                LabeledContent("network.detail.method") { Text(verbatim: method) }
            }
            LabeledContent("network.detail.status") {
                if let status = flow.status {
                    Text(verbatim: [String(status), flow.statusText].compactMap { $0 }.joined(separator: " "))
                        .foregroundStyle(NetworkStatusStyle.color(status))
                } else if flow.failure != nil {
                    Text("network.detail.no_response").foregroundStyle(.red)
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("network.flow.pending").foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent("network.detail.time") {
                if let date = NetworkFormat.date(flow.firstObservedAt) {
                    Text(date, format: .dateTime.hour().minute().second())
                } else {
                    Text(verbatim: flow.firstObservedAt)
                }
            }
            if let duration = flow.durationMilliseconds {
                LabeledContent("network.detail.duration") { Text(verbatim: NetworkFormat.milliseconds(duration)) }
            }
            if let type = flow.responseBody?.contentType ?? flow.requestBody?.contentType {
                LabeledContent("network.detail.content_type") { Text(verbatim: type) }
            }
            if flow.requestBody != nil || flow.responseBody != nil {
                LabeledContent("network.detail.size") {
                    Text("network.detail.size_value \(NetworkFormat.bytes(flow.requestBody?.byteCount)) \(NetworkFormat.bytes(flow.responseBody?.byteCount))")
                }
            }
        }
    }
}

enum NetworkPasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

enum NetworkStatusStyle {
    static func color(_ status: Int) -> Color {
        switch status {
        case 200..<300: .green
        case 300..<400: .secondary
        case 400..<500: .orange
        default: .red
        }
    }
}

enum NetworkFormat {
    static func milliseconds(_ value: Double) -> String {
        if value >= 1_000 {
            return Duration.milliseconds(value).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
        }
        return Duration.milliseconds(value).formatted(.units(allowed: [.milliseconds]))
    }

    static func bytes(_ value: Int?) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value ?? 0), countStyle: .file)
    }

    static func date(_ iso: String) -> Date? {
        (try? Date(iso, strategy: .iso8601)) ?? (try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

private struct NetworkTimingChart: View {
    let timing: DesktopNetworkTiming

    private var total: Double {
        timing.totalMilliseconds ?? timing.phases.map { $0.startMilliseconds + $0.durationMilliseconds }.max() ?? 0
    }

    var body: some View {
        Chart(timing.phases) { phase in
            BarMark(
                xStart: .value("network.detail.start", phase.startMilliseconds),
                xEnd: .value("network.detail.end", phase.startMilliseconds + phase.durationMilliseconds),
                y: .value("network.detail.phase", phase.kind.title),
                height: .fixed(14)
            )
            .foregroundStyle(by: .value("network.detail.phase", phase.kind.title))
        }
        .chartYAxis(.hidden)
        .chartLegend(position: .bottom, alignment: .leading)
        .chartXScale(domain: 0...max(total, 1))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let milliseconds = value.as(Double.self) {
                        Text(verbatim: NetworkFormat.milliseconds(milliseconds)).font(.caption2)
                    }
                }
            }
        }
        .frame(height: CGFloat(timing.phases.count) * 22 + 56)
        .padding(.vertical, 4)
        ForEach(timing.phases) { phase in
            LabeledContent(phase.kind.title) { Text(verbatim: NetworkFormat.milliseconds(phase.durationMilliseconds)) }
        }
        LabeledContent("network.detail.total") { Text(verbatim: NetworkFormat.milliseconds(total)) }
            .fontWeight(.medium)
    }
}

private extension DesktopNetworkTimingPhaseKind {
    var title: String {
        switch self {
        case .upload: String(localized: "network.phase.upload")
        case .wait: String(localized: "network.phase.wait")
        case .download: String(localized: "network.phase.download")
        }
    }
}

private struct NetworkHeadersSection: View {
    let title: LocalizedStringResource
    let headers: [String: [String]]
    @State private var expanded = false

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(headers.sorted(by: { $0.key < $1.key }), id: \.key) { name, values in
                    LabeledContent {
                        Text(verbatim: values.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    } label: {
                        Text(verbatim: name).font(.caption.monospaced().weight(.medium))
                    }
                }
            } label: {
                LabeledContent {
                    Text(headers.count, format: .number)
                } label: {
                    Text(title)
                }
            }
        }
    }
}

/// Type and size, then the captured bytes as the request or response carried them: JSON
/// formatted, text as text, an image as an image. Anything else stays a size.
private struct NetworkBodySection: View {
    let title: LocalizedStringResource
    let summary: DesktopNetworkBodySummary
    let readBody: (DesktopNetworkBodyReference) async throws -> Data

    @State private var content: NetworkBodyContent?
    @State private var failed = false

    var body: some View {
        Section(title) {
            if let contentType = summary.contentType {
                LabeledContent("network.detail.content_type") { Text(verbatim: contentType) }
            }
            LabeledContent("network.detail.body_size") { Text(verbatim: NetworkFormat.bytes(summary.byteCount)) }
            if summary.truncated {
                LabeledContent("network.detail.kept_size") {
                    Text(verbatim: NetworkFormat.bytes(summary.capturedByteCount))
                }
                Label("network.detail.body_truncated", symbol: "trail.warning")
                    .foregroundStyle(.orange)
            }
            if summary.reference != nil {
                preview
            }
        }
        .task(id: summary.reference) { await load() }
    }

    @ViewBuilder
    private var preview: some View {
        switch content {
        case nil where failed:
            Label("network.detail.body_unavailable", symbol: "trail.warning")
                .foregroundStyle(.secondary)
        case nil:
            ProgressView().controlSize(.small)
        case let .text(text)?:
            Text(verbatim: text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu {
                    Button("network.copy.body", systemImage: "doc.on.doc") { NetworkPasteboard.copy(text) }
                }
        case let .image(image)?:
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 240)
        case .binary?:
            Label("network.detail.body_binary", systemImage: "doc.zipper")
                .foregroundStyle(.secondary)
        case .empty?:
            Text("network.detail.body_empty").foregroundStyle(.secondary)
        }
    }

    private func load() async {
        guard let reference = summary.reference else { return }
        do {
            let data = try await readBody(reference)
            content = NetworkBodyContent(data: data, mediaType: reference.mediaType ?? summary.contentType)
            failed = false
        } catch is CancellationError {
            DesktopLog.tools.debug("Network body read cancelled")
        } catch {
            DesktopLog.tools.debug("Network body unavailable: \(error: error)")
            failed = true
        }
    }
}

/// How a captured body is shown. Text is capped so a large body does not stall the Form.
enum NetworkBodyContent {
    case empty
    case text(String)
    case image(NSImage)
    case binary

    static let maximumTextCharacters = 64 * 1_024

    init(data: Data, mediaType: String?) {
        let type = mediaType?.lowercased() ?? ""
        if data.isEmpty {
            self = .empty
        } else if type.hasPrefix("image/"), let image = NSImage(data: data) {
            self = .image(image)
        } else if let text = Self.text(data, type: type) {
            self = .text(text)
        } else {
            self = .binary
        }
    }

    private static func text(_ data: Data, type: String) -> String? {
        if type.contains("json") || type.isEmpty,
           let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
           JSONSerialization.isValidJSONObject(object),
           let pretty = try? JSONSerialization.data(
               withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
           ) {
            return cap(String(decoding: pretty, as: UTF8.self))
        }
        guard let string = String(data: data, encoding: .utf8) else { return nil }
        let textual = type.hasPrefix("text/") || type.contains("json") || type.contains("xml")
            || type.contains("javascript") || type.contains("x-www-form-urlencoded") || type.isEmpty
        // Unknown types count as text only when nothing in them is a control character.
        guard textual || !string.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control && !["\n", "\r", "\t"].contains($0)
        }) else { return nil }
        return cap(string)
    }

    private static func cap(_ text: String) -> String {
        text.count > maximumTextCharacters ? String(text.prefix(maximumTextCharacters)) + "\n…" : text
    }
}
