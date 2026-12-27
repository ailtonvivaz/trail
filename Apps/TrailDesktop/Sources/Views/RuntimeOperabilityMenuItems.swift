import SwiftUI
import TrailMirror

/// The runtime's status and recovery actions, as menu items: the device sidebar's context menu
/// carries them, so the toolbar stays for working on the device.
struct RuntimeOperabilityMenuItems: View {
    let controller: DesktopRuntimeOperabilityController
    let perform: (DesktopRuntimeRecoveryAction) -> Void

    var body: some View {
        Section {
            Label {
                Text(controller.statusTitle)
            } icon: {
                Image(symbol: controller.statusSystemImage)
            }
            Text(activitySummary)
        }

        Section {
            ForEach(DesktopRuntimeRecoveryAction.allCases, id: \.self) { action in
                Button {
                    perform(action)
                } label: {
                    Label {
                        Text(action.localizedTitle)
                    } icon: {
                        Image(symbol: action.systemImage)
                    }
                }
            }
        }
    }

    private var activitySummary: LocalizedStringResource {
        let count = controller.activityCount
        return LocalizedStringResource("runtime.status.activity_count \(count)")
    }
}
