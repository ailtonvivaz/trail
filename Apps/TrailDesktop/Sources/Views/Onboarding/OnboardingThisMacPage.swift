import SwiftUI
import TrailClient
import TrailMirror

/// "This Mac": one card per platform with what Trail found (`PlatformSetupRow`, card density), the
/// total to download against the free disk, and the way to leave a platform for later. It reads the
/// same state as the sidebar footer and Settings › Platforms (the `platformSetup` topic); nothing
/// here polls or keeps a copy.
struct OnboardingThisMacPage: View {
    let controller: OnboardingController
    let state: DesktopAppState

    var body: some View {
        VStack(spacing: 0) {
            OnboardingPageHeader(title: "onboarding.mac.title", lead: "onboarding.mac.lead")
                .padding(.bottom, 18)
            OnboardingThisMacList(controller: controller, state: state)
                .frame(maxWidth: 580)
                .obEnter(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 48)
    }
}

struct OnboardingThisMacList: View {
    let controller: OnboardingController
    let state: DesktopAppState
    @Environment(\.obReduceMotion) private var reduce

    private var setup: PlatformSetupController { state.platformSetup }
    private var skipped: Set<DevicePlatform> { controller.skipped }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The list's header: what it costs, over the Get buttons' column.
            Label { diskText } icon: { Image(symbol: "trail.disk") }
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 4)
            ForEach(DevicePlatform.allCases, id: \.self) { platform in
                if PlatformSetupRow.shows(platform, in: setup) {
                    GroupBox { card(platform).padding(4) }
                }
            }
            GroupBox { OnboardingPhoneCardView(pairing: state.pairing, card: phone, setup: setup).padding(4) }
            OnboardingInstancesCard(setup: setup)
            if !skipped.contains(.ios), setup.entry(for: .ios) != nil {
                GroupBox { OnboardingSoundCard(setup: setup, driver: state.microphoneDriver).padding(4) }
            }
            // Why Continue is off: it waits for a start, never for a download to finish.
            if !hasStarted {
                Label("onboarding.mac.start_hint", systemImage: "arrow.down.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .transition(.opacity)
            }
        }
        // Every height change (state, skip, a fact line) animates: the cards grow and shrink, the ones
        // below slide, new lines fade in. Driven by what changes the layout, whoever changes it.
        .animation(reduce ? nil : .smooth(duration: 0.35), value: layoutKey)
    }

    // MARK: Cards

    /// One row per platform whatever its state: skipping only changes density and content, so the row
    /// (and its icon) keeps its identity and the symbol replaces in place.
    @ViewBuilder
    private func card(_ platform: DevicePlatform) -> some View {
        let isSkipped = skipped.contains(platform)
        let entry = setup.entry(for: platform)
        PlatformSetupRow(
            controller: setup, platform: platform,
            density: isSkipped ? .list : .card,
            facts: isSkipped ? [] : entry.map(PlatformSetupFacts.make(entry:)) ?? [],
            secondary: isSkipped ? nil : skipButton(platform, entry: entry),
            override: isSkipped ? Self.skippedContent : nil,
            customAction: { controller.unskip(platform) }
        )
    }

    private func skipButton(_ platform: DevicePlatform, entry: TrailPlatformSetupEntry?) -> PlatformSetupRow.Secondary? {
        guard let entry, OnboardingPresentation.canSkip(entry) else { return nil }
        return .init(title: "onboarding.mac.set_up_later") { controller.skip(platform) }
    }

    private static var skippedContent: PlatformSetupRowContent {
        PlatformSetupRowContent(
            identity: "skipped", symbol: "minus.circle", tint: .secondary,
            detail: "onboarding.mac.skipped_detail",
            primary: .init(title: "onboarding.mac.set_up", action: .custom)
        )
    }

    // MARK: Header

    private var phone: OnboardingPhoneCard { state.onboardingPhone }

    private var hasStarted: Bool {
        OnboardingPresentation.hasStarted(
            snapshot: setup.snapshot, skipped: skipped, physicalReady: phone.isReady, engineStarted: setup.hasStartedEngine
        )
    }

    private var diskText: Text {
        let free = (setup.snapshot?.disk.freeBytes ?? 0).formatted(.byteCount(style: .file))
        let total = OnboardingPresentation.downloadBytes(snapshot: setup.snapshot, skipped: skipped)
        guard total > 0 else { return Text("onboarding.mac.disk_available \(free)") }
        return Text("onboarding.mac.disk_download \(total.formatted(.byteCount(style: .file))) \(free)")
    }

    /// Everything that changes the cards' content or height.
    private var layoutKey: String {
        var parts = DevicePlatform.allCases.map { platform -> String in
            guard let entry = setup.entry(for: platform) else { return "\(platform)-none" }
            let content = PlatformSetupRowContent.make(entry: entry, progress: setup.progress(for: platform))
            return "\(platform)-\(content?.identity ?? "none")-\(PlatformSetupFacts.make(entry: entry).count)"
                + "-\(skipped.contains(platform))"
        }
        parts.append("\(phone.identity)-\(phone.facts.count)")
        parts.append("\(hasStarted)")
        parts += DevicePlatform.allCases.map { platform in
            let engine = setup.engine(for: platform).map { InstanceEngineContent($0).identity } ?? "none"
            return "\(engine)-\(setup.engineNotices[platform] != nil)"
        }
        parts.append("\(String(describing: state.microphoneDriver.state?.status))-\(state.microphoneDriver.isWorking)")
        return parts.joined(separator: "|")
    }
}
