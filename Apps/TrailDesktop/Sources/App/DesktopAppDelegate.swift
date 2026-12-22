import AppKit
import TrailAppUI

@MainActor
final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    let state = DesktopAppState(frameLibrary: .persistent(appFolder: "TrailDesktop"), remoteNotifier: RemotePairingNotifier.shared)
    /// Which group and tool the main window's inspector shows; lives as long as the app, not the window.
    let navigation = InspectorNavigation()
    lazy var capturesWindow = CapturesWindowController(state: state)
    lazy var settingsWindow = SettingsWindowController(state: state)
    /// First-launch flow; lives as long as the app, like `navigation`.
    let onboarding = OnboardingController()
    lazy var onboardingWindow = OnboardingWindowController(controller: onboarding, state: state)
    lazy var captureWindows = CaptureWindows(library: state.captures)
    lazy var scenarioWindows = ScenarioWindows(state: state, deviceWindows: detachedWindows)
    /// Devices in their own windows; going back selects the device in the main window.
    lazy var detachedWindows = DetachedDeviceWindows(state: state) { [weak self] in
        self?.showMainWindow()
    }
    /// In the Dock only while a window is open; the menu bar item stays (menu-bar-extra).
    let presence = AppPresenceController()
    /// Where a pairing request is allowed, from a notice or Settings; nil for services without remote access.
    private lazy var remoteApproval: RemotePairingApprovalWindowController? = state.remoteAccess.map {
        RemotePairingApprovalWindowController(controller: $0, presence: presence)
    }
    private var menuBar: TrailMenuBar?
    /// A file opened the app (from Finder): its window comes up alone, without the device window.
    private var openedFileAtLaunch = false
    private var finishedLaunching = false
    /// The onboarding's close or ⌘Q is already ending the app (see `quitDuringOnboarding`).
    private var terminatingForOnboarding = false

    /// `--args -selectedDeviceID <id>`: the device this instance opens on. Read from the launch
    /// arguments only and never written back: the selection belongs to this instance's window, so
    /// another instance or build never inherits it.
    private static let launchDeviceArgument = "selectedDeviceID"

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = detachedWindows
        _ = capturesWindow
        state.openScenarioFile = { [weak self] url, deviceID in self?.scenarioWindows.open(url, deviceID: deviceID) }
        state.openScenarioRun = { [weak self] run in self?.scenarioWindows.open(run) }
        state.selectScreenReaderTool = { [navigation] in navigation.select(.screenReader) }
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        state.applyLaunchDeviceSelection(arguments[Self.launchDeviceArgument] as? String)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            state.start()
            state.startObservingPairing()
            watchPendingPresentations()
            watchPlatformJobs()
            watchAgentDetection()
            Task { await TrailDesktopAgentIntegrationService().updateOutdatedSkills() }
            presence.start()
            RemotePairingNotifier.shared.install(
                forget: { [state] clientID in await state.remoteAccess?.revoke(clientID: clientID) ?? false },
                openRemoteAccess: { [weak self] in self?.showRemoteAccessSettings() },
                decide: { [state] requestID, allow, code in
                    await state.remoteAccess?.decide(requestID: requestID, allow: allow, code: code)
                },
                openApproval: { [weak self] presentation in await self?.remoteApproval?.present(presentation) }
            )
            state.showRemoteApproval = { [weak self] in self?.showRemoteApproval() }
            menuBar = TrailMenuBar(
                state: state,
                presence: presence,
                detachedWindows: detachedWindows,
                onboarding: onboarding,
                openSettingsAction: { [weak self] tab in self?.showSettings(tab: tab) },
                openOnboardingAction: { [weak self] in self?.showOnboarding() }
            )
        }
        finishedLaunching = true
        // The main window is a scene and opens itself at launch (its placement flags are read by
        // `MainWindowBridge`); a capture or a Scenario opened from Finder comes up alone.
        if openedFileAtLaunch { MainWindowBridge.shared.keepClosedAtLaunch() }
        // First launch (nothing completed): the onboarding comes up alone, the main window is its
        // hand-off. Not under test, which has no scene to keep closed.
        if !openedFileAtLaunch, !onboarding.isCompleted,
           ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            MainWindowBridge.shared.keepClosedAtLaunch(placesNextWindow: true)
            showOnboarding()
        }
    }

    /// The onboarding window in front. `restart` starts at the intro (Help › Welcome to Trail);
    /// Continue Setup… keeps the page this run reached.
    func showOnboarding(restart: Bool = false) {
        onboarding.onFinish = { [weak self] in self?.finishOnboarding() }
        onboarding.onQuit = { [weak self] in self?.quitDuringOnboarding() }
        if restart { onboarding.restartFromIntro() }
        onboardingWindow.show(presence: presence)
    }

    /// The hand-off: the device that is ready opens in the main window.
    private func finishOnboarding() {
        let target = OnboardingPresentation.readyTarget(
            snapshot: state.platformSetup.snapshot, devices: state.devices, skipped: onboarding.skipped,
            physicalReadyID: state.onboardingPhone.readyDeviceID
        )
        if let target { state.selectDevice(target) }
        showMainWindow()
    }

    /// The onboarding was closed before its last button: Trail ends, menu bar item included, and the main
    /// window does not open. Skipped when ⌘Q already is the terminate that closes the window.
    private func quitDuringOnboarding() {
        guard !terminatingForOnboarding else { return }
        terminatingForOnboarding = true
        DesktopLog.runtime.debug("Onboarding left before concluding: quitting Trail, daemon included")
        // The person never got to start Trail: nothing of it stays behind, not the menu bar item and not
        // the daemon (devices keep running, like the Keep Running policy). A daemon that fails to stop
        // is logged and the app quits anyway: staying open would contradict the close. Runs after this
        // close or terminate request unwinds (re-entering AppKit from `windowWillClose` breaks it).
        Task { @MainActor [state] in
            do {
                try await state.quitTrail(shuttingDownDevices: false)
            } catch {
                DesktopLog.runtime.error("Daemon did not stop on the onboarding's quit code=\(error: error)")
            }
            DesktopQuitIntent.allowTerminate()
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    /// A setup job that starts on a skipped platform, from anywhere, undoes the skip (D3): the
    /// platform comes back to the sidebar footer. Follows the pushed state, no polling.
    private func watchPlatformJobs() {
        onboarding.reconcile(liveJobs: state.platformSetup.liveJobPlatforms)
        withObservationTracking {
            _ = state.platformSetup.liveJobPlatforms
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.watchPlatformJobs() }
            }
        }
    }

    /// The Agents page is part of the flow only when a coding agent is on this Mac: the pages follow the
    /// settings controller's snapshots (pushed, no polling).
    private func watchAgentDetection() {
        onboarding.update(
            presentation: OnboardingPresentation(
                agentsDetected: OnboardingPresentation.agentsDetected(in: state.settings.agentSnapshots)
            )
        )
        withObservationTracking {
            _ = state.settings.agentSnapshots
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.watchAgentDetection() }
            }
        }
    }

    /// The pairing sheet and the error alert are presented by the main window's views, which a
    /// closed window does not have: when one becomes pending with the window closed, the window
    /// opens (the old AppKit window kept its hosting view alive, so these showed even closed).
    private func watchPendingPresentations() {
        showMainWindowIfPresentationPending()
        withObservationTracking {
            _ = state.pairing.sheet != nil
            _ = state.presentedError
        } onChange: { [weak self] in
            // Fires before the change lands: read the new values on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.watchPendingPresentations()
                }
            }
        }
    }

    /// Also run when the watch starts: one already pending would get no change to notice.
    private func showMainWindowIfPresentationPending() {
        let pending = state.pairing.sheet != nil || state.presentedError != nil
        if pending, !MainWindowBridge.shared.isShown { showMainWindow() }
    }

    /// The main window in front, through the Dock rule (`.regular` first, or it opens behind).
    private func showMainWindow() {
        MainWindowBridge.shared.show(presence: presence)
    }

    /// Trail › Settings, on the Remote tab.
    private func showRemoteAccessSettings() {
        showSettings(tab: .remoteAccess)
    }

    private func showRemoteApproval() {
        Task { await remoteApproval?.present() }
    }

    func showSettings(tab: DesktopSettingsTab? = nil) {
        settingsWindow.show(tab: tab)
        if let window = settingsWindow.window { presence.bringForward(window) }
    }

    /// Closing the last window leaves Trail in the menu bar (out of the Dock). Only quitting Trail
    /// completely (or the system ending the session) ends the process; see
    /// `applicationShouldTerminate`.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Before the onboarding is concluded, ⌘Q ends Trail whole (`OnboardingController.quitEndsApp`).
    /// Otherwise ⌘Q and the app menu's Quit follow "Keep Trail in the menu bar" (Settings › General, the
    /// daemon's quit settings, on by default). On: they close Trail Desktop only; the windows go,
    /// the app leaves the Dock (`.accessory`) and the process, the menu bar item and the daemon keep
    /// running. Off: they take the menu bar's Quit Trail Completely path (alert and devices policy).
    /// The process ends only once that path allows it (`DesktopQuitIntent`), when the system ends
    /// the session (logout, restart, shutdown) or when an accepted update quits Trail to replace it
    /// (`AppUpdater.isRelaunchingForUpdate`). Rules and their order: `AppTerminationPolicy`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let decision = AppTerminationPolicy.decide(.init(
            quitIntentAllowed: DesktopQuitIntent.consume(),
            systemSessionEnding: DesktopQuitIntent.isSystemSessionEnding(),
            updateRelaunching: AppUpdater.shared.isRelaunchingForUpdate,
            onboardingQuitEndsApp: onboarding.quitEndsApp,
            keepInMenuBar: state.settings.quitSettings.keepInMenuBar,
            hasMenuBar: menuBar != nil
        ))
        switch decision {
        case .terminateNow:
            DesktopLog.runtime.debug("Terminate allowed: quit path, system session ending or update relaunch")
            return .terminateNow
        case .quitDuringOnboarding:
            // ⌘Q before concluding the setup quits for real, whatever "Keep Trail in the menu bar" says,
            // and stops the daemon first; the quit itself comes back through `DesktopQuitIntent`.
            DesktopLog.runtime.debug("Terminate requested before the onboarding was concluded: stopping the daemon first")
            quitDuringOnboarding()
            return .terminateCancel
        case .quitCompletely:
            DesktopLog.runtime.debug("Terminate requested by the user: quitting Trail completely (keep in menu bar is off)")
            // After this terminate request unwinds: the alert runs its own modal loop.
            DispatchQueue.main.async { [menuBar] in menuBar?.quitTrail() }
            return .terminateCancel
        case .closeWindows:
            DesktopLog.runtime.debug("Terminate requested by the user: closing the windows only")
            for window in NSApp.windows where window.canBecomeMain && (window.isVisible || window.isMiniaturized) {
                window.close()
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let captures = urls.filter(CaptureWindows.isCapture)
        for url in captures { captureWindows.open(url) }
        let scenarios = urls.filter(ScenarioWindows.isScenario)
        for url in scenarios { scenarioWindows.open(url) }
        let hasFiles = !captures.isEmpty || !scenarios.isEmpty
        let links = urls.filter { !CaptureWindows.isCapture($0) && !ScenarioWindows.isScenario($0) }
        for url in links { state.openDeviceLink(url) }
        // The update link installs without any window of ours.
        if !links.isEmpty, !hasFiles, links.allSatisfy(DesktopLink.isUpdateRequest) { return }
        if links.isEmpty, hasFiles {
            if !finishedLaunching { openedFileAtLaunch = true }
            return
        }
        showMainWindow()
    }
}

