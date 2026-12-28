import AppKit
import Observation
import SwiftUI
import TrailClient
import TrailMirror

/// Trail's item in the macOS menu bar. The menu is the system's
/// NSMenu, built from SwiftUI (`NSHostingMenu`), the same one `MenuBarExtra(.menu)` draws; the item
/// is an `NSStatusItem` so the icon takes the status bar's own disabled look while Trail is not
/// ready. It reads `DesktopAppState` and acts through it, as the main window does.
@MainActor
final class TrailMenuBar {
    private let state: DesktopAppState
    private let presence: AppPresenceController
    private let detachedWindows: DetachedDeviceWindows
    private let onboarding: OnboardingController
    private let openSettingsAction: @MainActor (DesktopSettingsTab?) -> Void
    private let openOnboardingAction: @MainActor () -> Void
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(
        state: DesktopAppState,
        presence: AppPresenceController,
        detachedWindows: DetachedDeviceWindows,
        onboarding: OnboardingController,
        openSettingsAction: @escaping @MainActor (DesktopSettingsTab?) -> Void = { _ in },
        openOnboardingAction: @escaping @MainActor () -> Void = {}
    ) {
        self.state = state
        self.presence = presence
        self.detachedWindows = detachedWindows
        self.onboarding = onboarding
        self.openSettingsAction = openSettingsAction
        self.openOnboardingAction = openOnboardingAction
        item.menu = NSHostingMenu(rootView: TrailMenuBarMenu(actions: self))
        item.button?.setAccessibilityLabel(String(localized: "menubar.accessibility_label"))
        syncIcon()
    }

    var presentation: MenuBarPresentation {
        MenuBarPresentation(
            daemon: state.daemonState,
            phase: state.operability.phase,
            quitting: state.isQuittingTrail,
            shuttingDownDevices: state.isShuttingDownDevicesToQuit,
            shuttingDownDeviceNames: state.devicesShuttingDownToQuit,
            devices: state.catalogDevices,
            detachedDeviceIDs: Set(state.detachedDeviceIDs),
            onboardingCompleted: onboarding.isCompleted
        )
    }

    private func syncIcon() {
        withObservationTracking {
            let icon = presentation.icon
            item.button?.image = icon.barImage()
            item.button?.appearsDisabled = icon == .dimmed || icon == .quitting
            setPulsing(icon == .quitting)
        } onChange: { [weak self] in
            Task { @MainActor in self?.syncIcon() }
        }
    }

    /// Quit Trail in progress: the symbol pulses (an image view over the button: a status item's
    /// own image takes no symbol effect, and the bar-height image is drawn, not a symbol).
    private var pulse: NSImageView?

    private func setPulsing(_ pulsing: Bool) {
        guard let button = item.button else { return }
        if pulsing {
            if pulse == nil {
                let symbol = presentation.icon.symbolImage ?? NSImage()
                symbol.isTemplate = true
                let view = NSImageView(image: symbol)
                view.imageScaling = .scaleNone
                view.imageAlignment = .alignCenter
                view.frame = button.bounds
                view.autoresizingMask = [.width, .height]
                view.contentTintColor = .secondaryLabelColor
                button.addSubview(view)
                view.addSymbolEffect(.pulse, options: .repeating)
                pulse = view
            }
            button.image = nil
        } else if let view = pulse {
            view.removeFromSuperview()
            pulse = nil
        }
    }

    // MARK: Actions

    func openMain() {
        MainWindowBridge.shared.show(presence: presence)
    }

    func openOnboarding() {
        openOnboardingAction()
    }

    func openSettings() {
        openSettingsAction(nil)
    }

    // MARK: Network sharing

    /// Nil until the daemon says its state.
    var networkSharing: NetworkSharingController? {
        state.networkSharing.flatMap { $0.status == nil ? nil : $0 }
    }

    func openNetworkSharing() {
        openSettingsAction(.networkSharing)
    }

