import Foundation
import TrailClient

/// What the first-launch onboarding shows, from the app's own state: a pure value, as
/// `MenuBarPresentation` is, so the tests cover it without a window.
struct OnboardingPresentation: Equatable {
    /// The pages, in order. The intro is a layer of the window; the others come with their pages.
    enum Step: String, Equatable, CaseIterable {
        case intro
        case mac
        case agents
        case done
    }

    let steps: [Step]

    /// Intro, This Mac and the last page.
    init(steps: [Step] = [.intro, .mac, .done]) {
        self.steps = steps
    }

    /// Intro, This Mac, Agents only when a coding agent was found on this Mac, then the last page.
    init(agentsDetected: Bool) {
        self.init(steps: [.intro, .mac] + (agentsDetected ? [.agents] : []) + [.done])
    }

    /// Whether any of the agent snapshots is an agent found on this Mac.
    static func agentsDetected(in snapshots: [DesktopAgentIntegrationSnapshot]) -> Bool {
        snapshots.contains(where: \.isDetected)
    }

    func isLast(_ index: Int) -> Bool {
        index >= steps.count - 1
    }

    // MARK: This Mac

    /// The person has started something on This Mac: a platform (not skipped) that is ready or has a
    /// setup job running, a device on a cable that is ready, or an app instance engine installed or on
    /// its way. Continue waits for this, never for a download to end.
    static func hasStarted(
        snapshot: TrailPlatformSetupSnapshot?, skipped: Set<DevicePlatform> = [], physicalReady: Bool = false,
        engineStarted: Bool = false
    ) -> Bool {
        if physicalReady || engineStarted { return true }
        return (snapshot?.platforms ?? []).contains { entry in
            guard !skipped.contains(entry.platform) else { return false }
            return entry.status == .ready || isLive(entry)
        }
    }

    /// Whether a setup job runs on the platform now (outcome not decided yet).
    static func isLive(_ entry: TrailPlatformSetupEntry) -> Bool {
        entry.job != nil && entry.job?.outcome == nil
    }

    /// What is left to download for the platforms in use: the plan's download sizes of the platforms
    /// that are not skipped, not ready and not waiting on Xcode (nothing downloads before it).
    static func downloadBytes(snapshot: TrailPlatformSetupSnapshot?, skipped: Set<DevicePlatform> = []) -> Int64 {
        (snapshot?.platforms ?? []).reduce(into: 0) { total, entry in
            guard !skipped.contains(entry.platform), entry.status == .needsAction, !waitsOnXcode(entry) else { return }
            total += entry.plan.compactMap(\.downloadBytes).reduce(0, +)
        }
    }

    /// The reason the platform waits on, the plan's own blocked toolchain winning (as the facts do).
    private static func effectiveReason(_ entry: TrailPlatformSetupEntry) -> TrailPlatformSetupReason? {
        var reason = entry.reason
        for step in entry.plan {
            if case let .toolchain(blocked)? = step.blockedBy { reason = blocked }
        }
        return reason
    }

    /// Xcode is not on this Mac: a real iPhone needs it too (its developer disk image comes with it).
    static func xcodeMissing(_ entry: TrailPlatformSetupEntry?) -> Bool {
        entry.flatMap(effectiveReason) == .xcodeNotInstalled
    }

    private static func waitsOnXcode(_ entry: TrailPlatformSetupEntry) -> Bool {
        switch effectiveReason(entry) {
        case .xcodeNotInstalled, .xcodeUnsupported, .xcodeNeedsFirstLaunch: return true
        default: return false
        }
    }

    /// "Set Up Later" is offered while there is something to set up and nothing is running.
    static func canSkip(_ entry: TrailPlatformSetupEntry) -> Bool {
        entry.status != .ready && !isLive(entry)
    }

    /// The device the hand-off opens: the first available device of a platform that is ready and not
    /// skipped (preferring the one the setup made, `entry.device.name`), else the physical device the
    /// onboarding card calls ready (`physicalReadyID`, `OnboardingPhoneCard.readyDeviceID`), else nil
    /// (the main window opens on its own choice).
    static func readyTarget(
        snapshot: TrailPlatformSetupSnapshot?,
        devices: [DesktopDevice],
        skipped: Set<DevicePlatform> = [],
        physicalReadyID: String? = nil
    ) -> String? {
        readyDevice(snapshot: snapshot, devices: devices, skipped: skipped, physicalReadyID: physicalReadyID)?.id
    }