/// Why the process may end. `NSApp.terminate` from ⌘Q or the app menu is a request that follows
/// "Keep Trail in the menu bar"; Quit Trail Completely marks its terminate with `allowTerminate()`.
@MainActor
enum DesktopQuitIntent {
    private static var allowed = false

    /// Call right before `NSApp.terminate(nil)` on the real quit path.
    static func allowTerminate() { allowed = true }

    /// True once per `allowTerminate()`.
    static func consume() -> Bool {
        defer { allowed = false }
        return allowed
    }

    /// True for a quit Apple event the system sends when the session ends (log out, restart, shut
    /// down, including their dialog variants); false for ⌘Q and the Dock's Quit (no reason).
    static func isSystemSessionEnding() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication) else { return false }
        let reasonKey = AEKeyword(kAEQuitReason)
        let reason = event.attributeDescriptor(forKeyword: reasonKey)?.enumCodeValue
            ?? event.paramDescriptor(forKeyword: reasonKey)?.enumCodeValue
        guard let reason else { return false }
        let sessionEnding: Set<OSType> = [
            OSType(kAELogOut), OSType(kAEReallyLogOut),
            OSType(kAEShowRestartDialog), OSType(kAERestart),
            OSType(kAEShowShutdownDialog), OSType(kAEShutDown),
        ]
        return sessionEnding.contains(reason)
    }
}
