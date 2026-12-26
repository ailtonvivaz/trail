import SwiftUI
import TrailClient
import TrailMirror

/// Settings › Platforms › iOS: Trail Microphone's state and the actions it offers. Changing it
/// goes through the shared confirmation, which names the open simulators.
struct MicrophoneDriverRow: View {
    @Bindable var controller: MicrophoneDriverController

    var body: some View {
        SettingsRow(title: "settings.platforms.ios.microphone.title", subtitle: subtitle) {
            let icon = icon
            Image(symbol: icon.name).foregroundStyle(icon.style)
        } trailing: {
            trailing
        }
        .task { await controller.follow() }
        .microphoneDriverConfirmation(
            $controller.pendingChange,
            simulators: controller.openSimulatorNames
        ) { change, restartSimulators in
            controller.perform(change, restartSimulators: restartSimulators)
        }
        if let error = controller.presentedError {
            Text(error.localizationKey)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if controller.isWorking {
            ProgressView().controlSize(.small)
        } else {
            HStack {
                if !controller.simulatorsWithoutSound.isEmpty {
                    Button("settings.platforms.ios.microphone.restart") { controller.restartSimulatorsWithoutSound() }
                }
                if let change = controller.offeredChange {
                    Button(buttonTitle(for: change)) { controller.confirmChange() }
                }
            }
        }
    }

    private func buttonTitle(for change: MicrophoneDriverChange) -> LocalizedStringResource {
        switch change {
        case .install: "settings.platforms.ios.microphone.install"
        case .update: "settings.platforms.ios.microphone.update"
        case .remove: "settings.platforms.ios.microphone.remove"
        }
    }

    private var subtitle: LocalizedStringResource? {
        switch controller.work {
        case .change(.install, false): return "settings.platforms.ios.microphone.installing"
        case .change(.update, false): return "settings.platforms.ios.microphone.updating"
        case .change(.remove, false): return "settings.platforms.ios.microphone.removing"
        case .change(.install, true): return "settings.platforms.ios.microphone.installing_restarting"
        case .change(.update, true): return "settings.platforms.ios.microphone.updating_restarting"
        case .change(.remove, true): return "settings.platforms.ios.microphone.removing_restarting"
        case .restartingSimulators: return "settings.platforms.ios.microphone.restarting"
        case nil: break
        }
        let silenced = controller.simulatorsWithoutSound
        if !silenced.isEmpty {
            let names = silenced.map(\.name).formatted(.list(type: .and))
            return silenced.count == 1
                ? "settings.platforms.ios.microphone.no_sound_one \(names)"
                : "settings.platforms.ios.microphone.no_sound_other \(names)"
        }
        switch controller.state?.status {
        case .installed: return "settings.platforms.ios.microphone.installed"
        case .missing: return "settings.platforms.ios.microphone.missing"
        case .outdated: return "settings.platforms.ios.microphone.outdated"
        case .notLoaded: return "settings.platforms.ios.microphone.not_loaded"
        case nil: return nil
        }
    }

    private var icon: (name: String, style: AnyShapeStyle) {
        if controller.work == nil, !controller.simulatorsWithoutSound.isEmpty {
            return ("trail.sound-off", AnyShapeStyle(.orange))
        }
        switch controller.state?.status {
        case .installed: return ("trail.success-fill", AnyShapeStyle(.green))
        case .outdated, .notLoaded: return ("trail.warning-fill", AnyShapeStyle(.orange))
        case .missing, nil: return ("trail.microphone", AnyShapeStyle(.secondary))
        }
    }
}
