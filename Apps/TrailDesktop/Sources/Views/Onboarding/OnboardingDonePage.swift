import SwiftUI
import TrailClient
import TrailMirror

/// "All Set": the closing page, a bookend to the intro (the living background back, the brand mark large),
/// then one card per result of the setup, at most three: a platform (its name, how many simulators or emulators and
/// devices on the cable it has) ready, on its way (ring and percentage) or failed (Try Again), the agents. Nothing to start here: a card only finishes or
/// retries, never offers a Get. The one general choice worth making now sits under it, as in Settings.
/// The footer's button is the hand-off and never waits for a download. It reads the same state as the
/// sidebar footer and Settings (`platformSetup`, the agents, the devices); nothing here polls.
struct OnboardingDonePage: View {
    let controller: OnboardingController
    let state: DesktopAppState
    @State private var licenseRequest: LicenseRequest?

    /// The brand mark on this page: larger, lower, glowing (the window places it).
    static let markCenterY: CGFloat = 112
    static let markSize: CGFloat = 76

    private var setup: PlatformSetupController { state.platformSetup }

    private struct LicenseRequest: Identifiable {
        var platform: DevicePlatform
        var content: PlatformSetupRowContent
        var id: String { platform.rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Text("onboarding.done.title").font(.system(size: 28, weight: .bold))
                Text(lead).obLead()
            }
            .padding(.top, Self.markCenterY + Self.markSize / 2 + 18)
            .obEnter(0)
            VStack(spacing: 18) {
                if !cards.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(cards) { card($0) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Form {
                    Section {
                        // The switch of Settings › General, same copy.
                        LaunchAtLoginToggle(settings: state.settings)
                        LaunchAtLoginStatusRows(settings: state.settings)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .scrollDisabled(true)
                .frame(maxWidth: 520)
            }
            .padding(.top, 26)
            .obEnter(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 48)
        .sheet(item: $licenseRequest) { request in
            PlatformLicenseSheet(
                controller: setup, platform: request.platform, licenseIDs: request.content.licenseIDs,
                onAccept: {
                    PlatformSetupActions(controller: setup, platform: request.platform)
                        .perform(.start, content: request.content)
                    licenseRequest = nil
                }
            )
        }
    }

    private var lead: LocalizedStringResource {
        OnboardingPresentation.downloading(snapshot: setup.snapshot, skipped: controller.skipped).isEmpty
            ? "onboarding.done.lead" : "onboarding.done.lead_downloading"
    }

    private var cards: [OnboardingPresentation.DoneCard] {
        OnboardingPresentation.doneCards(
            snapshot: setup.snapshot, progress: { setup.progress(for: $0) },
            engine: { setup.engine(for: $0) }, skipped: controller.skipped,
            phone: state.onboardingPhone, devices: state.devices, agents: state.settings.agentSnapshots
        )
    }

    // MARK: Cards

    @ViewBuilder
    private func card(_ card: OnboardingPresentation.DoneCard) -> some View {
        switch card {
        case let .platform(platform, deviceCount, physicalCount, instances, platformState):
            tile(
                symbol: platform == .ios ? "trail.iphone" : "trail.android-phone",
                title: Text(platform == .ios ? "settings.platforms.ios" : "settings.platforms.android"),
                caption: platformCaption(platform, deviceCount: deviceCount, physicalCount: physicalCount, instances: instances)
            ) { platformStatus(platform, platformState) }
        case let .agents(connected):
            tile(
                symbol: "trail.agent", title: Text("settings.tab.agents"),
                caption: connected.isEmpty
                    ? Text("onboarding.done.agents_hint")
                    : Text(verbatim: connected.map(\.displayName).formatted(.list(type: .and)))
            ) {
                if connected.isEmpty {
                    Text("onboarding.done.agents_none").font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        ForEach(connected) { Image($0.symbolName).font(.system(size: 15)).accessibilityHidden(true) }
                    }
                }
            }
        }
    }

    /// Counts only, joined as a list ("2 emulators and 1 device"): many devices never grow the card.
    /// No count while the first simulator is still on its way ("0 simulators" says nothing).
    private func platformCaption(
        _ platform: DevicePlatform, deviceCount: Int, physicalCount: Int, instances: Bool
    ) -> Text? {
        var parts: [String] = []
        if deviceCount > 0 {
            parts.append(
                platform == .ios
                    ? String(localized: "onboarding.done.simulator_count \(deviceCount)")
                    : String(localized: "onboarding.done.emulator_count \(deviceCount)")
            )
        }
        if physicalCount > 0 { parts.append(String(localized: "onboarding.done.device_count \(physicalCount)")) }
        if instances { parts.append(String(localized: "instance_engine.title")) }
        return parts.isEmpty ? nil : Text(verbatim: parts.formatted(.list(type: .and)))
    }

    private func tile(
        symbol: String, title: Text, caption: Text?, @ViewBuilder status: () -> some View
    ) -> some View {
        GroupBox {
            VStack(spacing: 8) {
                Image(symbol: symbol).font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    .frame(height: 38)
                    .accessibilityHidden(true)
                VStack(spacing: 2) {
                    title.font(.headline).lineLimit(1)
                    if let caption {
                        caption.font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.center)
                    }
                }
                Spacer(minLength: 0)
                status().frame(minHeight: 22)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .frame(width: 168)
    }

    private var ready: some View {
        Label("platform_setup.ready", symbol: "trail.success-fill").font(.callout).foregroundStyle(.green)
    }

    /// Ready, the download finishing (ring and percentage), or a failure with Try Again; never a Get.
    @ViewBuilder
    private func platformStatus(_ platform: DevicePlatform, _ status: OnboardingPresentation.DoneCard.PlatformState) -> some View {
        switch status {
        case .ready:
            ready
        case .failed:
            if let retry = retryContent(platform), let title = retry.primary?.title {
                Button(title) { performRetry(platform, content: retry) }.controlSize(.small)
            }
        case let .downloading(fraction):
            if let fraction {
                HStack(spacing: 6) {
                    ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("onboarding.done.preparing").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Try Again

    private func retryContent(_ platform: DevicePlatform) -> PlatformSetupRowContent? {
        setup.entry(for: platform).flatMap {
            PlatformSetupRowContent.make(entry: $0, progress: setup.progress(for: platform))
        }
    }

    /// The row's own primary action (Try Again after a failure), through `PlatformSetupActions` like the
    /// Settings row and the sidebar footer, with the license sheet first when the plan needs one.
    private func performRetry(_ platform: DevicePlatform, content: PlatformSetupRowContent) {
        guard let action = content.primary?.action else { return }
        let actions = PlatformSetupActions(controller: setup, platform: platform)
        if action == .start, actions.requestsLicense(content) {
            licenseRequest = LicenseRequest(platform: platform, content: content)
            return
        }
        actions.perform(action, content: content)
    }
}

extension DevicePlatform {
    /// The platform's name on a setup row ("iOS Simulator", "Android Emulator").
    var setupTitle: LocalizedStringResource {
        switch self {
        case .ios: "platform_setup.title.ios"
        case .android: "platform_setup.title.android"
        }
    }
}
