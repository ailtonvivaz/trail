import Foundation
import Observation
import TrailClient

/// The first-launch flow's own state: which page, which way it moved, and whether the person got
/// to the end. Nothing of product lives here (what the pages show comes from the app's topics);
/// completion is a local preference of this Desktop, like the sidebar footer's dismissed offers.
@MainActor
@Observable
final class OnboardingController {
    static let completedKey = "onboarding.completed"
    static let skippedKey = "onboarding.skippedPlatforms"

    private(set) var presentation: OnboardingPresentation
    private(set) var stepIndex = 0
    private(set) var goingBack = false
    /// Set by the window: closes it, which is the hand-off.
    @ObservationIgnored var close: () -> Void = {}
    /// The hand-off, run when the window closes after the last page's button (select the ready device,
    /// open the main window).
    @ObservationIgnored var onFinish: () -> Void = {}
    /// Run when the window closes before the setup was concluded: Trail quits for real (menu bar item
    /// included), the main window never opens.
    @ObservationIgnored var onQuit: () -> Void = {}
    /// The window is on screen. Set by the window; ⌘Q reads it (see `quitEndsApp`).
    @ObservationIgnored var windowIsOpen = false

    @ObservationIgnored private let defaults: UserDefaults
    /// False for a run launched with `-onboarding.completed`: its changes stay in memory.
    @ObservationIgnored private let persists: Bool

    /// The domain shared by every development build: each worktree's Debug has its own bundle id
    /// (`app.vivaz.Trail.dev.<slug>`), and a Mac set up once is set up for all of them.
    /// `scripts/reset-onboarding.sh` clears it to see the onboarding again.
    static let debugSuite = "app.vivaz.Trail.dev"

    /// Where the onboarding's state lives: the shared development domain in Debug, the app's own in
    /// Release.
    static var storedDefaults: UserDefaults {
        #if DEBUG
        UserDefaults(suiteName: debugSuite) ?? .standard
        #else
        .standard
        #endif
    }

    init(defaults: UserDefaults = OnboardingController.storedDefaults, presentation: OnboardingPresentation = OnboardingPresentation()) {
        self.defaults = defaults
        self.presentation = presentation
        // `-onboarding.completed NO` at launch: a run of its own. It starts from a fresh onboarding
        // and writes nothing, so the domain every worktree's Debug shares is left as it was.
        let launchOverride = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[Self.completedKey] != nil
        persists = !launchOverride
        if launchOverride {
            isCompleted = UserDefaults.standard.bool(forKey: Self.completedKey)
            skipped = []
        } else {
            isCompleted = defaults.bool(forKey: Self.completedKey)
            skipped = Set((defaults.stringArray(forKey: Self.skippedKey) ?? []).compactMap(DevicePlatform.init(rawValue:)))
        }
    }

    var steps: [OnboardingPresentation.Step] { presentation.steps }
    var current: OnboardingPresentation.Step { steps[min(stepIndex, steps.count - 1)] }
    var isLast: Bool { presentation.isLast(stepIndex) }
    /// No Back to the intro: it is a welcome, not a step (the second page starts the setup).
    var canGoBack: Bool { stepIndex > 1 }

    /// Read from the defaults at start (a launch argument, `-onboarding.completed NO`, wins over the
    /// stored value without writing anything) and kept here so the menu bar observes it.
    private(set) var isCompleted: Bool {
        didSet { if persists { defaults.set(isCompleted, forKey: Self.completedKey) } }
    }

    /// Platforms the person said they do not use on this Mac ("Set Up Later", D3): a local preference of
    /// this Desktop, like the sidebar footer's dismissed offers. A skipped platform leaves the sidebar
    /// footer and its not-configured row; Settings › Platforms keeps it, and a job on it brings it back.
    private(set) var skipped: Set<DevicePlatform> {
        didSet { if persists { defaults.set(skipped.map(\.rawValue).sorted(), forKey: Self.skippedKey) } }
    }

    func skip(_ platform: DevicePlatform) {
        skipped.insert(platform)
    }

    func unskip(_ platform: DevicePlatform) {
        skipped.remove(platform)
    }

    /// A setup job started on a skipped platform (from Settings, the sidebar, the CLI or the MCP): the
    /// person wants it after all, so it is not skipped any more. Called with the daemon's live jobs.
    func reconcile(liveJobs: [DevicePlatform]) {
        let revived = skipped.intersection(liveJobs)
        if !revived.isEmpty { skipped.subtract(revived) }
    }

    func next() {
        guard !isLast else { finish(); return }
        goingBack = false
        stepIndex += 1
    }

    func back() {
        guard stepIndex > 0 else { return }
        goingBack = true
        stepIndex -= 1
    }

    /// The last page's button: the end was reached. Never waits for a download; it goes on in the sidebar.
    func finish() {
        isCompleted = true
        close()
    }

    /// Closing the onboarding before the last page's button ends Trail (X or ⌘Q): the person left the
    /// setup, so nothing stays behind, neither the main window nor the menu bar item, and it comes back
    /// on the next launch. Once concluded, closing it again (Help › Welcome to Trail) only closes the window.
    static func closeEndsApp(completed: Bool) -> Bool { !completed }

    /// ⌘Q while the onboarding is on screen and not concluded quits Trail as `closeEndsApp` does.
    var quitEndsApp: Bool { windowIsOpen && Self.closeEndsApp(completed: isCompleted) }

    /// Closing the window by any road: the hand-off after the button, a real quit before it.
    func windowWillClose() {
        windowIsOpen = false
        if Self.closeEndsApp(completed: isCompleted) { onQuit() } else { onFinish() }
    }

    /// Opens at the intro (Help › Welcome to Trail, a new launch).
    func restartFromIntro() {
        goingBack = false
        stepIndex = 0
    }

    func update(presentation: OnboardingPresentation) {
        guard presentation != self.presentation else { return }
        self.presentation = presentation
        stepIndex = min(stepIndex, presentation.steps.count - 1)
    }
}
