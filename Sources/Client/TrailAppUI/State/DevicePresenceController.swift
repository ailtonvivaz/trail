import Foundation
import Observation
import TrailClient
import TrailLogging
import TrailMirror

/// Tracks who controls the device this mirror shows, pushed live by the daemon on `deviceDrivers`.
///
/// Desktop and Trail Mobile represent the same human and never put each other in Watch mode or
/// draw a presence glow for each other. Only an external agent (CLI or MCP client) holding
/// exclusive control triggers Watch mode, the presence glow, and the bottom `AgentControlPill`.
@MainActor
@Observable
public final class DevicePresenceController {
    /// Other clients using the device, oldest first (excluding this client).
    public private(set) var drivers: [DeviceDriver] = []
    /// The single agent (CLI or MCP client) currently holding exclusive control, or `nil` when free.
    public private(set) var controllingAgent: DeviceDriver?
    /// The Scenario running on the device, whoever started it: it alone acts until it ends.
    public private(set) var runningScenario: TrailScenarioRun?
    /// The Scenario that ended while this mirror was shown, until its notice goes.
    public private(set) var finishedScenario: TrailScenarioRun?
    /// True from asking a Scenario to stop until it ended.
    public private(set) var isStoppingScenario = false
    /// True while a human Take Over request is in flight.
    public private(set) var isTakingOver = false
    /// Incremented on accidental mirror touch/click/drag while watching an agent: drives the bottom
    /// pill's shake + Take Over highlight (and Trail Mobile's warning haptic).
    public private(set) var nudgeCount = 0

    private let deviceID: String
    private let service: any DevicePresenceServicing
    /// Each client's symbol, brand color and shape, shared with the remote touches.
    public let appearances: DriverAppearanceRegistry
    /// The client whose touch came last, from the remote touches.
    @ObservationIgnored private let lastToucher: @MainActor () -> TrailClientAuthor?
    /// Told the instance ids of active remote drivers each time they change (none once following
    /// ends or after Take Over): the remote touches keep a client's cursor standing by only while present.
    @ObservationIgnored private let driversChanged: @MainActor (Set<String>) -> Void
    @ObservationIgnored private var hapticTask: Task<Void, Never>?
    /// The followers this controller runs itself (`setFollowing`), and each one that ran last: the
    /// next waits for it, so what an ended follower clears is never what its successor read.
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var lastFollower: Task<Void, Never>?
    @ObservationIgnored private var restrictionFollowing: Task<Void, Never>?
    @ObservationIgnored private var restrictionTouches: ObjectIdentifier?

    public init(
        deviceID: String,
        service: any DevicePresenceServicing,
        appearances: DriverAppearanceRegistry,
        lastToucher: @escaping @MainActor () -> TrailClientAuthor?,
        driversChanged: @escaping @MainActor (Set<String>) -> Void = { _ in }
    ) {
        self.driversChanged = driversChanged
        self.deviceID = deviceID
        self.service = service
        self.appearances = appearances
        self.lastToucher = lastToucher
    }

    /// True while an external agent (CLI or MCP) holds exclusive control of this device.
    public var isControlledByAgent: Bool {
        controllingAgent != nil
    }

    /// The mirror is watched, not touched: an agent or a Scenario acts on the device.
    public var isLocked: Bool {
        isControlledByAgent || runningScenario != nil
    }

    /// The driver whose color the ring shows: the single controlling agent (nil when free).
    public var lead: DeviceDriver? {
        controllingAgent
    }

    /// Controlling agent first (at most one in exclusive control mode).
    public var leadFirstDrivers: [DeviceDriver] {
        guard let controllingAgent else { return [] }
        return [controllingAgent]
    }

    /// The presence glow's color: the controlling agent's fixed semantic brand color, or `nil` when free.
    public var ringColor: MirrorPlatformColor? {
        guard let controllingAgent else {
            return runningScenario == nil ? nil : .canvasAccent
        }
        return appearances.appearance(for: controllingAgent.client.instanceID)?.color
            ?? DriverAppearance.brand(for: controllingAgent.client).color
    }

    /// Follows the device's drivers, control state and Scenario until the calling task is cancelled.
    public func follow() async {
        async let scenario: Void = followScenario()
        await followDrivers()
        await scenario
    }

