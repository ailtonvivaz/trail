import SwiftUI
import TrailMirror

/// The stack: one line per item, full sidebar width. Clicking the row (not its trailing button or
/// progress) opens a popover with what Settings › Platforms shows for the item. Nothing here has a
/// fixed height: the status icon and the trailing slot lay out every variant and show the active one
/// by opacity, so the row never resizes when its state changes and follows the text size.
struct SidebarFooterRow: View {
    var item: SidebarFooterItem
    let state: DesktopAppState
    var openSettings: @MainActor (DesktopSettingsTab) -> Void

    @State private var showsDetails = false
    @ScaledMetric(relativeTo: .callout) private var iconWidth = 18

    private var showsButton: Bool { !item.isRunning && item.primary != nil }

    var body: some View {
        HStack(spacing: 8) {
            Button { showsDetails = true } label: {
                HStack(spacing: 8) {
                    statusIcon
                    Text(item.title)
                        .font(.callout)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(item.details == nil)
            .accessibilityLabel(Text(item.title))
            .accessibilityHint("sidebar.footer.shows_details")
            trailingSlot
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .animation(.easeInOut(duration: 0.2), value: item.isRunning)
        .animation(.easeInOut(duration: 0.2), value: item.symbol)
        .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
            if let details = item.details {
                SidebarFooterPopover(details: details, state: state, openSettings: openSettings)
            }
        }
    }

    /// The symbol swaps between glyphs of different sizes: a fixed (scaled) width keeps the title still.
    private var statusIcon: some View {
        Image(symbol: item.symbol)
            .foregroundStyle(item.tint)
            .frame(width: iconWidth)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }

    /// Every variant (text button, progress + cancel, empty) is laid out; the active one shows. The
    /// slot is as large as the largest variant and follows the text size.
    private var trailingSlot: some View {
        ZStack(alignment: .trailing) {
            // Widest possible button text sizes the slot even when idle or running.
            primaryVariant
                .opacity(showsButton ? 1 : 0)
                .accessibilityHidden(!showsButton)
                .allowsHitTesting(showsButton)
            HStack(spacing: 6) {
                progressIndicator
                cancelButton
            }
            .opacity(item.isRunning ? 1 : 0)
            .accessibilityHidden(!item.isRunning)
            .allowsHitTesting(item.isRunning)
        }
    }

    @ViewBuilder private var primaryVariant: some View {
        if let primary = item.primary {
            Button(primary.title) { primary.run() }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .tint(.accentColor)
                .disabled(primary.disabled)
                .lineLimit(1)
        } else {
            Button {} label: { Text(verbatim: " ") }
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }

    @ViewBuilder private var progressIndicator: some View {
        switch item.progress {
        case let .determinate(value):
            ProgressView(value: value).progressViewStyle(.circular).controlSize(.small)
        case .none, .indeterminate:
            ProgressView().progressViewStyle(.circular).controlSize(.small)
        }
    }

    @ViewBuilder private var cancelButton: some View {
        if let cancel = item.cancel {
            Button(action: cancel) {
                Label("action.cancel", symbol: "trail.error-fill").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(Text("action.cancel"))
        }
    }
}
