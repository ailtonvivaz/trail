import CoreGraphics
import Foundation
import Testing
import TrailClient
import TrailMirror
@testable import TrailAppUI

@Suite("Rotate icon")
struct RotateIconTests {
    @Test("The camera dot shows the current top edge, including on first display", arguments: [
        (0, false, 0.0),
        (1, true, 90.0),
        (2, false, 180.0),
        (3, true, 270.0),
    ])
    func initialHold(turns: Int, wide: Bool, expected: Double) {
        let icon = RotateIcon(heldTurns: turns, physicalOrientation: nil, screenShowsWide: wide)
        #expect(icon.angle() == expected)
    }

    @Test("The lit inner panel starts wide and turns with the fold", arguments: [
        ("portrait", true, 90.0),
        ("landscapeRight", false, 180.0),
        ("portraitUpsideDown", true, 270.0),
        ("landscapeLeft", false, 0.0),
    ])
    func innerPanel(orientation: String, wide: Bool, expected: Double) {
        let icon = RotateIcon(heldTurns: nil, physicalOrientation: orientation, screenShowsWide: wide)
        #expect(icon.angle() == expected)
    }

    @Test("The on-screen hold takes precedence over a stale reading")
    func shownHold() {
        let icon = RotateIcon(heldTurns: 3, physicalOrientation: "landscapeRight", screenShowsWide: true)
        #expect(icon.angle() == 270)
    }

    @Test("Before a hold is known only the panel shape is shown", arguments: [(false, 0.0), (true, 90.0)])
    func unknownHold(wide: Bool, expected: Double) {
        let icon = RotateIcon(heldTurns: nil, physicalOrientation: nil, screenShowsWide: wide)
        #expect(icon.angle() == expected)
        #expect(!icon.known)
    }

    @Test("An observed turn follows the short arc even across portrait or after several revolutions", arguments: [
        (0.0, 3, -90.0),
        (270.0, 0, 360.0),
        (180.0, 0, 360.0),
        (-450.0, 0, -360.0),
        (720.0, 2, 900.0),
    ])
    func observedTurn(previous: Double, turns: Int, expected: Double) {
        let icon = RotateIcon(heldTurns: turns, physicalOrientation: nil, screenShowsWide: !turns.isMultiple(of: 2))
        #expect(icon.angle(after: previous) == expected)
    }
}

@Suite("Responsive bottom bar layout fit")
struct DeviceControlLayoutFitTests {
    @Test("A target without system navigation reserves only the width of its capture buttons")
    func captureOnlyBar() {
        let width = DeviceControlsFit.iconPillWidth(slots: 2)
        for android in [true, false] {
            func fit(system: Bool, recording: Bool = false) -> DeviceControlsFit {
                DeviceControlsFit.resolve(
                    inputs: .init(
                        agentWidths: nil, allowsCapture: true, recording: recording,
                        isAndroid: android, showsSystemControls: system, canRotate: false,
                        hasRotationLock: false, foldable: false, foldSlots: 0
                    ),
                    availableWidth: width
                )
            }
            #expect(fit(system: false).showsNormalCapture)
            #expect(!fit(system: true).showsNormalCapture)
            #expect(fit(system: false, recording: true).showsNormalCapture)
        }
    }

