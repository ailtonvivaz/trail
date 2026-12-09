import AppKit
import SwiftUI

/// React Native as Metro reports it for the selected app. Only shown
/// once Metro lists the app: a native app and a React Native app without Metro answer the same.
struct ApplicationReactNativeSection: View {
    let status: DesktopReactNativeStatus
    let reconnect: () async -> Void

    var body: some View {
        Section {
            if status.isDisplaced {
                ReactNativeDisplacedRow(reconnect: reconnect)
            }
            if let version = status.reactNativeVersion {
                LabeledContent("apps.react_native.version", value: version)
            }
            LabeledContent("apps.react_native.inspection") {
                Label(stateKey, systemImage: "circle.fill")
                    .foregroundStyle(status.isConnected ? .green : .orange)
                    .labelStyle(InfoStatusLabelStyle())
            }
            if let metro = status.metro {
                LabeledContent("apps.react_native.metro") {
                    Text(metro).monospaced().textSelection(.enabled)
                }
            }
        } header: {
            Text("apps.react_native")
        } footer: {
            if let footerKey {
                Text(footerKey)
            }
        }
    }

    private var stateKey: LocalizedStringResource {
        switch status.state {
        case .connected: "apps.react_native.state.connected"
        case .ambiguousTarget: "apps.react_native.state.ambiguous"
        case .displaced: "apps.react_native.state.displaced"
        case .noMetro, .targetNotFound: "apps.react_native.state.unavailable"
        }
    }

    private var footerKey: LocalizedStringResource? {
        switch status.state {
        case .ambiguousTarget: "apps.react_native.footer.ambiguous"
        case .connected, .displaced: status.singleDebugger ? "apps.react_native.footer.single_debugger" : nil
        case .noMetro, .targetNotFound: nil
        }
    }
}

/// A path on the Mac, whole on hover, copied or shown in the Finder from its context menu.
struct ApplicationPathRow: View {
    let title: LocalizedStringResource
    let path: String

    var body: some View {
        LabeledContent {
            RevealablePathView(path: path)
        } label: {
            Text(title)
        }
        .contextMenu {
            Button("apps.copy_path", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            Button("apps.reveal_in_finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
    }
}
