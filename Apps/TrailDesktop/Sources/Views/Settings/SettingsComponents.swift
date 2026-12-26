import AppKit
import SwiftUI
import TrailMirror

/// Shared layout geometry for Trail Desktop's Settings window.
enum SettingsWindowMetrics {
    static let width: CGFloat = 560
    static let minimumHeight: CGFloat = 80
    static let maximumHeight: CGFloat = 600

    @MainActor
    static func heightCap(for window: NSWindow?) -> CGFloat {
        let screenHeight = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        return min(maximumHeight, max(420, screenHeight - 120))
    }
}

/// Environment hook supplied by `AnimatedSettingsTabs` so each tab reports its natural height
/// whenever content expands, collapses or toggles inside the tab.
private struct SettingsHeightReportKey: EnvironmentKey {
    static let defaultValue: (@MainActor (CGFloat) -> Void)? = nil
}

extension EnvironmentValues {
    var reportSettingsContentHeight: (@MainActor (CGFloat) -> Void)? {
        get { self[SettingsHeightReportKey.self] }
        set { self[SettingsHeightReportKey.self] = newValue }
    }
}

/// Standard grouped macOS Settings pane with auto-height animation up to `SettingsWindowMetrics.maximumHeight`,
/// seamless scrolling beyond the cap, and an optional fixed footer bar separated by a `Divider()`.
struct SettingsPage<Content: View, Footer: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer
    @Environment(\.reportSettingsContentHeight) private var reportHeight
    @State private var formHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var capHeight: CGFloat = SettingsWindowMetrics.maximumHeight

    init(
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder footer: @escaping () -> Footer
    ) {
        self.content = content
        self.footer = footer
    }

    private var totalNaturalHeight: CGFloat {
        formHeight + footerHeight
    }

    private var scrolls: Bool {
        totalNaturalHeight > capHeight + 1
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                Form {
                    content()
                }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    formHeight = height
                    reportHeight?(height + footerHeight)
                }
            }
            .scrollIndicators(scrolls ? .automatic : .hidden)
            .scrollDisabled(!scrolls)

            footer()
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    footerHeight = height
                    reportHeight?(formHeight + height)
                }
        }
        .frame(width: SettingsWindowMetrics.width)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { available in
            if available > 0 { capHeight = available }
        }
    }
}

extension SettingsPage where Footer == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
        self.footer = { EmptyView() }
    }
}

/// Consistent row layout inside grouped Settings forms:
/// 20 pt centered leading icon column, left-aligned title + optional subtitle, centered trailing control.
struct SettingsRow<Leading: View, Trailing: View>: View {
    let title: LocalizedStringResource?
    let verbatimTitle: String?
    let subtitle: LocalizedStringResource?
    let verbatimSubtitle: String?
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self.leading = leading
        self.trailing = trailing
    }

    init(
        verbatimTitle: String,
        subtitle: LocalizedStringResource? = nil,
        verbatimSubtitle: String? = nil,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = nil
        self.verbatimTitle = verbatimTitle
        self.subtitle = subtitle
        self.verbatimSubtitle = verbatimSubtitle
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            leading()
                .frame(width: 20, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let title {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let verbatimTitle {
                    Text(verbatim: verbatimTitle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let verbatimSubtitle, !verbatimSubtitle.isEmpty {
                    Text(verbatim: verbatimSubtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
    }
}

/// Two-tier advisory row with an actionable monospaced command and a copy button that auto-resets.
struct SettingsCommandRow: View {
    let icon: String
    let iconColor: Color
    let title: LocalizedStringResource
    let detail: LocalizedStringResource?
    let command: String

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(symbol: icon)
                    .foregroundStyle(iconColor)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .center, spacing: 8) {
                Text(verbatim: command)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(copied ? LocalizedStringResource("settings.action.copied") : "settings.action.copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .padding(.leading, 30)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
    }
}

/// Grouped section header with an optional trailing borderless tinted small action button.
struct SettingsSectionHeader<Leading: View>: View {
    let actionTitle: LocalizedStringResource?
    let action: (() -> Void)?
    @ViewBuilder let leading: () -> Leading

    init(
        actionTitle: LocalizedStringResource? = nil,
        action: (() -> Void)? = nil,
        @ViewBuilder leading: @escaping () -> Leading
    ) {
        self.actionTitle = actionTitle
        self.action = action
        self.leading = leading
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            leading()
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.tint)
                    .controlSize(.small)
            }
        }
    }
}

/// Fixed bottom bar placed outside `SettingsPage`'s `ScrollView`, separated by a hairline `Divider()`.
struct SettingsFooterBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                content()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

/// Toolbar-style `NSTabViewController` whose window animates height smoothly on both tab switches
/// and in-tab layout changes, capping height to the display and keeping the top edge anchored.
@MainActor
final class AnimatedSettingsTabs: NSTabViewController {
    private var reportedHeights: [String: CGFloat] = [:]
    private var hasSizedOnce = false

    func addTab<Content: View>(
        id: String,
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) {
        let wrapped = content().environment(\.reportSettingsContentHeight) { [weak self] height in
            self?.recordHeight(height, forTabID: id)
        }
        let host = NSHostingController(rootView: AnyView(wrapped))
        // Keep sizing under `AnimatedSettingsTabs` so in-tab height changes animate smoothly.
        host.sizingOptions = []
        let item = NSTabViewItem(viewController: host)
        item.identifier = id
        item.label = title
        item.image = DeviceSymbol.menuImage(systemImage, accessibilityDescription: title)
        addTabViewItem(item)
    }

    func selectTab(id: String) {
        guard let index = tabViewItems.firstIndex(where: { ($0.identifier as? String) == id }) else {
            return
        }
        selectedTabViewItemIndex = index
        if let item = tabViewItems[safe: index] {
            scheduleFit(item, animate: hasSizedOnce)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let item = selectedItem {
            scheduleFit(item, animate: false)
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let item = tabViewItem else { return }
        scheduleFit(item, animate: hasSizedOnce)
    }

    private var selectedItem: NSTabViewItem? {
        tabViewItems[safe: selectedTabViewItemIndex]
    }

    private func recordHeight(_ height: CGFloat, forTabID id: String) {
        guard height > 0 else { return }
        let previous = reportedHeights[id]
        reportedHeights[id] = height
        guard previous == nil || abs((previous ?? 0) - height) > 0.5 else { return }
        guard let current = selectedItem, (current.identifier as? String) == id else { return }
        scheduleFit(current, animate: hasSizedOnce)
    }

    private func scheduleFit(_ item: NSTabViewItem, animate: Bool) {
        // Defer outside SwiftUI's geometry callback so AppKit never re-enters layout.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.fit(item, animate: animate)
            }
        }
    }

    private func fit(_ item: NSTabViewItem, animate: Bool) {
        guard let window = view.window else { return }
        let tabID = item.identifier as? String
        let naturalHeight = tabID.flatMap { reportedHeights[$0] } ?? 300
        let cap = SettingsWindowMetrics.heightCap(for: window)
        let targetHeight = min(cap, max(SettingsWindowMetrics.minimumHeight, ceil(naturalHeight)))
        let contentSize = NSSize(width: SettingsWindowMetrics.width, height: targetHeight)
        let targetRect = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        var frame = window.frame
        frame.origin.y += frame.height - targetRect.height
        frame.size = targetRect.size
        if abs(window.frame.height - frame.height) > 0.5 || abs(window.frame.width - frame.width) > 0.5 {
            window.setFrame(frame, display: true, animate: animate)
        }
        window.title = item.label
        hasSizedOnce = true
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
