import AppKit
import SwiftUI
import TrailMirror

/// ⓘ on the substituted-Xcode row: nothing to do, plus the optional Terminal command that makes
/// the Xcode Trail uses the one the whole Mac uses.
struct XcodeSubstitutionInfoButton: View {
    /// The Xcode Trail uses (the one that can run the simulator).
    let inUseVersion: String
    /// `sudo xcode-select -s <in-use .app>`.
    let command: String
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(symbol: "trail.info")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(.secondary)
        .help("settings.platforms.more_information")
        .accessibilityLabel("settings.platforms.more_information")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("settings.platforms.xcode_substituted.info \(inUseVersion)")
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Button("settings.platforms.copy_command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .controlSize(.small)
            }
            .font(.callout)
            .padding(12)
            .frame(width: 320, alignment: .leading)
        }
    }
}

/// ⓘ button on a one-line advisory: the "how to" path opens in a popover.
struct AdvisoryPathButton: View {
    let path: LocalizedStringResource
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(symbol: "trail.info")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("settings.platforms.how_to_fix")
        .accessibilityLabel("settings.platforms.how_to_fix")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(path)
                .font(.callout)
                .padding(12)
                .fixedSize()
        }
    }
}

/// A physical device that needs attention: one line (name + summary), the ⓘ path to fix it, and
/// the routes it is reachable over as icons.
struct PhysicalDeviceAttentionRow: View {
    let device: DesktopPhysicalDeviceReadiness
    let pairing: DevicePairingController
    let isAndroid: Bool
    let transports: [DesktopDeviceTransport]

    private var guidance: PhysicalDeviceGuidance? {
        PhysicalDeviceGuidance(code: device.attentionCode, isAndroid: isAndroid)
    }

    var body: some View {
        let offersPreparation = !isAndroid && device.needsDeveloperImage
        SettingsRow(
            verbatimTitle: device.name,
            subtitle: offersPreparation ? "device.prepare.detail" : guidance?.title
        ) {
            Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
        } trailing: {
            HStack(spacing: 8) {
                if offersPreparation {
                    if pairing.preparingDevices.contains(device.deviceID) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("device.prepare.action") { pairing.prepareDevice(device.deviceID) }
                    }
                } else if let guidance {
                    AdvisoryPathButton(path: guidance.detail)
                }
                if transports.contains(.usb) {
                    Image(symbol: "trail.usb")
                        .foregroundStyle(.secondary)
                        .help("settings.platforms.transport.usb")
                        .accessibilityLabel("settings.platforms.transport.usb")
                }
                if transports.contains(.network) {
                    Image(symbol: "trail.wifi")
                        .foregroundStyle(.secondary)
                        .help("settings.platforms.transport.wifi")
                        .accessibilityLabel("settings.platforms.transport.wifi")
                }
            }
        }
    }
}

/// The adb local-network advisory: orange triangle, title, detail, Restart adb (a spinner while it
/// restarts). Shared by Settings and the sidebar footer popover.
struct ADBLocalNetworkAdvisoryRow: View {
    let pairing: DevicePairingController
    /// In the sidebar's narrow popover the action leaves the side (it squeezed the text to four
    /// lines): the text takes the full width and the popover puts the action in its bottom row.
    var actionInline = true

    private var detail: LocalizedStringResource {
        switch pairing.adbRestart {
        case .restarting: "wifi.connection.restarting_adb"
        case .failed: "wifi.connection.restart_adb_failed"
        case .idle: "surface.use.wifi_adb_local_network"
        }
    }

    var body: some View {
        SettingsRow(title: "sidebar.footer.local_network", subtitle: detail) {
            Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
        } trailing: {
            if pairing.adbRestart == .restarting {
                ProgressView().controlSize(.small)
            } else if actionInline {
                Button("wifi.connection.restart_adb") { pairing.restartADBServer() }
            }
        }
    }
}

/// Remote access is on and macOS denies Trail the Local Network: the same row in Settings › Remote
/// and in the sidebar's popover.
struct RemoteLocalNetworkAdvisoryRow: View {
    let controller: RemoteAccessController
    /// See `ADBLocalNetworkAdvisoryRow.actionInline`.
    var actionInline = true

    var body: some View {
        SettingsRow(title: "remote.local_network_denied.title", subtitle: "remote.local_network_denied.detail") {
            Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
        } trailing: {
            if actionInline {
                Button("remote.local_network_denied.action") { controller.openLocalNetworkSettings() }
            }
        }
    }
}

extension View {
    /// Keep errors visible even when a new Doctor result removes the device row.
    @MainActor
    func devicePreparationAlert(_ pairing: DevicePairingController) -> some View {
        alert("error.title", isPresented: Binding(
            get: { pairing.preparationError != nil },
            set: { if !$0 { pairing.preparationError = nil } }
        )) {
            Button("action.ok", role: .cancel) {}
        } message: {
            if let error = pairing.preparationError { Text(error) }
        }
    }
}
