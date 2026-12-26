import SwiftUI
import TrailMirror

/// The Launch at Login switch of Settings › General, which the onboarding's last page shows too: the
/// same copy and the same controller call. It goes inside a grouped `Form` section.
struct LaunchAtLoginToggle: View {
    let settings: DesktopSettingsController

    var body: some View {
        Toggle(
            isOn: Binding(
                get: { settings.launchAtLoginStatus.isEnabled },
                set: { settings.setLaunchAtLogin($0) }
            )
        ) {
            Text("settings.general.launch_at_login")
            Text("settings.general.launch_at_login.subtitle")
        }
    }
}

/// What can follow the switch: the row that says macOS wants approval (with the way to Login Items),
/// and the error of the last attempt. Nothing shows while all is well.
struct LaunchAtLoginStatusRows: View {
    let settings: DesktopSettingsController

    var body: some View {
        if settings.launchAtLoginStatus == .requiresApproval {
            SettingsRow(
                title: "settings.general.launch_at_login.requires_approval",
                subtitle: "settings.general.launch_at_login.requires_approval_subtitle"
            ) {
                Image(symbol: "trail.warning-fill")
                    .foregroundStyle(.orange)
            } trailing: {
                Button("settings.general.launch_at_login.open_login_items") {
                    settings.openLoginItemsSettings()
                }
            }
        }

        if let error = settings.launchAtLoginError {
            Text(error)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
