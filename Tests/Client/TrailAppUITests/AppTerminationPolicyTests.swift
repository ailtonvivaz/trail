import Testing
@testable import TrailAppUI

@Suite("App termination policy")
struct AppTerminationPolicyTests {
    typealias Request = AppTerminationPolicy.Request

    @Test("An accepted update quits Trail whatever the menu bar setting, onboarding or windows say",
          arguments: [true, false], [true, false])
    func updateQuitsEverywhere(keepInMenuBar: Bool, onboarding: Bool) {
        // Regression: the installer's quit event was answered like ⌘Q, so the update never replaced Trail.
        let decision = AppTerminationPolicy.decide(Request(
            updateRelaunching: true, onboardingQuitEndsApp: onboarding, keepInMenuBar: keepInMenuBar
        ))
        #expect(decision == .terminateNow)
    }

    @Test("An accepted update quits without a menu bar item too")
    func updateWithoutMenuBar() {
        #expect(AppTerminationPolicy.decide(Request(updateRelaunching: true, keepInMenuBar: false, hasMenuBar: false)) == .terminateNow)
    }

    @Test("⌘Q with the menu bar setting on only closes the windows")
    func quitKeepsMenuBar() {
        #expect(AppTerminationPolicy.decide(Request()) == .closeWindows)
    }

    @Test("⌘Q with the menu bar setting off runs Quit Trail Completely")
    func quitCompletely() {
        #expect(AppTerminationPolicy.decide(Request(keepInMenuBar: false)) == .quitCompletely)
        #expect(AppTerminationPolicy.decide(Request(keepInMenuBar: false, hasMenuBar: false)) == .closeWindows)
    }

    @Test("⌘Q before the onboarding is concluded stops the daemon first")
    func quitDuringOnboarding() {
        #expect(AppTerminationPolicy.decide(Request(onboardingQuitEndsApp: true)) == .quitDuringOnboarding)
    }

    @Test("The quit Trail Completely path and a system logout end the process")
    func allowedQuits() {
        #expect(AppTerminationPolicy.decide(Request(quitIntentAllowed: true)) == .terminateNow)
        #expect(AppTerminationPolicy.decide(Request(systemSessionEnding: true, onboardingQuitEndsApp: true)) == .terminateNow)
    }

    @Test("A cancelled or failed update no longer lets a quit end the app")
    func cancelledUpdate() {
        var gate = UpdateRelaunchGate()
        #expect(!gate.isArmed)
        gate.willRelaunch()
        #expect(gate.isArmed)
        gate.cancel()
        let decision = AppTerminationPolicy.decide(Request(updateRelaunching: gate.isArmed))
        #expect(decision == .closeWindows)
    }
}
