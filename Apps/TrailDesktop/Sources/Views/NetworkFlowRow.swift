import SwiftUI

struct NetworkFlowRow: View {
    let flow: DesktopNetworkFlow

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: flow.method ?? "—")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(methodColor)
                .frame(width: 48, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: flow.endpoint ?? flow.id)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: flow.host ?? flow.url ?? flow.id)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                if let failure = flow.failure, failure.kind == .cancelled {
                    // The app left the request (a screen closed, a download dropped): not an error.
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("network.flow.cancelled"))
                        .help(Text("network.flow.cancelled_help"))
                } else if let failure = flow.failure {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel(Text("network.flow.failed"))
                        .help(Text(verbatim: failure.message))
                } else if let status = flow.status {
                    Text(verbatim: String(status))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(NetworkStatusStyle.color(status))
                } else {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel(Text("network.flow.pending"))
                }
                if let duration = flow.durationMilliseconds {
                    Text(verbatim: NetworkFormat.milliseconds(duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var methodColor: Color {
        switch flow.method?.uppercased() {
        case "GET": .blue
        case "POST": .green
        case "PUT", "PATCH": .orange
        case "DELETE": .red
        default: .secondary
        }
    }
}
