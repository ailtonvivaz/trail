import SwiftUI
import TrailClient

/// The footer at the bottom of the sidebar (hybrid): the offers deck above, the stack of pending
/// rows below (platform setup, doctor). The stack is always present (even empty) so the last row
/// leaves with its own slide, not a group fade. Owns the Android license sheet.
struct SidebarFooterPending: View {
    let state: DesktopAppState
    /// Platforms the sidebar's platform filter lets through.
    var platforms: [DevicePlatform]
    var dismissals: SidebarFooterDismissals
    var openSettings: @MainActor (DesktopSettingsTab) -> Void

    private struct LicenseRequest: Identifiable {
        var platform: DevicePlatform
        var content: PlatformSetupRowContent
        var id: String { String(describing: platform) }
    }

    @State private var licenseRequest: LicenseRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: Items

    private var items: [SidebarFooterItem] {
        var list: [SidebarFooterItem] = []
        for platform in platforms {
            if let item = setupItem(platform) { list.append(item) }
        }
        if let item = doctorItem { list.append(item) }
        if let item = remoteLocalNetworkItem { list.append(item) }
        list.append(contentsOf: offerItems)
        return list.filter { !dismissals.contains($0.id) }
            .enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }
            .map(\.element)
    }

    private func setupTitle(_ platform: DevicePlatform) -> LocalizedStringResource {
        switch platform {
        case .ios: "platform_setup.title.ios"
        case .android: "platform_setup.title.android"
        }
    }

    /// A platform's setup as a footer item; nil when there is nothing to do (checking, ready).
    private func setupItem(_ platform: DevicePlatform) -> SidebarFooterItem? {
        let controller = state.platformSetup
        guard let entry = controller.entry(for: platform),
              let content = PlatformSetupRowContent.make(entry: entry, progress: controller.progress(for: platform))
        else { return nil }
        var item = SidebarFooterItem(
            id: "setup.\(platform)", kind: .setup, priority: 2, symbol: content.symbol, tint: content.tint,
            title: setupTitle(platform), detail: Self.detailText(content),
            failed: content.failed, progress: content.progress, details: .setup(platform)
        )
        guard item.isRunning || content.primary != nil else { return nil }
        if item.isRunning {
            item.priority = 0
        } else if content.failed || content.symbol == "exclamationmark.circle.fill" {
            item.priority = 1
        }
        if let command = content.primary {
            item.primary = SidebarFooterAction(title: command.compactTitle ?? command.title, disabled: command.disabled) {
                perform(command.action, content: content, platform: platform)
            }
        }
        if content.storage {
            item.secondary = SidebarFooterAction(title: "platform_setup.action.storage") {
                perform(.storage, content: content, platform: platform)
            }
        }
        if content.cancellable {
            item.cancel = { [controller] in controller.cancel(platform) }
        }
        return item
    }

    /// The detail with its optional lead and continuation: one sentence built from localized pieces
    /// (same composition as the Settings row).
    private static func detailText(_ content: PlatformSetupRowContent) -> Text {
        var text = Text(content.detail)
        if let lead = content.lead { text = Text("platform_setup.lead \(Text(lead)) \(text)") }
        if let continuation = content.continuation {
            text = Text("platform_setup.sentences \(text) \(Text(continuation))")
        }
        return text
    }

    private func perform(
        _ action: PlatformSetupRowContent.Action, content: PlatformSetupRowContent, platform: DevicePlatform
    ) {
        let actions = PlatformSetupActions(controller: state.platformSetup, platform: platform)
        if action == .start, actions.requestsLicense(content) {
            licenseRequest = LicenseRequest(platform: platform, content: content)
            return
        }
        actions.perform(action, content: content)
    }

    /// The adb local network advisory, from the pairing controller (pushed by the daemon).
    private var doctorItem: SidebarFooterItem? {
        let pairing = state.pairing
        let restarting = pairing.adbRestart == .restarting
        guard pairing.isADBServerRestartOffered || restarting else { return nil }
        let detail: Text = restarting ? Text("sidebar.footer.restarting_adb") : Text("surface.use.wifi_adb_local_network")
        let restart = SidebarFooterAction(title: "wifi.connection.restart_adb") { [pairing] in
            pairing.restartADBServer()
        }
        return SidebarFooterItem(
            id: "doctor.local_network", kind: .doctor, priority: 3, symbol: "exclamationmark.triangle.fill",
            tint: .orange, title: "sidebar.footer.local_network", detail: detail,
            progress: restarting ? .indeterminate : .none, primary: restart, details: .doctor
        )
    }

    /// Remote access on while macOS denies Trail the Local Network; gone once allowed or turned off.
    private var remoteLocalNetworkItem: SidebarFooterItem? {
        guard let remote = state.remoteAccess, remote.isLocalNetworkDenied else { return nil }
        return SidebarFooterItem(
            id: "doctor.remote_local_network", kind: .doctor, priority: 3, symbol: "exclamationmark.triangle.fill",
            tint: .orange, title: "sidebar.footer.remote_access", detail: Text("sidebar.footer.remote_local_network"),
            primary: SidebarFooterAction(title: "sidebar.footer.open_settings") { openSettings(.remoteAccess) },
            details: .remoteLocalNetwork
        )
    }

    /// Offers: a coding agent not connected yet, and Trail Remote with no paired device.
    private var offerItems: [SidebarFooterItem] {
        var list: [SidebarFooterItem] = []
        let agents = state.settings.agentSnapshots
        if let first = agents.first, !agents.contains(where: \.isConnected) {
            list.append(SidebarFooterItem(
                id: "offer.agent", kind: .offer, priority: 4, symbol: "link", tint: .accentColor,
                title: "sidebar.footer.offer.agent.title",
                detail: Text("sidebar.footer.offer.agent.detail \(first.agent.displayName)"),
                primary: SidebarFooterAction(title: "sidebar.footer.offer.agent.action") { openSettings(.agents) }
            ))
        }
        if let status = state.remoteAccess?.status, status.clients.isEmpty {
            list.append(SidebarFooterItem(
                id: "offer.remote", kind: .offer, priority: 4, symbol: "ipad.and.iphone", tint: .accentColor,
                title: "sidebar.footer.offer.remote.title",
                detail: Text("sidebar.footer.offer.remote.detail"),
                primary: SidebarFooterAction(title: "sidebar.footer.offer.remote.action") { openSettings(.remoteAccess) }
            ))
        }
        #if DEBUG
            // Manual testing only: `-TrailFooterPreviewOffers <n>` adds n sample offers so the deck can be driven
            // with several cards on a Mac where the real offers do not apply.
            let previews = UserDefaults.standard.integer(forKey: "TrailFooterPreviewOffers")
            for index in 0..<max(previews, 0) {
                list.append(SidebarFooterItem(
                    id: "offer.preview.\(index)", kind: .offer, priority: 5, symbol: "sparkles", tint: .accentColor,
                    title: LocalizedStringResource(stringLiteral: "Preview offer \(index + 1)"),
                    detail: Text(verbatim: "Sample card"),
                    primary: SidebarFooterAction(title: "sidebar.footer.offer.remote.action") {}
                ))
            }
        #endif
        return list
    }

    // MARK: Body

    var body: some View {
        let items = items
        let offers = items.filter(\.dismissible)
        let pending = items.filter { !$0.dismissible }
        VStack(spacing: 0) {
            if !offers.isEmpty {
                SidebarFooterDeck(items: offers, dismiss: { dismissals.dismiss($0) })
                    .transition(groupTransition)
            }
            stack(pending)
        }
        .animation(.smooth, value: items.map(\.id))
        .sheet(item: $licenseRequest) { request in
            PlatformLicenseSheet(
                controller: state.platformSetup, platform: request.platform,
                licenseIDs: request.content.licenseIDs,
                onAccept: {
                    PlatformSetupActions(controller: state.platformSetup, platform: request.platform)
                        .perform(.start, content: request.content)
                    licenseRequest = nil
                }
            )
        }
    }

    /// The whole card group appears from / leaves to the bottom.
    private var groupTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity)
    }

    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
    }

    private func stack(_ items: [SidebarFooterItem]) -> some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                SidebarFooterRow(item: item, state: state, openSettings: openSettings)
                    .transition(rowTransition)
            }
        }
        .padding(.vertical, 4)
    }
}
