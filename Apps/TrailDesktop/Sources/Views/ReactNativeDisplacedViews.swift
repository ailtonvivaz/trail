import SwiftUI

/// Another debugger (React Native DevTools) took an app that allows one debugger at a time, and
/// Trail waits for the user. A row for a grouped Form: Info, Network.
struct ReactNativeDisplacedRow: View {
    let reconnect: () async -> Void
    @State private var reconnecting = false

    var body: some View {
        LabeledContent {
            ReactNativeReconnectButton(reconnecting: $reconnecting, reconnect: reconnect)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("react_native.displaced.title")
                    Text("react_native.displaced.description")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "person.2.slash")
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct ReactNativeReconnectButton: View {
    @Binding var reconnecting: Bool
    let reconnect: () async -> Void

    var body: some View {
        Button {
            reconnecting = true
            Task {
                await reconnect()
                reconnecting = false
            }
        } label: {
            if reconnecting {
                ProgressView().controlSize(.small)
            } else {
                Text("react_native.reconnect")
            }
        }
        .disabled(reconnecting)
        .help(Text("react_native.reconnect_help"))
    }
}
