import Foundation
import Observation
import Sparkle
import TrailAppUI
import TrailLogging

/// In-app updates (Sparkle). Off while the bundle has no `SUFeedURL` or `SUPublicEDKey` (Debug builds): no controller
/// is created, so Sparkle never starts and the menu item is hidden.
///
/// Two ways in. "Check for Updates…" (and the newer-Trail gate) is Sparkle's standard flow with its
/// own window. `requestInstall()`, from the CLI's `trail://update?install=1` link, is direct:
/// a background check that downloads on its own and, once the update is ready, installs and
/// relaunches without any Sparkle window. No update found, or a failure, only reaches the debug log.
@MainActor
@Observable
final class AppUpdater: NSObject, SPUUpdaterDelegate {
    static let shared = AppUpdater()

    /// The person accepted an update and Sparkle's installer is about to quit Trail and relaunch it
    /// (menu, daily check, the CLI's request): the quit event that follows must end the app.
    var isRelaunchingForUpdate: Bool { relaunchGate.isArmed }

    /// False in Debug: there is no feed, so nothing here does anything.
    let isEnabled: Bool
    private(set) var canCheckForUpdates = false

    @ObservationIgnored private var relaunchGate = UpdateRelaunchGate()
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var sessionObservation: NSKeyValueObservation?
    /// A direct install was asked for (waiting or running): the delegate installs the download at once.
    @ObservationIgnored private var installRequested = false
    /// Our own background check is running. Until then a request waits for Sparkle's current session.
    @ObservationIgnored private var requestedCheckRunning = false
    /// `automaticallyDownloadsUpdates` as the person had it, put back when the direct install ends.
    @ObservationIgnored private var automaticDownloadsBeforeRequest: Bool?

    override init() {
        func info(_ key: String) -> String {
            (Bundle.main.object(forInfoDictionaryKey: key) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        // Without the public key Sparkle refuses to start and says so in an alert at launch: off instead.
        isEnabled = !info("SUFeedURL").isEmpty && !info("SUPublicEDKey").isEmpty
        super.init()
        guard isEnabled else {
            DesktopLog.runtime.debug("Updater off: the bundle has no SUFeedURL or SUPublicEDKey")
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.controller = controller
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            let value = change.newValue ?? false
            Task { @MainActor in self?.canCheckForUpdates = value }
        }
        // Sparkle drops a background check while another session runs (its own scheduled check at
        // launch, or the "check automatically?" prompt on the second launch): a waiting request starts
        // when that session ends. Seen: the CLI's request arrived during the prompt and
        // Sparkle logged "-checkForUpdatesInBackground called but .sessionInProgress == YES".
        sessionObservation = controller.updater.observe(\.sessionInProgress, options: [.new]) { [weak self] _, change in
            guard change.newValue == false else { return }
            Task { @MainActor in self?.startRequestedCheckIfIdle() }
        }
    }

    /// Sparkle's standard flow, with its window.
    func checkForUpdates() {
        guard let controller, canCheckForUpdates else {
            DesktopLog.runtime.debug("Update check skipped enabled=\(self.isEnabled, privacy: .public) canCheck=\(self.canCheckForUpdates, privacy: .public)")
            return
        }
        controller.checkForUpdates(nil)
    }

    /// The CLI's request: check in the background, download, install and relaunch without UI.
    func requestInstall() {
        guard let controller, isEnabled else {
            DesktopLog.runtime.debug("Update install request ignored: the updater is off")
            return
        }
        guard !installRequested else {
            DesktopLog.runtime.debug("Update install request ignored: one is already in flight")
            return
        }
        installRequested = true
        DesktopLog.runtime.debug("Update install requested by link sessionInProgress=\(controller.updater.sessionInProgress, privacy: .public)")
        startRequestedCheckIfIdle()
    }

    /// Starts the requested background check once Sparkle has no session of its own running.
    private func startRequestedCheckIfIdle() {
        guard installRequested, !requestedCheckRunning, let updater = controller?.updater else { return }
        guard !updater.sessionInProgress else {
            DesktopLog.runtime.debug("Update install request waits for the current Sparkle session")
            return
        }
        requestedCheckRunning = true
        // Set here, not when the request arrives: the session it waited for (the "check automatically?"
        // prompt) writes the person's download choice and would turn this off again.
        automaticDownloadsBeforeRequest = updater.automaticallyDownloadsUpdates
        updater.automaticallyDownloadsUpdates = true
        DesktopLog.runtime.debug("Update install check started")
        updater.checkForUpdatesInBackground()
    }

    /// Ends the direct install session and puts the person's download setting back.
    private func finishRequest() {
        guard installRequested else { return }
        installRequested = false
        requestedCheckRunning = false
        if let previous = automaticDownloadsBeforeRequest {
            controller?.updater.automaticallyDownloadsUpdates = previous
        }
        automaticDownloadsBeforeRequest = nil
    }

    // MARK: SPUUpdaterDelegate (Sparkle calls these on the main thread)

    nonisolated func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        // Decided on the main actor; the handler itself is called outside the isolated closure so it
        // is never sent across regions (Sparkle calls this delegate on the main thread).
        let install = MainActor.assumeIsolated { () -> Bool in
            // Only our own check cycle: a request still waiting must not install an update Sparkle
            // downloaded for its own scheduled check.
            guard requestedCheckRunning else { return false }
            DesktopLog.runtime.debug("Installing the downloaded update now version=\(item.displayVersionString, privacy: .private)")
            finishRequest()
            return true
        }
        if install { immediateInstallHandler() }
        return install
    }

    /// Sparkle sends this before the quit event in every path that relaunches: "Install and Relaunch" in its
    /// window, the direct install, and an update downloaded earlier. An update installed when the person
    /// quits on their own does not relaunch, so it never reaches here and ⌘Q keeps its behavior.
    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated {
            DesktopLog.runtime.debug("Update accepted: the next quit ends Trail so the update can replace it")
            relaunchGate.willRelaunch()
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        MainActor.assumeIsolated {
            guard requestedCheckRunning else { return }
            DesktopLog.runtime.debug("Update install request: no update found reason=\(error: error)")
            finishRequest()
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        MainActor.assumeIsolated {
            DesktopLog.runtime.debug("Update aborted requested=\(self.requestedCheckRunning, privacy: .public) error=\(error: error)")
            relaunchGate.cancel()
            if requestedCheckRunning { finishRequest() }
        }
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        MainActor.assumeIsolated {
            // A cycle that ends in an error did not relaunch: a later quit is the person's again.
            if error != nil { relaunchGate.cancel() }
            // Another session ending (launch check, prompt) must not cancel a request still waiting.
            guard requestedCheckRunning else { return }
            if let error {
                DesktopLog.runtime.debug("Update install request: cycle ended error=\(error: error)")
            }
            finishRequest()
        }
    }
}
