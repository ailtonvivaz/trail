import SwiftUI
import TrailClient

/// "This Mac": the audio driver that lets Trail silence simulators and simulate their microphone. Optional:
/// Continue never waits for it.
struct OnboardingSoundCard: View {
    let setup: PlatformSetupController
    let driver: MicrophoneDriverController
    @State private var change: MicrophoneDriverChange?

    var body: some View {
        PlatformSetupRow(
            controller: setup, platform: .ios, title: "onboarding.sound.title",
            override: Self.content(status: driver.state?.status, work: driver.work, failed: driver.presentedError != nil),
            customAction: install
        )
        .task { await driver.follow() }
        .microphoneDriverConfirmation($change, simulators: driver.openSimulatorNames) { change, restart in
            driver.perform(change, restartSimulators: restart)
        }
    }

    /// The card already says what installing takes; it asks again only when open simulators lose their sound.
    private func install() {
        guard let offered = driver.prepareInstall() else { return }
        if driver.openSimulatorNames.isEmpty {
            driver.perform(offered, restartSimulators: false)
        } else {
            change = offered
        }
    }

    static func content(
        status: MicrophoneDriverState.Status?, work: MicrophoneDriverController.Work?, failed: Bool
    ) -> PlatformSetupRowContent {
        if work != nil {
            return .init(
                identity: "sound-installing", symbol: "arrow.down.circle", tint: .accentColor,
                detail: "onboarding.sound.installing", progress: .indeterminate
            )
        }
        if failed, status != .installed {
            return .init(
                identity: "sound-failed", symbol: "exclamationmark.triangle.fill", tint: .red,
                detail: "onboarding.sound.failed", failed: true,
                primary: .init(title: "onboarding.sound.try_again", action: .custom)
            )
        }
        switch status {
        case .installed:
            return .init(
                identity: "sound-installed", symbol: "checkmark.circle.fill", tint: .green,
                detail: "onboarding.sound.installed"
            )
        case .notLoaded:
            return .init(
                identity: "sound-not-loaded", symbol: "exclamationmark.triangle.fill", tint: .orange,
                detail: "settings.platforms.ios.microphone.not_loaded"
            )
        case .outdated:
            return .init(
                identity: "sound-outdated", symbol: "arrow.triangle.2.circlepath", tint: .orange,
                detail: "onboarding.sound.outdated",
                primary: .init(title: "settings.platforms.ios.microphone.update", action: .custom)
            )
        case .missing, nil:
            return .init(
                identity: "sound-missing", symbol: "speaker.slash", tint: .secondary,
                detail: "onboarding.sound.detail",
                primary: .init(title: "settings.platforms.ios.microphone.install", disabled: status == nil, action: .custom)
            )
        }
    }
}
