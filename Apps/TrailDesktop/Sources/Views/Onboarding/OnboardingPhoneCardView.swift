import SwiftUI
import TrailMirror

/// The device on a cable, as a card of This Mac: what it is, what Trail waits on, the checklist, and
/// (when the person must act on the device) a button that shows how. Everything comes from the pushed
/// state through `OnboardingPhoneCard`; nothing here polls, and nothing turns a setting on.
struct OnboardingPhoneCardView: View {
    let pairing: DevicePairingController
    let card: OnboardingPhoneCard
    /// Where the "Get adb" button starts the job (and reads the license first when one is pending).
    let setup: PlatformSetupController
    @State private var help: OnboardingPhoneCard.Help?
    @State private var licenseIDs: [String]?
    @ScaledMetric(relativeTo: .body) private var buttonSlotWidth: CGFloat = 124
    @ScaledMetric(relativeTo: .body) private var progressSlotWidth: CGFloat = 190
    @ScaledMetric(relativeTo: .body) private var progressBarWidth: CGFloat = 90
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var spacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: spacing) {
                Image(symbol: card.symbol)
                    .foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
                    .animation(.smooth, value: card.symbol)
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    title
                    Text(card.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .id(card.identity)
                        .transition(.opacity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Nothing to show (no button, not waiting): no slot, the text takes the whole row.
                if card.waiting || card.button != nil {
                    trailing
                        .frame(width: card.waiting ? progressSlotWidth : buttonSlotWidth, alignment: .trailing)
                }
            }
            if !card.facts.isEmpty {
                PlatformSetupFactsGrid(facts: card.facts)
                    .padding(.leading, iconWidth + spacing)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: card.identity)
        .devicePreparationAlert(pairing)
        .sheet(item: $help) { OnboardingDeviceHelpSheet(help: $0) }
        .sheet(isPresented: Binding(get: { licenseIDs != nil }, set: { if !$0 { licenseIDs = nil } })) {
            let ids = licenseIDs ?? []
            PlatformLicenseSheet(
                controller: setup, platform: .android, licenseIDs: ids,
                onAccept: { setup.getADB(acceptedLicenses: ids) }
            )
        }
    }

    @ViewBuilder
    private var title: some View {
        switch card.title {
        case .generic: Text("onboarding.phone.title").font(.headline)
        case let .device(name): Text(verbatim: name).font(.headline)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if card.waiting {
            ProgressView().progressViewStyle(.linear).controlSize(.small).frame(width: progressBarWidth)
        } else if case let .prepare(deviceID) = card.button?.action,
                  pairing.preparingDevices.contains(deviceID) {
            ProgressView().controlSize(.small)
        } else if let button = card.button {
            Button(button.title) { perform(button.action) }
                .controlSize(.small)
        }
    }

    private func perform(_ action: OnboardingPhoneCard.Action) {
        switch action {
        case let .prepare(deviceID): pairing.prepareDevice(deviceID)
        case let .help(help): self.help = help
        case let .getADB(licenses):
            // The click is the consent; a license still to accept is shown first, as for the emulator.
            if licenses.isEmpty { setup.getADB(acceptedLicenses: []) } else { licenseIDs = licenses }
        }
    }

    private var tint: Color {
        switch card.tone {
        case .secondary: .secondary
        case .attention: .orange
        case .ready: .green
        }
    }
}
