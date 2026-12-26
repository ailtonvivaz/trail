import SwiftUI
import TrailClient
import TrailMirror

/// Settings › General: Launch at Login, Keep in the menu bar (⌘Q closes only Trail Desktop), the
/// devices policy for quitting Trail completely, Recording (the device's sound in a video), and Diagnostics export. The quit settings live in
/// the daemon (`trail quit-settings`, MCP `trail_quit_settings`) and arrive by push.
struct GeneralSettingsPane: View {
    let state: DesktopAppState
    @Bindable var settings: DesktopSettingsController

    var body: some View {
        SettingsPage {
            Section {
                LaunchAtLoginToggle(settings: settings)

                Toggle(
                    isOn: Binding(
                        get: { settings.shownQuitSettings.keepInMenuBar },
                        set: { settings.setKeepInMenuBar($0) }
                    )
                ) {
                    Text("settings.general.keep_in_menu_bar")
                    Text("settings.general.keep_in_menu_bar.subtitle")
                }

                LaunchAtLoginStatusRows(settings: settings)
            }

            Section("settings.general.quit_section") {
                Picker(
                    "settings.general.quit.devices_label",
                    selection: Binding(
                        get: { settings.shownQuitSettings.devicesOnQuit },
                        set: { settings.setQuitDevicesPolicy($0) }
                    )
                ) {
                    ForEach(TrailQuitDevicesPolicy.allCases, id: \.self) { policy in
                        Text(policy.localizedTitle).tag(policy)
                    }
                }

                if let error = settings.quitSettingsError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            RecordingSettingsSection(settings: settings)

            Section("settings.general.diagnostics_section") {
                LabeledContent {
                    HStack(spacing: 8) {
                        if state.diagnostics.isExporting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("settings.general.diagnostics.export") {
                            state.diagnostics.export()
                        }
                        .disabled(!state.diagnostics.isAvailable)
                    }
                } label: {
                    Text("settings.general.diagnostics.archive")
                    Text("settings.general.diagnostics.archive_subtitle")
                }
            }
        }
    }
}

/// Settings › General › Recording: whether a screen video records the device's sound. The setting lives in
/// the daemon (`captureSettings` topic). Turning it on is the gesture that makes macOS ask for System Audio
/// Recording; a denial shows the same row as the Local Network's in Settings › Remote.
private struct RecordingSettingsSection: View {
    @Bindable var settings: DesktopSettingsController

    var body: some View {
        Section("settings.general.recording.section") {
            Toggle(
                isOn: Binding(
                    get: { settings.shownRecordsDeviceSound },
                    set: { settings.setRecordsDeviceSound($0) }
                )
            ) {
                Text("settings.general.recording.device_sound")
                Text(
                    "settings.general.recording.device_sound_footnote \(TrailDeviceSoundRequirement.minimumIOSMajorVersion) \(TrailDeviceSoundRequirement.minimumAndroidMajorVersion)"
                )
            }

            if settings.isSystemAudioDenied {
                SettingsRow(
                    title: "settings.general.recording.audio_denied.title",
                    subtitle: "settings.general.recording.audio_denied.detail"
                ) {
                    Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
                } trailing: {
                    Button("settings.general.recording.audio_denied.action") {
                        settings.openSystemAudioSettings()
                    }
                }
            }

            if let error = settings.captureSettingsError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
