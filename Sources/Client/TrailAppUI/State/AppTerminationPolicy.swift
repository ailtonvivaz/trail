/// Whether Trail Desktop's process may end for a quit request, decided from facts the app delegate reads.
/// Pure so the order of the rules is testable without AppKit or Sparkle.
public enum AppTerminationPolicy {
    public struct Request: Sendable, Equatable {
        /// Quit Trail Completely (or the onboarding's quit) already ran its own shutdown and allowed this terminate.
        public var quitIntentAllowed: Bool
        /// The system is ending the session (log out, restart, shut down).
        public var systemSessionEnding: Bool
        /// The person accepted an update and the installer is about to quit and relaunch Trail.
        public var updateRelaunching: Bool
        /// The onboarding window is open and not concluded: ⌘Q ends Trail whole.
        public var onboardingQuitEndsApp: Bool
        /// "Keep Trail in the menu bar" is on.
        public var keepInMenuBar: Bool
        /// The menu bar item exists, so Quit Trail Completely can run.
        public var hasMenuBar: Bool

        public init(
            quitIntentAllowed: Bool = false,
            systemSessionEnding: Bool = false,
            updateRelaunching: Bool = false,
            onboardingQuitEndsApp: Bool = false,
            keepInMenuBar: Bool = true,
            hasMenuBar: Bool = true
        ) {
            self.quitIntentAllowed = quitIntentAllowed
            self.systemSessionEnding = systemSessionEnding
            self.updateRelaunching = updateRelaunching
            self.onboardingQuitEndsApp = onboardingQuitEndsApp
            self.keepInMenuBar = keepInMenuBar
            self.hasMenuBar = hasMenuBar
        }
    }

    public enum Decision: Sendable, Equatable {
        /// The process ends now.
        case terminateNow
        /// Stop the daemon, then quit (onboarding left before its last button).
        case quitDuringOnboarding
        /// Run Quit Trail Completely (alert and devices policy), then quit.
        case quitCompletely
        /// Close the windows; the process stays in the menu bar.
        case closeWindows
    }

    public static func decide(_ request: Request) -> Decision {
        if request.quitIntentAllowed { return .terminateNow }
        if request.systemSessionEnding { return .terminateNow }
        // An accepted update ends Trail by itself: no alert, no daemon or device shutdown. The daemon and the
        // devices keep running; the relaunched Trail picks them up.
        if request.updateRelaunching { return .terminateNow }
        if request.onboardingQuitEndsApp { return .quitDuringOnboarding }
        if !request.keepInMenuBar, request.hasMenuBar { return .quitCompletely }
        return .closeWindows
    }
}

/// Remembers that an accepted update is about to quit and relaunch the app. Armed by the updater's
/// "will relaunch" callback, which Sparkle sends before the quit event; cleared when the update
/// is aborted or its cycle ends, so a cancelled or failed update never leaves a later ⌘Q ending the app.
public struct UpdateRelaunchGate: Sendable, Equatable {
    public private(set) var isArmed = false

    public init() {}

    public mutating func willRelaunch() { isArmed = true }

    /// The update was aborted, failed or its cycle ended without relaunching.
    public mutating func cancel() { isArmed = false }
}
