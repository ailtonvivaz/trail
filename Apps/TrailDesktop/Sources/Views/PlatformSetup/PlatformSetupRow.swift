import SwiftUI
import TrailClient
import TrailMirror

/// One platform's setup row (iOS Simulator, Android Emulator) in the Settings › Platforms list.
/// Everything it shows comes from the daemon's `PlatformSetupEntry` through
/// `PlatformSetupRowContent`; the buttons only ask the controller, and the new state comes back on
/// the topic. A download that needs a license opens the consent sheet first (Cancel / Accept and
/// Download, no default button), so Return never starts a download.
///
/// A state change animates as in the approved mock (variant e): the detail pushes in from the
/// bottom inside a clipped box, trailing controls swap by opacity inside a fixed slot so nothing
/// moves, the icon replaces in place, and the layout itself never animates.
struct PlatformSetupRow: View {
    /// `.list` is the row of Settings › Platforms and the sidebar footer's popover; `.card` is the
    /// onboarding's "This Mac" card: the same header plus what Trail found on this Mac.
    enum Density { case list, card }

    /// A borderless small button at the card's bottom trailing corner (the way out of the setup).
    struct Secondary {
        var title: LocalizedStringResource
        var action: @MainActor () -> Void
    }

    let controller: PlatformSetupController
    let platform: DevicePlatform
    /// The row's title; nil = the platform's own ("iOS Simulator", "Android Emulator"). Settings
    /// passes "Xcode" when Xcode is the problem.
    var title: LocalizedStringResource?
    var density = Density.list
    /// `.card`: what Trail found, under the detail.
    var facts: [PlatformSetupFact] = []
    var secondary: Secondary?
    /// Says something else than the daemon's entry does (a skipped platform); its `.custom` button
    /// runs `customAction`.
    var override: PlatformSetupRowContent?
    /// The notice of a row with an `override`: the platform's own belongs to the platform's row.
    var overrideNotice: LocalizedStringResource?
    var customAction: (@MainActor () -> Void)?
    /// Cancels what the `override` describes; nil cancels the platform's job.
    var customCancel: (@MainActor () -> Void)?

    @State private var showsLicense = false
    // The trailing slot: a lone button (Get, Try Again) is narrow so the caption keeps the room; a
    // progress bar plus Cancel needs more. Scaled with the text size.
    @ScaledMetric(relativeTo: .body) private var buttonSlotWidth: CGFloat = 124
    @ScaledMetric(relativeTo: .body) private var progressSlotWidth: CGFloat = 190
    @ScaledMetric(relativeTo: .body) private var progressBarWidth: CGFloat = 90
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var spacing: CGFloat = 10

    private var platformTitle: LocalizedStringResource {
        switch platform {
        case .ios: "platform_setup.title.ios"
        case .android: "platform_setup.title.android"
        }
    }

    private var content: PlatformSetupRowContent? {
        if let override { return override }
        return controller.entry(for: platform).flatMap {
            PlatformSetupRowContent.make(entry: $0, progress: controller.progress(for: platform))
        }
    }

    private var actions: PlatformSetupActions { PlatformSetupActions(controller: controller, platform: platform) }

    /// Whether the row has anything to say (Settings and the footer ask before they place it).
    static func shows(_ platform: DevicePlatform, in controller: PlatformSetupController) -> Bool {
        controller.entry(for: platform).flatMap {
            PlatformSetupRowContent.make(entry: $0, progress: controller.progress(for: platform))
        } != nil
    }

    var body: some View {
        if let content {
            layout(content)
                // Layout never animates on a state change; each piece animates itself.
                .transaction(value: content.identity) { $0.animation = nil }
                .sheet(isPresented: $showsLicense) {
                    PlatformLicenseSheet(
                        controller: controller, platform: platform, licenseIDs: content.licenseIDs,
                        onAccept: { actions.perform(.start, content: content) }
                    )
                }
        }
    }

    // MARK: Layout

    @ViewBuilder
    private func layout(_ content: PlatformSetupRowContent) -> some View {
        switch density {
        case .list: list(content)
        case .card: card(content)
        }
    }

