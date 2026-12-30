import SwiftUI
import TrailMirror

struct NetworkFlowRow: View {
    let flow: DesktopNetworkFlow

    private var subtitle: String {
        if flow.addressWithheld {
            return flow.responseBody?.contentType ?? flow.requestBody?.contentType ?? "HTTP"
        }
        return flow.host ?? flow.url ?? flow.id
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: flow.method ?? "—")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(methodColor)
                .frame(width: 48, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                (flow.addressWithheld ? Text("instance.network.hidden") : Text(verbatim: flow.endpoint ?? flow.id))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                if let failure = flow.failure, failure.kind == .cancelled {
                    // The app left the request (a screen closed, a download dropped): not an error.
                    Image(symbol: "trail.error")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("network.flow.cancelled"))
                        .help(Text("network.flow.cancelled_help"))
                } else if let failure = flow.failure {
                    Image(symbol: "trail.warning-fill")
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