    @Test("AgentBarFit prioritizes Capture, degrades full -> compact -> truncated -> icon, and never drops Capture while recording")
    func agentBarFitTiers() {
        // Wide enough for full sentence + Capture.
        #expect(AgentBarFit.resolve(
            availableWidth: 420,
            fullWidth: 280,
            compactWidth: 210,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: false
        ) == .fullWithCapture)

        // Drops "is using" verb before Capture.
        #expect(AgentBarFit.resolve(
            availableWidth: 320,
            fullWidth: 280,
            compactWidth: 210,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: false
        ) == .compactWithCapture)

        // Truncates long name when room >= iconWidth + 85 (197).
        #expect(AgentBarFit.resolve(
            availableWidth: 295,
            fullWidth: 340,
            compactWidth: 260,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: false
        ) == .truncatedWithCapture)

        // Collapses to icon + Take Over while keeping Capture.
        #expect(AgentBarFit.resolve(
            availableWidth: 220,
            fullWidth: 340,
            compactWidth: 260,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: false
        ) == .iconWithCapture)

        // Drops Capture only as last resort when not recording.
        #expect(AgentBarFit.resolve(
            availableWidth: 180,
            fullWidth: 340,
            compactWidth: 260,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: false
        ) == .iconOnly)

        // Never drops Capture while recording even at narrow width.
        #expect(AgentBarFit.resolve(
            availableWidth: 180,
            fullWidth: 340,
            compactWidth: 260,
            iconWidth: 112,
            captureWidth: 84,
            allowsCapture: true,
            mustKeepCapture: true
        ) == .iconWithCapture)
    }

    @Test("DeviceControlsFit morphs fold poses all -> compact -> menu before dropping Capture, never while recording")
    func foldPoseBarFitTiers() {
        // Five fold slots on iOS with rotate: all = 300, compact = 232, menu = 164; Capture adds 80 (116 + 8 recording).
        func fit(_ width: CGFloat, recording: Bool = false) -> DeviceControlsFit {
            DeviceControlsFit.resolve(
                inputs: .init(
                    agentWidths: nil,
                    allowsCapture: true,
                    recording: recording,
                    isAndroid: false,
                    canRotate: true,
                    hasRotationLock: false,
                    foldable: true,
                    foldSlots: 5
                ),
                availableWidth: width
            )
        }

        #expect(fit(400).fold == .all)
        #expect(fit(400).showsNormalCapture)

        // Compact poses + Capture.
        #expect(fit(330).fold == .compact)
        #expect(fit(330).showsNormalCapture)

        // Pose menu + Capture.
        #expect(fit(250).fold == .menu)
        #expect(fit(250).showsNormalCapture)

        // Capture goes before the poses collapse further.
        #expect(fit(240).fold == .compact)
        #expect(!fit(240).showsNormalCapture)
        #expect(fit(200).fold == .menu)
        #expect(!fit(200).showsNormalCapture)

        // Recording keeps Capture at any width.
        #expect(fit(200, recording: true).fold == .menu)
        #expect(fit(200, recording: true).showsNormalCapture)
    }

    @Test("The same ladder serves every size: bigger buttons only need more width, never another rule")
    func sameLadderForLargerButtons() {
        // Touch-sized buttons (44 pt): all = 520 with Capture, compact = 424, menu = 328.
        func fit(_ width: CGFloat) -> DeviceControlsFit {
            DeviceControlsFit.resolve(
                inputs: .init(
                    agentWidths: nil,
                    allowsCapture: true,
                    recording: false,
                    isAndroid: false,
                    canRotate: true,
                    hasRotationLock: false,
                    foldable: true,
                    foldSlots: 5,
                    buttonSide: 44,
                    buttonSpacing: 4
                ),
                availableWidth: width
            )
        }

        #expect(fit(530).fold == .all)
        #expect(fit(530).showsNormalCapture)
        #expect(fit(450).fold == .compact)
        #expect(fit(450).showsNormalCapture)
        #expect(fit(340).fold == .menu)
        #expect(fit(340).showsNormalCapture)
    }
}

@Suite("DevicePresenceController Watch mode")
@MainActor
struct DevicePresenceControllerTests {
    @Test("Only agents trigger Watch mode and ring color; peer Desktop/Remote never do; Take Over clears immediately")
    func watchModeAndTakeOver() async throws {
        let stream = AsyncStream.makeStream(of: AppObserved<DeviceDrivers>.self)
        let service = FakePresenceService(stream: stream.stream)
        let appearances = DriverAppearanceRegistry()
        var reportedDrivers: [Set<String>] = []
        let controller = DevicePresenceController(
            deviceID: "ios-simulator:SIM-1",
            service: service,
            appearances: appearances,
            lastToucher: { nil },
            driversChanged: { reportedDrivers.append($0) }
        )

        let followTask = Task { await controller.follow() }
        defer { followTask.cancel() }

        // Peer Remote client: never enters Watch mode, no ring color.
        let remoteDriver = DeviceDriver(
            client: TrailClientAuthor(kind: .remote, instanceID: "remote-1", name: "iPhone"),
            active: true,
            sinceMonotonicNanoseconds: 1
        )
        stream.continuation.yield(.value(DeviceDrivers(
            deviceID: "ios-simulator:SIM-1",
            drivers: [remoteDriver],
            controller: nil
        )))
        try await waitUntil { controller.drivers == [remoteDriver] }
        #expect(!controller.isControlledByAgent)
        #expect(controller.ringColor == nil)

        // Agent Claude Code acquires control: enters Watch mode with fixed orange brand color.
        let claude = DeviceDriver(
            client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-claude", name: "Claude Code"),
            active: true,
            sinceMonotonicNanoseconds: 2
        )
        stream.continuation.yield(.value(DeviceDrivers(
            deviceID: "ios-simulator:SIM-1",
            drivers: [remoteDriver, claude],
            controller: claude
        )))
        try await waitUntil { controller.controllingAgent == claude }
        #expect(controller.isControlledByAgent)
        #expect(controller.ringColor == .systemOrange)

        // Accidental mirror press bumps nudgeCount.
        #expect(controller.nudgeCount == 0)
        controller.notifyBlockedInput()
        #expect(controller.nudgeCount == 1)

        // Human clicks Take Over: calls releaseDeviceControl and exits Watch mode immediately.
        controller.takeOver()
        try await waitUntil { !controller.isControlledByAgent }
        #expect(await service.releasedDevices == ["ios-simulator:SIM-1"])
        #expect(controller.ringColor == nil)
        #expect(reportedDrivers.last == [])

        stream.continuation.finish()
        await followTask.value
    }