    private func list(_ content: PlatformSetupRowContent) -> some View {
        HStack(alignment: .center, spacing: spacing) {
            icon(content)
            VStack(alignment: .leading, spacing: 1) {
                Text(title ?? platformTitle).fontWeight(.medium)
                ticker(detailBlock(content), key: content.identity)
                notice
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            slot(trailing(content), key: content.identity, width: slotWidth(content))
        }
    }

    /// The list row's header with the facts under the text column. One header for both densities, so a
    /// platform that is skipped (list) and set up again (card) keeps its icon and the symbol replaces
    /// in place.
    private func card(_ content: PlatformSetupRowContent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: spacing) {
                icon(content)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title ?? platformTitle).font(.headline)
                    ticker(detailBlock(content), key: content.identity)
                    notice
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Nothing to show (no button, no job): no slot, the text takes the whole row.
                if hasTrailing(content) {
                    slot(trailing(content), key: content.identity, width: slotWidth(content))
                }
            }
            if !facts.isEmpty || secondary != nil {
                HStack(alignment: .bottom, spacing: 8) {
                    PlatformSetupFactsGrid(facts: facts)
                    Spacer(minLength: 0)
                    if let secondary {
                        Button(secondary.title) { secondary.action() }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .tint(.accentColor)
                    }
                }
                .padding(.leading, iconWidth + spacing)
            }
        }
    }

    private func hasTrailing(_ content: PlatformSetupRowContent) -> Bool {
        if content.primary != nil { return true }
        if case .none = content.progress { return false }
        return true
    }

    private func slotWidth(_ content: PlatformSetupRowContent) -> CGFloat {
        if case .none = content.progress { buttonSlotWidth } else { progressSlotWidth }
    }

    private func icon(_ content: PlatformSetupRowContent) -> some View {
        Image(symbol: content.symbol)
            .foregroundStyle(content.tint)
            .contentTransition(.symbolEffect(.replace))
            .animation(.smooth, value: content.symbol)
            .frame(width: iconWidth)
            .accessibilityHidden(true)
    }

    /// The text swap: the new copy pushes the old one up inside a clipped box.
    private func ticker(_ view: some View, key: String) -> some View {
        ZStack(alignment: .leading) { view.id(key).transition(.push(from: .bottom)) }
            .clipped()
            .animation(.easeInOut(duration: 0.2), value: key)
    }

    /// The trailing controls: button, bar and Cancel swap in place by opacity, nothing moves.
    private func slot(_ view: some View, key: String, width: CGFloat) -> some View {
        ZStack(alignment: .trailing) { view.id(key).transition(.opacity) }
            .frame(width: width, alignment: .trailing)
            .animation(.easeInOut(duration: 0.15), value: key)
    }

    // MARK: Text

    private func detailBlock(_ content: PlatformSetupRowContent) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                detailText(content)
                    .foregroundStyle(content.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                if let link = content.detailLink {
                    offer(link, content)
                }
            }
            .font(.caption)
            if let hint = content.hint {
                HStack(spacing: 4) {
                    Text(hint).foregroundStyle(.secondary)
                    if let hintButton = content.hintButton {
                        offer(hintButton, content)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A secondary offer (Open Xcode, Other versions…): borderless, small, tinted.
    @ViewBuilder
    private func offer(_ action: PlatformSetupRowContent.Action, _ content: PlatformSetupRowContent) -> some View {
        if let title = action.offerTitle {
            Button(title) { actions.perform(action, content: content) }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .tint(.accentColor)
        }
    }

    /// The detail with its optional lead and continuation: one sentence built from localized
    /// pieces. The numbers morph (`numericText`) while the same state's text changes.
    private func detailText(_ content: PlatformSetupRowContent) -> some View {
        var text = Text(content.detail)
        var resolved = String(localized: content.detail)
        if let lead = content.lead {
            text = Text("platform_setup.lead \(Text(lead)) \(text)")
            resolved = String(localized: lead) + resolved
        }
        if let continuation = content.continuation {
            text = Text("platform_setup.sentences \(text) \(Text(continuation))")
            resolved += String(localized: continuation)
        }
        return text
            .contentTransition(.numericText())
            .animation(.smooth, value: resolved)
    }

    @ViewBuilder
    private var notice: some View {
        if let notice = override == nil ? controller.notices[platform] : overrideNotice {
            Text(notice)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Trailing controls

    @ViewBuilder
    private func trailing(_ content: PlatformSetupRowContent) -> some View {
        HStack(spacing: 8) {
            switch content.progress {
            case .none:
                if content.storage {
                    Button("platform_setup.action.storage") { actions.perform(.storage, content: content) }
                        .controlSize(.small)
                }
                if let command = content.primary { primaryButton(command, content) }
            case let .determinate(value):
                // The value always animates smoothly.
                ProgressView(value: value).controlSize(.small).frame(width: progressBarWidth)
                    .animation(.smooth, value: value)
                cancel(content)
            case .indeterminate:
                ProgressView().progressViewStyle(.linear).controlSize(.small).frame(width: progressBarWidth)
                cancel(content)
            }
        }
    }

    private func primaryButton(
        _ command: PlatformSetupRowContent.Command,
        _ content: PlatformSetupRowContent
    ) -> some View {
        Button(command.title) {
            if command.action == .custom {
                customAction?()
            } else if command.action == .start, actions.requestsLicense(content) {
                showsLicense = true
            } else {
                actions.perform(command.action, content: content)
            }
        }
        .controlSize(.small)
        .disabled(command.disabled)
    }

    @ViewBuilder
    private func cancel(_ content: PlatformSetupRowContent) -> some View {
        if content.cancellable {
            Button("action.cancel") {
                if let customCancel { customCancel() } else { controller.cancel(platform) }
            }
            .controlSize(.small)
        }
    }
}