    /// A failure shows in Settings, which has the message.
    func setNetworkSharing(_ enabled: Bool) {
        Task {
            if let sharing = networkSharing, await !sharing.setEnabled(enabled) { openNetworkSharing() }
        }
    }

    /// The device in Trail Desktop: its own window when it has one, else selected in the main window.
    func open(_ deviceID: String) {
        if state.isDetached(deviceID), let window = detachedWindows.window(for: deviceID) {
            presence.bringForward(window)
            return
        }
        state.selectDevice(deviceID)
        openMain()
    }

    func openSeparate(_ deviceID: String) {
        state.detachDevice(deviceID)
        guard let window = detachedWindows.window(for: deviceID) else {
            DesktopLog.runtime.debug("No window for detached device=\(deviceID, privacy: .id)")
            return
        }
        presence.showWithoutActivating(window)
    }

    /// Starts without a window: the device's workspace powers it on (selected in the main window).
    func start(_ deviceID: String) {
        state.performOnDevice(deviceID) { $0.startDevice() }
    }

    /// Restart and Shut Down ask where the device is shown, with the confirmation it already has.
    func restart(_ deviceID: String) {
        open(deviceID)
        state.performOnDevice(deviceID) { $0.requestDeviceRestartConfirmation() }
    }

    func shutDown(_ deviceID: String) {
        open(deviceID)
        state.performOnDevice(deviceID) { $0.requestDeviceStopConfirmation() }
    }

    /// Quit Trail Completely: the daemon stops (the CLI and the MCP lose it) and Trail Desktop
    /// quits. ⌘Q comes here too when "Keep Trail in the menu bar" is off; on, it closes only the
    /// Desktop (see `DesktopAppDelegate.applicationShouldTerminate`). Respects the devices policy
    /// of Settings › General ("Ask", "Shut Down", or "Keep Running"). A failed shutdown keeps the
    /// app, with the error.
    func quitTrail() {
        NSRunningApplication.current.activate(options: [])
        let policy = state.settings.quitSettings.devicesOnQuit
        let alert = NSAlert()
        alert.messageText = String(localized: "menubar.quit_trail.title")
        var message = String(localized: "menubar.quit_trail.message")
        // A setup download stops with Trail; the daemon marks the job interrupted on shutdown.
        for platform in state.platformSetup.liveJobPlatforms {
            switch platform {
            case .ios: message += "\n" + String(localized: "menubar.quit_trail.setup_job.ios")
            case .android: message += "\n" + String(localized: "menubar.quit_trail.setup_job.android")
            }
        }
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "menubar.quit_trail.confirm"))
        alert.addButton(withTitle: String(localized: "action.cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        if policy == .ask {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "menubar.quit_trail.shutdown_devices")
            alert.suppressionButton?.state = QuitTrailAlertMemory.lastCheckboxChoice() ? .on : .off
        }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let shutdownDevices: Bool
        switch policy {
        case .ask:
            shutdownDevices = alert.suppressionButton?.state == .on
            QuitTrailAlertMemory.saveLastCheckboxChoice(shutdownDevices)
        case .shutDown:
            shutdownDevices = true
        case .keepRunning:
            shutdownDevices = false
        }
        // Shutting devices down takes a while: the windows go now and the menu bar item shows the
        // rest (pulsing, "Quitting Trail…") until the app quits.
        for window in NSApp.windows where window.canBecomeMain && (window.isVisible || window.isMiniaturized) {
            window.close()
        }
        Task {
            do {
                try await state.quitTrail(shuttingDownDevices: shutdownDevices)
                DesktopQuitIntent.allowTerminate()
                NSApp.terminate(nil)
            } catch {
                openMain()
                let failed = Self.failedDeviceNames(error)
                if failed.isEmpty {
                    state.presentedError = PresentationError.map(error)
                } else {
                    offerQuitAnyway(failedDevices: failed)
                }
            }
        }
    }

    /// The devices a failed shutdown names (`failedDevice` details), empty for any other error.
    static func failedDeviceNames(_ error: any Error) -> [String] {
        guard let error = error as? TrailClientError else { return [] }
        return error.details.filter { $0.key == "failedDevice" }.map(\.value)
    }

    /// Some devices stayed on and the daemon is still up: say which, and let the person quit anyway
    /// (the devices keep running) or stay in Trail.
    private func offerQuitAnyway(failedDevices: [String]) {
        let names = failedDevices.formatted(.list(type: .and, width: .standard))
        let alert = NSAlert()
        alert.messageText = String(localized: "menubar.quit_failed.title")
        alert.informativeText = failedDevices.count == 1
            ? String(localized: "menubar.quit_failed.message.one \(names)")
            : String(localized: "menubar.quit_failed.message.many \(names)")
        alert.addButton(withTitle: String(localized: "menubar.quit_failed.confirm"))
        alert.addButton(withTitle: String(localized: "action.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for window in NSApp.windows where window.canBecomeMain && (window.isVisible || window.isMiniaturized) {
            window.close()
        }
        Task {
            do {
                try await state.quitTrail(shuttingDownDevices: false)
                DesktopQuitIntent.allowTerminate()
                NSApp.terminate(nil)
            } catch {
                state.presentedError = PresentationError.map(error)
                openMain()
            }
        }
    }

    func reconnect() {
        state.retryBootstrap()
    }
}

