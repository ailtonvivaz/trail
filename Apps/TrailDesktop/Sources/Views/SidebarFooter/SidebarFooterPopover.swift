import SwiftUI
import TrailClient

/// The popover body of a stack row: the Settings row of the item (same views, same copy, actions
/// drive state in place) with the text at full width, and a bottom row with the link to the Settings
/// tab the item lives in and, for an advisory, its action (beside the text it squeezed the text to
/// four lines in the 360 pt popover).
struct SidebarFooterPopover: View {
    var details: SidebarFooterItem.Details
    let state: DesktopAppState
    var openSettings: @MainActor (DesktopSettingsTab) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch details {
            case let .setup(platform):
                PlatformSetupRow(controller: state.platformSetup, platform: platform, title: nil)
            case .doctor:
                ADBLocalNetworkAdvisoryRow(pairing: state.pairing, actionInline: false)
            case .remoteLocalNetwork:
                if let remote = state.remoteAccess {
                    RemoteLocalNetworkAdvisoryRow(controller: remote, actionInline: false)
                }
            }
            HStack {
                settingsLink
                Spacer()
                action
            }
            // On the text's edge, past the row's 20 pt icon column and its 10 pt gap.
            .padding(.leading, 30)
        }
        .padding(12)
        .frame(width: 360)
    }

    private var settingsLink: some View {
        let isRemote = if case .remoteLocalNetwork = details { true } else { false }
        return Button(isRemote ? LocalizedStringResource("sidebar.footer.remote_settings") : "sidebar.footer.platforms_settings") {
            openSettings(isRemote ? .remoteAccess : .platforms)
            dismiss()
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .tint(.accentColor)
    }

    @ViewBuilder private var action: some View {
        switch details {
        case .setup:
            EmptyView()
        case .doctor:
            let pairing = state.pairing
            if pairing.adbRestart != .restarting {
                Button("wifi.connection.restart_adb") { pairing.restartADBServer() }
            }
        case .remoteLocalNetwork:
            if let remote = state.remoteAccess {
                Button("remote.local_network_denied.action") { remote.openLocalNetworkSettings() }
            }
        }
    }
}
