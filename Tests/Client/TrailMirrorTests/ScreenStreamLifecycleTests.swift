import Foundation
@preconcurrency import AVFoundation
import Testing
import TrailClient
@testable import TrailMirror

@Suite("Mirror stream lifecycle")
struct ScreenStreamLifecycleTests {
    @Test("Reconnect attempts never exhaust and backoff remains capped")
    func reconnectPolicyNeverExhausts() {
        #expect(ScreenStreamReconnectPolicy.nextAttempt(after: 3) == 4)
        #expect(ScreenStreamReconnectPolicy.nextAttempt(after: Int.max) == Int.max)
        #expect(
            ScreenStreamReconnectPolicy.delay(afterFailedAttempt: 64)
                == .milliseconds(2_000)
        )
    }

    @Test("Reconnect reducer exposes progress then recovers")
    func reconnectLifecycle() {
        var state = ScreenStreamPresentationState.ready(
            epoch: 1,
            geometry: MirrorStreamGeometry(width: 200, height: 400)
        )
        state = ScreenStreamLifecycleReducer.reduce(state, .reconnecting(attempt: 1))
        #expect(state == .reconnecting(attempt: 1))
        state = ScreenStreamLifecycleReducer.reduce(state, .configured(epoch: 2))
        #expect(state == .waitingForKeyframe)
        state = ScreenStreamLifecycleReducer.reduce(
            state,
            .ready(epoch: 2, geometry: MirrorStreamGeometry(width: 400, height: 200))
        )
        #expect(state == .ready(
            epoch: 2,
            geometry: MirrorStreamGeometry(width: 400, height: 200)
        ))
    }

    @Test("A new display target waiting for its keyframe keeps input open")
    func inputAcrossDisplayTargetChange() {
        #expect(ScreenStreamPresentationState.ready(
            epoch: 1,
            geometry: MirrorStreamGeometry(width: 200, height: 400)
        ).acceptsInput)
        #expect(ScreenStreamPresentationState.waitingForKeyframe.acceptsInput)
        #expect(!ScreenStreamPresentationState.connecting(attempt: 1).acceptsInput)
        #expect(!ScreenStreamPresentationState.reconnecting(attempt: 1).acceptsInput)
        #expect(!ScreenStreamPresentationState.closed.acceptsInput)
    }

    @MainActor
    @Test("Losing the stream acknowledgment recovers the daemon without repeating input")
    func lostCommandAcknowledgment() async {
        let host = CommandHost()
        let session = MirrorStreamSession(deviceID: "ios:first", host: host)
        await #expect(throws: CommandHost.lostReply) {
            try await session.sendCommand(.type("X"), over: host)
        }
        #expect(await host.events == [.stream(.type("X")), .ensureDaemon])
    }

    @MainActor
    @Test("A command issued before the stream opens uses the finite route once")
    func commandBeforeOpening() async throws {
        let host = CommandHost()
        let session = MirrorStreamSession(deviceID: "ios:first", host: host)
        try await session.sendCommand(.back)
        #expect(await host.events == [.ensureDaemon, .finite(.back)])
    }

    @MainActor
    @Test("Replacing the display layer requires a fresh matching synchronization point")
    func displayLayerReplacementRequiresSynchronization() {
        let bridge = VideoDisplayBridge()
        let probe = DisplaySynchronizationProbe()
        bridge.onSynchronizationRequired { generation in
            probe.record(generation)
        }
        let first = AVSampleBufferDisplayLayer()
        let replacement = AVSampleBufferDisplayLayer()

        bridge.attach(first)
        #expect(probe.generations == [1])
        #expect(bridge.isCurrentTarget(generation: 1))
        #expect(bridge.acceptConfiguration(for: 1, epoch: 1))

        bridge.attach(first)
        #expect(probe.generations == [1])

        bridge.attach(replacement)
        #expect(probe.generations == [1, 2])
        #expect(!bridge.isCurrentTarget(generation: 1))
        #expect(!bridge.acceptConfiguration(for: 1, epoch: 1))
        #expect(bridge.isCurrentTarget(generation: 2))
        #expect(bridge.acceptConfiguration(for: 2, epoch: 1))

        bridge.detach(first)
        #expect(bridge.isCurrentTarget(generation: 2))
        bridge.detach(replacement)
        #expect(!bridge.isCurrentTarget(generation: 2))
    }

    @MainActor
    @Test("A newer video view dismantled first hands the target back to the one still mounted")
    func dismantledReplacementFallsBackToTheMountedView() {
        let bridge = VideoDisplayBridge()
        let probe = DisplaySynchronizationProbe()
        bridge.onSynchronizationRequired { generation in
            probe.record(generation)
        }
        let mounted = AVSampleBufferDisplayLayer()
        let replacement = AVSampleBufferDisplayLayer()

        bridge.attach(mounted)
        bridge.attach(replacement)
        bridge.detach(replacement)
        // The view still on screen is the target again, with a fresh synchronization point.
        #expect(probe.generations == [1, 2, 3])
        #expect(bridge.isCurrentTarget(generation: 3))

        bridge.detach(mounted)
        #expect(!bridge.isCurrentTarget(generation: 3))
    }
}

private actor CommandHost: MirrorStreamHosting, MirrorCommandStream {
    enum Event: Equatable {
        case stream(ScreenStreamCommand)
        case ensureDaemon
        case finite(ScreenStreamCommand)
    }

    static let lostReply = TrailClientError(code: .daemonUnavailable, message: "Lost reply.", retryable: true)
    private(set) var events: [Event] = []

    func openScreenStream(deviceID _: String) async throws -> ScreenStream {
        throw Self.lostReply
    }

    func sendCommand(_ command: ScreenStreamCommand) async throws {
        events.append(.stream(command))
        throw Self.lostReply
    }

    func ensureDaemon() async throws {
        events.append(.ensureDaemon)
    }

    func performFinite(_ command: ScreenStreamCommand, deviceID _: String, after _: any Error) async throws {
        events.append(.finite(command))
    }
}

@MainActor
private final class DisplaySynchronizationProbe {
    private(set) var generations: [UInt64] = []

    func record(_ generation: UInt64) {
        generations.append(generation)
    }
}
