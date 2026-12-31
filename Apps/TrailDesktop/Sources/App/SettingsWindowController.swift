import AppKit
import SwiftUI

/// Trail Desktop's Settings window (`⌘,`).
/// Uses an AppKit `NSWindow` (`canBecomeMain == true`) so `AppPresenceController` keeps the Dock
/// icon while Settings is open and returns to accessory mode when the last window closes.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let state: DesktopAppState
    private let tabs = AnimatedSettingsTabs()

    init(state: DesktopAppState) {
        self.state = state
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsWindowMetrics.width, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        super.init(window: window)

        tabs.tabStyle = .toolbar
        tabs.addTab(
            id: DesktopSettingsTab.general.rawValue,
            title: String(localized: DesktopSettingsTab.general.localizedTitle),
            systemImage: DesktopSettingsTab.general.systemImage
        ) {
            GeneralSettingsPane(state: state, settings: state.settings)
        }
        tabs.addTab(
            id: DesktopSettingsTab.platforms.rawValue,
            title: String(localized: DesktopSettingsTab.platforms.localizedTitle),
            systemImage: DesktopSettingsTab.platforms.systemImage
        ) {
            PlatformsSettingsPane(state: state, settings: state.settings)
        }
        tabs.addTab(
            id: DesktopSettingsTab.agents.rawValue,
            title: String(localized: DesktopSettingsTab.agents.localizedTitle),
            systemImage: DesktopSettingsTab.agents.systemImage
        ) {
            AgentsSettingsPane(settings: state.settings)
        }
        if let remoteAccess = state.remoteAccess {
            tabs.addTab(
                id: DesktopSettingsTab.remoteAccess.rawValue,
                title: String(localized: DesktopSettingsTab.remoteAccess.localizedTitle),
                systemImage: DesktopSettingsTab.remoteAccess.systemImage
            ) {
                RemoteAccessSettingsView(
                    controller: remoteAccess,
                    reviewRequest: { state.showRemoteApproval($0) }
                )
            }
        }

        if let networkSharing = state.networkSharing {
            tabs.addTab(
                id: DesktopSettingsTab.networkSharing.rawValue,
                title: String(localized: DesktopSettingsTab.networkSharing.localizedTitle),
                systemImage: DesktopSettingsTab.networkSharing.systemImage
            ) {
                NetworkSharingSettingsView(controller: networkSharing)
            }
        }

        window.contentViewController = tabs
        window.delegate = self
        window.title = String(localized: DesktopSettingsTab.general.localizedTitle)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(tab: DesktopSettingsTab? = nil) {
        if let tab {
            tabs.selectTab(id: tab.rawValue)
        }
        state.settings.activate(owner: .settingsWindow)
        if let window, !window.isVisible, !window.isMiniaturized { DesktopWindowPlacement.placeSecondary(window) }
        showWindow(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        state.settings.activate(owner: .settingsWindow)
    }

    func windowWillClose(_ notification: Notification) {
        state.settings.deactivate(owner: .settingsWindow)
        state.remoteAccess?.closeQRPairing()
    }
}