/// The menu: plain menu items (sections, submenus, title + subtitle), all drawn by NSMenu.
/// Titles go in as resolved strings (`localized`), not keys.
/// Reading `actions.presentation` in `body` observes the state it is built from.
struct TrailMenuBarMenu: View {
    let actions: TrailMenuBar

    var body: some View {
        let presentation = actions.presentation
        // Debug: which worktree's Trail this is, with several open.
        if let worktree = DesktopWorktree.current {
            Button {} label: {
                Label {
                    Text(verbatim: "Trail · \(worktree)")
                } icon: {
                    Image(systemName: "arrow.triangle.branch")
                }
            }
            .disabled(true)
            Divider()
        }
        if presentation.offersContinueSetup {
            // Onboarding not finished: Trail has not started for the person yet, so the menu only
            // leads back to the setup or out of Trail (no app, Settings or devices). A problem
            // (daemon failed, a newer Trail owns it) still shows, with its way out.
            let troubled = presentation.offersReconnect || presentation.newerTrail != nil
            if troubled { statusHeader(presentation) }
            Button(Self.localized("menubar.continue_setup")) { actions.openOnboarding() }
                .disabled(presentation.isQuitting)
            Divider()
            if troubled { recoveryActions(presentation) }
            Button(Self.localized("menubar.quit_trail")) { actions.quitTrail() }
                .disabled(presentation.isQuitting)
        } else {
            fullMenu(presentation)
        }
    }