    @Test("Following told by visibility outlives the task that asked and stops only when told")
    func followingByVisibility() async throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/127
        let service = SnapshotPresenceService(controller: Self.agent)
        let controller = makeController(service)

        let view = Task { controller.setFollowing(true) }
        view.cancel()
        await view.value
        try await waitUntil { controller.controllingAgent == Self.agent }
        controller.setFollowing(true)
        #expect(await service.subscriptions == 1)

        controller.setFollowing(false)
        try await waitUntil { controller.controllingAgent == nil }

        controller.setFollowing(true)
        try await waitUntil { controller.controllingAgent == Self.agent }
        #expect(await service.subscriptions == 2)
        controller.setFollowing(false)
    }

    @Test("A follower that ends late never clears what the next one read")
    func lateEndOfFollower() async throws {
        let service = SnapshotPresenceService(controller: Self.agent, holdsFirstSubscription: true)
        let controller = makeController(service)

        controller.setFollowing(true)
        while await service.subscriptions == 0 { await Task.yield() }
        controller.setFollowing(false)
        controller.setFollowing(true)
        // Room for a successor that did not wait to read before the first one ends.
        try await Task.sleep(for: .milliseconds(20))
        await service.releaseFirstSubscription()
        try await Task.sleep(for: .milliseconds(20))

        try await waitUntil { controller.controllingAgent == Self.agent }
        controller.setFollowing(false)
    }

    private static let agent = DeviceDriver(
        client: TrailClientAuthor(kind: .cli, instanceID: "cli-1", name: "Claude Code"),
        active: true,
        sinceMonotonicNanoseconds: 1
    )

    private func makeController(_ service: any DevicePresenceServicing) -> DevicePresenceController {
        DevicePresenceController(
            deviceID: "ios-simulator:SIM-1",
            service: service,
            appearances: DriverAppearanceRegistry(),
            lastToucher: { nil }
        )
    }

    private func waitUntil(condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for DevicePresenceController state change.")
    }
}

/// Answers each subscription with the current controller at once, as the daemon's topic does.
private actor SnapshotPresenceService: DevicePresenceServicing {
    nonisolated let presenceInstanceID = "mobile-self"
    private let controller: DeviceDriver
    private var holdsFirstSubscription: Bool
    private var held: CheckedContinuation<Void, Never>?
    private(set) var subscriptions = 0

    init(controller: DeviceDriver, holdsFirstSubscription: Bool = false) {
        self.controller = controller
        self.holdsFirstSubscription = holdsFirstSubscription
    }

    func releaseFirstSubscription() {
        holdsFirstSubscription = false
        held?.resume()
        held = nil
    }

    func observeDeviceDrivers(deviceID: String) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        subscriptions += 1
        if holdsFirstSubscription, subscriptions == 1 {
            await withCheckedContinuation { held = $0 }
        }
        let snapshot = DeviceDrivers(
            deviceID: deviceID,
            drivers: [controller],
            controller: controller
        )
        return AsyncThrowingStream { $0.yield(.value(snapshot)) }
    }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        DeviceControlReleaseReceipt(
            deviceID: deviceID,
            released: true,
            previousController: nil,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-release")
        )
    }
}

private actor FakePresenceService: DevicePresenceServicing {
    nonisolated let presenceInstanceID = "desktop-self"
    private let stream: AsyncStream<AppObserved<DeviceDrivers>>
    private(set) var releasedDevices: [String] = []

    init(stream: AsyncStream<AppObserved<DeviceDrivers>>) {
        self.stream = stream
    }

    func observeDeviceDrivers(deviceID: String) async -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        let source = stream
        return AsyncThrowingStream { continuation in
            let task = Task {
                for await value in source {
                    continuation.yield(value)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        releasedDevices.append(deviceID)
        return DeviceControlReleaseReceipt(
            deviceID: deviceID,
            released: true,
            previousController: nil,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-takeover")
        )
    }
}