    /// Follows, or stops following, for a client whose view lifetime does not say whether the mirror
    /// is on screen (`DeviceCanvasModel.followsPresenceItself`). Saying the same again does nothing.
    public func setFollowing(_ follows: Bool) {
        guard follows != (following != nil) else { return }
        guard follows else {
            following?.cancel()
            following = nil
            return
        }
        let previous = lastFollower
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await follow()
        }
        following = task
        lastFollower = task
    }

    /// `followTouchRestriction` for the same client, for as long as it names these touches; nil stops.
    public func setFollowingTouchRestriction(version: String?, touches: MirrorRemoteTouches?) {
        let identifier = touches.map(ObjectIdentifier.init)
        guard identifier != restrictionTouches else { return }
        restrictionTouches = identifier
        restrictionFollowing?.cancel()
        restrictionFollowing = touches.map { touches in
            Task { await followTouchRestriction(version: version, touches: touches) }
        }
    }

    private func followScenario() async {
        defer {
            runningScenario = nil
            finishedScenario = nil
            isStoppingScenario = false
        }
        let stream = await service.observeScenarioRun(deviceID: deviceID)
        do {
            for try await observed in stream {
                guard case let .value(result) = observed else { continue }
                apply(result.run)
            }
        } catch {
            AppUILog.presence.debug("Scenario observation ended \(error: error)")
        }
    }

    private func apply(_ run: TrailScenarioRun) {
        if run.isFinished {
            // The topic opens with the device's last Run: only one seen running is news.
            if runningScenario?.id == run.id { finishedScenario = run }
            runningScenario = nil
            isStoppingScenario = false
        } else {
            if runningScenario?.id != run.id { isStoppingScenario = false }
            finishedScenario = nil
            runningScenario = run
        }
    }

    public func dismissFinishedScenario() {
        finishedScenario = nil
    }

    /// Ends the Scenario and gives the device back; the topic tells when it did.
    public func stopScenario() {
        guard runningScenario != nil, !isStoppingScenario else { return }
        isStoppingScenario = true
        let (service, deviceID) = (service, deviceID)
        Task { @MainActor [weak self] in
            do {
                try await service.cancelScenarioRun(deviceID: deviceID)
            } catch {
                AppUILog.presence.error("Scenario not stopped \(error: error)")
                self?.isStoppingScenario = false
            }
        }
    }

    private func followDrivers() async {
        defer {
            drivers = []
            controllingAgent = nil
            driversChanged([])
        }
        let own = service.presenceInstanceID
        let stream = await service.observeDeviceDrivers(deviceID: deviceID)
        do {
            for try await observed in stream {
                guard case let .value(value) = observed else { continue }
                apply(value, ownInstanceID: own)
            }
        } catch {
            // The stream reconnects by itself; an end is a cancelled task or a gone daemon.
            AppUILog.presence.debug("Device presence observation ended \(error: error)")
        }
    }

    /// Immediately clears the controlling agent's reservation (human Take Over) and restores human
    /// controls without locking the device.
    public func takeOver() {
        guard controllingAgent != nil, !isTakingOver else { return }
        isTakingOver = true
        let service = self.service
        let deviceID = self.deviceID
        Task { @MainActor [weak self] in
            defer { self?.isTakingOver = false }
            do {
                _ = try await service.releaseDeviceControl(deviceID: deviceID)
                guard let self else { return }
                self.controllingAgent = nil
                self.driversChanged([])
            } catch {
                AppUILog.presence.debug("Device control take over failed \(error: error)")
            }
        }
    }

    /// Called immediately on press (`mouseDown` / touch down) when the person accidentally clicks,
    /// taps, or drags the mirror while an agent or a Scenario holds it.
    public func notifyBlockedInput(watchingOtherTrail: Bool = false) {
        guard isLocked || watchingOtherTrail else { return }
        nudgeCount += 1
        playBlockedInputHaptic()
    }

    /// A device restriction uses the same pulse without nudging the agent control pill.
    public func playBlockedInputHaptic() {
        hapticTask?.cancel()
        hapticTask = PlatformHaptics.playBlockedControlNudge()
    }

    public private(set) var touchToast: CanvasToast?
    public private(set) var touchWarningCount = 0

    /// Only legacy simulators need the reader topic outside the accessibility inspector.
    public func followTouchRestriction(version: String?, touches: MirrorRemoteTouches) async {
        guard let major = version?.split(separator: ".").first.flatMap({ Int($0) }), major < 27 else { return }
        do {
            for try await event in await service.observeMirrorReader(deviceID: deviceID) {
                guard !Task.isCancelled else { return }
                if case let .value(enabled?) = event {
                    touches.isSuppressed = enabled
                    if !enabled { touchToast = nil }
                }
            }
        } catch {
            AppUILog.presence.debug("Mirror reader observation ended error=\(error: error)")
        }
    }

    public func notifyBlockedTouch(_ block: MirrorTouchBlock) {
        switch block {
        case .controlled: notifyBlockedInput()
        case .watchingOtherTrail: notifyBlockedInput(watchingOtherTrail: true)
        case .voiceOver:
            playBlockedInputHaptic()
            touchWarningCount += 1
            touchToast = CanvasToast(
                id: "voiceover-touch", leading: .symbol("trail.stop-using"),
                title: "error.ios_simulator_voiceover_touch_unsupported",
                closable: false, dismiss: { [weak self] in self?.touchToast = nil }
            )
        }
    }

    /// The daemon can see a switch change before the mirror's observation arrives.
    public func handleTouchRejection(_ error: any Error) -> Bool {
        guard let failure = error as? TrailClientError,
              failure.details.contains(where: { $0.key == "reason" && $0.value == "ios_simulator_voiceover_touch_unsupported" })
        else { return false }
        notifyBlockedTouch(.voiceOver)
        return true
    }

    private func apply(_ value: DeviceDrivers, ownInstanceID: String) {
        let others = value.excluding(instanceID: ownInstanceID)
        for driver in others {
            appearances.register(driver.client)
        }
        let agent: DeviceDriver? = if let controller = value.controller,
                                      Self.isAgentKind(controller.client.kind)
        {
            controller
        } else {
            nil
        }
        if let agent {
            appearances.register(agent.client)
        }
        drivers = others
        controllingAgent = agent
        if let agent {
            driversChanged([agent.client.instanceID])
        } else {
            driversChanged([])
        }
    }

    private static func isAgentKind(_ kind: TrailClientKind) -> Bool {
        switch kind {
        case .cli, .mcp: true
        case .desktop, .remote, .test, .unknown, .daemon: false
        }
    }
}