    @ViewBuilder
    private func fullMenu(_ presentation: MenuBarPresentation) -> some View {
        statusHeader(presentation)
        Button(Self.localized("menubar.open_app")) { actions.openMain() }
            .disabled(presentation.isQuitting)
        Button(Self.localized("settings.menu_item")) { actions.openSettings() }
            .disabled(presentation.isQuitting)

        if presentation.showsDevices {
            Divider()
            Section(Self.localized("menubar.started_devices")) {
                if presentation.startedDevices.isEmpty {
                    Text(verbatim: Self.localized("menubar.no_started_devices"))
                }
                ForEach(presentation.startedDevices) { device in
                    if device.isTransitioning {
                        Button {} label: { label(device, detail: Text(verbatim: Self.localized("device.state.transitioning"))) }
                            .disabled(true)
                    } else {
                        Menu {
                            Button(Self.localized("menubar.open_in_app")) { actions.open(device.id) }
                            if device.isDetached {
                                Button(Self.localized("window.show_detached"), symbol: "trail.detached-window") { actions.openSeparate(device.id) }
                            } else {
                                Button(Self.localized("window.detach"), symbol: "trail.detach-window") { actions.openSeparate(device.id) }
                            }
                            Divider()
                            Button(Self.localized("command.restart_device"), symbol: "trail.restart") { actions.restart(device.id) }
                            Button(Self.localized("command.shutdown_device"), symbol: "trail.power") { actions.shutDown(device.id) }
                        } label: {
                            label(device, detail: device.runtime.map { Text(verbatim: $0) })
                        }
                    }
                }
            }
            if !presentation.otherDevices.isEmpty {
                Menu(Self.localized("menubar.other_devices")) {
                    ForEach(presentation.otherDevices) { device in
                        Menu {
                            Button(Self.localized("menubar.start_device"), symbol: "trail.power") { actions.start(device.id) }
                                .disabled(!device.canStart)
                            Button(Self.localized("menubar.open_in_app")) { actions.open(device.id) }
                        } label: {
                            label(device, detail: device.canStart
                                ? device.runtime.map { Text(verbatim: $0) }
                                : Text(verbatim: Self.localized(device.state.localizationKey)))
                        }
                    }
                }
            }
        }

        if let sharing = actions.networkSharing {
            Divider()
            networkSharingItem(sharing).disabled(presentation.isQuitting)
        }

        Divider()
        recoveryActions(presentation)
        // No ⌘Q here: in the app ⌘Q quits only Trail Desktop.
        Button(Self.localized("menubar.quit_trail")) { actions.quitTrail() }
            .disabled(presentation.isQuitting)
    }

    /// The switch of Settings › Network; without a domain it opens Settings to add one.
    @ViewBuilder
    private func networkSharingItem(_ sharing: NetworkSharingController) -> some View {
        if sharing.status?.domains.isEmpty ?? true {
            Button(Self.localized("network_sharing.menu_set_up")) { actions.openNetworkSharing() }
        } else {
            Toggle(Self.localized("network_sharing.enabled"), isOn: Binding(
                get: { sharing.isEnabled },
                set: { actions.setNetworkSharing($0) }
            ))
        }
    }

    /// Trail's state when it is not ready, and which Trail owns the daemon when a newer one does.
    @ViewBuilder
    private func statusHeader(_ presentation: MenuBarPresentation) -> some View {
        if let status = presentation.status {
            Text(verbatim: Self.localized(status))
            if !presentation.shuttingDownDeviceNames.isEmpty {
                Text(verbatim: presentation.shuttingDownDeviceNames.formatted(.list(type: .and, width: .narrow)))
            }
            if let newer = presentation.newerTrail {
                Text(verbatim: newer.runningLine)
            }
            Divider()
        }
    }

    /// "Update Trail…" and "Try Again" under a newer Trail; "Reconnect" while Trail failed or retries.
    @ViewBuilder
    private func recoveryActions(_ presentation: MenuBarPresentation) -> some View {
        if let newer = presentation.newerTrail {
            Button(Self.localized(newer.isHomebrew ? "runtime.action.copy_update_command" : "runtime.action.update_trail")) {
                NewerTrailUpdateButton.update(newer)
            }
            Button(Self.localized("runtime.action.try_again")) { actions.reconnect() }
        }
        if presentation.offersReconnect {
            Button(Self.localized("runtime.action.retry_bootstrap")) { actions.reconnect() }
        }
    }

    /// `NSHostingMenu` builds its NSMenu items in the development language whatever the Mac's
    /// (seen with the Mac and the app in pt-BR, the menu in English, while the same keys
    /// resolve in pt-BR everywhere else). The titles are resolved here, AppKit style.
    private static func localized(_ key: LocalizedStringResource) -> String {
        String(localized: key)
    }

    private func label(_ device: MenuBarPresentation.Device, detail: Text?) -> some View {
        Label {
            Text(verbatim: device.name)
            if let detail { detail }
        } icon: {
            Image(symbol: device.systemImage)
        }
    }
}