    /// `readyTarget`'s device itself: its name is on the last page's button.
    ///
    /// A physical device is judged by the same verdict as its card on This Mac (the Doctor's checks,
    /// which is also what lets Continue go on), never by the session's readiness: that stays `notProbed`
    /// until something opens the device, so asking for `.ready` left a phone the card calls ready out of
    /// the hand-off. Still connected and not `unavailable`; a failed probe is the card's business.
    static func readyDevice(
        snapshot: TrailPlatformSetupSnapshot?,
        devices: [DesktopDevice],
        skipped: Set<DevicePlatform> = [],
        physicalReadyID: String? = nil
    ) -> DesktopDevice? {
        for platform in DevicePlatform.allCases where !skipped.contains(platform) {
            guard let entry = snapshot?.platforms.first(where: { $0.platform == platform }),
                  entry.status == .ready else { continue }
            let candidates = devices.filter {
                $0.platform == platform.desktopPlatform && !$0.isPhysical && Self.isAvailable($0)
            }
            let preferred = entry.device.flatMap { made in candidates.first { $0.name == made.name } }
            if let device = preferred ?? candidates.first { return device }
        }
        guard let physicalReadyID else { return nil }
        return devices.first {
            $0.id == physicalReadyID && $0.isPhysical && $0.presence == .connected && $0.state != .unavailable
        }
    }

    // MARK: Ready page

    /// One card of the last page: a result of the setup, never an offer. At most three: iOS, Android and
    /// the agents. A platform that was skipped, or not started and not failed, has none unless its
    /// device on the cable is ready (the device lives in its platform's card, not in one of its own).
    enum DoneCard: Equatable, Identifiable {
        enum PlatformState: Equatable {
            case ready
            /// A job runs; the fraction is nil while it contacts, installs or creates.
            case downloading(fraction: Double?)
            /// The last job failed; the card offers the row's own retry.
            case failed
        }

        /// `deviceCount`: the usable simulators or emulators of the platform (physical ones excluded),
        /// 0 when the platform itself is not active. `physicalCount`: the device on the cable that the
        /// card on This Mac calls ready (0 or 1). `state`: the platform's own status, or `.ready` when
        /// only the device on the cable or the app instances made the card. `instances`: the platform's
        /// app instance engine is installed or on its way.
        case platform(DevicePlatform, deviceCount: Int, physicalCount: Int, instances: Bool = false, state: PlatformState)
        /// Shown when an agent was found; `connected` may be empty.
        case agents(connected: [DesktopAgentKind])

        var id: String {
            switch self {
            case let .platform(platform, _, _, _, _): "platform.\(platform.rawValue)"
            case .agents: "agents"
            }
        }
    }

    /// The cards of the last page, in order: iOS, Android, the agents. Pure over the pushed state (the
    /// platform setup, the physical card, the agent snapshots).
    static func doneCards(
        snapshot: TrailPlatformSetupSnapshot?,
        progress: (DevicePlatform) -> PlatformSetupController.Progress? = { _ in nil },
        engine: (DevicePlatform) -> InstanceEngine? = { _ in nil },
        skipped: Set<DevicePlatform> = [],
        phone: OnboardingPhoneCard,
        devices: [DesktopDevice],
        agents: [DesktopAgentIntegrationSnapshot]
    ) -> [DoneCard] {
        let physicalPlatform = phone.readyDeviceID
            .flatMap { id in devices.first { $0.id == id } }
            .map { $0.platform == .android ? DevicePlatform.android : .ios }
        var cards: [DoneCard] = DevicePlatform.allCases.compactMap { platform in
            let physical = physicalPlatform == platform ? 1 : 0
            var active: DoneCard.PlatformState?
            var entryProgress: PlatformSetupController.Progress?
            if !skipped.contains(platform), let entry = snapshot?.platforms.first(where: { $0.platform == platform }) {
                entryProgress = progress(platform)
                if entry.status == .ready {
                    active = .ready
                } else if isLive(entry) {
                    active = .downloading(fraction: entryProgress?.fraction)
                } else if PlatformSetupRowContent.make(entry: entry, progress: entryProgress)?.failed == true {
                    active = .failed
                }
            }
            let engine = engine(platform)
            let instances = engine?.hasStarted == true
            guard active != nil || physical > 0 || instances else { return nil }
            // Usable ones only: a simulator whose runtime is missing is on the list but opens nothing.
            let count = active == nil ? 0
                : devices.filter { $0.platform == platform.desktopPlatform && !$0.isPhysical && Self.isAvailable($0) }.count
            let alone: DoneCard.PlatformState = physical == 0 && engine?.isArriving == true ? .downloading(fraction: nil) : .ready
            return .platform(
                platform, deviceCount: count, physicalCount: physical, instances: instances, state: active ?? alone
            )
        }
        if agentsDetected(in: agents) {
            cards.append(.agents(connected: agents.filter { $0.isDetected && $0.isConnected }.map(\.agent)))
        }
        return cards
    }

    /// The platforms with a setup job running that the person did not leave for later: what the footer's
    /// download indicator follows off This Mac and the last page.
    static func downloading(snapshot: TrailPlatformSetupSnapshot?, skipped: Set<DevicePlatform> = []) -> [DevicePlatform] {
        (snapshot?.platforms ?? []).filter { !skipped.contains($0.platform) && isLive($0) }.map(\.platform)
    }

    private static func isAvailable(_ device: DesktopDevice) -> Bool {
        device.state != .unavailable && device.state != .unknown
    }
}

private extension DevicePlatform {
    var desktopPlatform: DesktopDevicePlatform {
        switch self {
        case .ios: .iOS
        case .android: .android
        }
    }
}
