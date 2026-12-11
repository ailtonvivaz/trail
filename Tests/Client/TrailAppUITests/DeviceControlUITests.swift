import CoreGraphics
import Foundation
import Testing
import TrailClient
import TrailMirror
@testable import TrailAppUI

@Suite("Responsive bottom bar layout fit")
struct DeviceControlLayoutFitTests {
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
        #expect(DeviceControlsFit.resolve(
            availableWidth: 600,
            primaryButtonsCount: 2,
            hasFoldPoses: true,
            hasTrailingCapture: true,
            isRecording: false,
            buttonPitch: 40,
            pillPadding: 12,
            spacing: 8
        ) == DeviceControlsFit(foldPoses: .all, showsCapture: true))

        // Compact [Closed, Open, ...] + Capture.
        #expect(DeviceControlsFit.resolve(
            availableWidth: 340,
            primaryButtonsCount: 2,
            hasFoldPoses: true,
            hasTrailingCapture: true,
            isRecording: false,
            buttonPitch: 40,
            pillPadding: 12,
            spacing: 8
        ) == DeviceControlsFit(foldPoses: .compact, showsCapture: true))

        // Single pose icon menu + Capture.
        #expect(DeviceControlsFit.resolve(
            availableWidth: 260,
            primaryButtonsCount: 2,
            hasFoldPoses: true,
            hasTrailingCapture: true,
            isRecording: false,
            buttonPitch: 40,
            pillPadding: 12,
            spacing: 8
        ) == DeviceControlsFit(foldPoses: .menu, showsCapture: true))

        // Very narrow drops Capture when not recording, keeps Capture when recording.
        #expect(DeviceControlsFit.resolve(
            availableWidth: 180,
            primaryButtonsCount: 2,
            hasFoldPoses: true,
            hasTrailingCapture: true,
            isRecording: false,
            buttonPitch: 40,
            pillPadding: 12,
            spacing: 8
        ) == DeviceControlsFit(foldPoses: .menu, showsCapture: false))

        #expect(DeviceControlsFit.resolve(
            availableWidth: 180,
            primaryButtonsCount: 2,
            hasFoldPoses: true,
            hasTrailingCapture: true,
            isRecording: true,
            buttonPitch: 40,
            pillPadding: 12,
            spacing: 8
        ) == DeviceControlsFit(foldPoses: .menu, showsCapture: true))
    }
}

@Suite("DevicePresenceController Watch mode")
@MainActor
struct DevicePresenceControllerTests {
    @Test("Only agents trigger Watch mode and ring color; peer Desktop/Remote never do; Take Over clears immediately")
    func watchModeAndTakeOver() async throws {
        let stream = AsyncStream.makeStream(of: TrailObserved<DeviceDrivers>.self)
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

    private func waitUntil(condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 100 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Timed out waiting for DevicePresenceController state change.")
    }
}

private actor FakePresenceService: DevicePresenceServicing {
    nonisolated let presenceInstanceID = "desktop-self"
    private let stream: AsyncStream<TrailObserved<DeviceDrivers>>
    private(set) var releasedDevices: [String] = []

    init(stream: AsyncStream<TrailObserved<DeviceDrivers>>) {
        self.stream = stream
    }

    func observeDeviceDrivers(deviceID: String) async -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> {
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
