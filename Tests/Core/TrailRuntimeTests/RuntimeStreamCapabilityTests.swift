import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime Stream capability")
struct RuntimeStreamCapabilityTests {
    @Test("Stream models reject invalid epoch, sequence, and payload bounds")
    func modelBounds() throws {
        #expect(throws: TrailError.self) {
            _ = try ScreenStreamEpoch(rawValue: 0)
        }
        let geometry = try Self.geometry()
        let epoch = try ScreenStreamEpoch(rawValue: 1)
        #expect(throws: TrailError.self) {
            _ = try EncodedScreenChunk(
                kind: .keyframe,
                codec: .h264,
                format: .avcc,
                epoch: epoch,
                sequence: 0,
                capturedAtMonotonicNanoseconds: 1,
                geometry: geometry,
                payload: Data([1])
            )
        }
        #expect(throws: TrailError.self) {
            _ = try EncodedScreenChunk(
                kind: .keyframe,
                codec: .h264,
                format: .avcc,
                epoch: epoch,
                sequence: 1,
                capturedAtMonotonicNanoseconds: 1,
                geometry: geometry,
                payload: Data()
            )
        }
    }

    @Test("Explicit stream close cancels the platform subscription once")
    func explicitClose() async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("explicit-close")
        )
        try await closingOnExit({ await handle.close() }) {
            let stream = try await handle.access.openScreenStream()

            try await closingOnExit({ await stream.close() }) {
                #expect(subscription.cancelCount == 0)
                await stream.close()
                await stream.close()
                #expect(subscription.cancelCount == 1)

                await handle.close()
                #expect(subscription.cancelCount == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("Releasing the owning lease cancels an open stream")
    func leaseReleaseCancels() async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("lease-release")
        )
        try await closingOnExit({ await handle.close() }) {
            let stream = try await handle.access.openScreenStream()

            try await closingOnExit({ await stream.close() }) {
                await handle.close()
                #expect(subscription.cancelCount == 1)
                let idle = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(idle.refcount == 0)
                #expect(idle.owners.isEmpty)

                await stream.close()
                #expect(subscription.cancelCount == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("Cancellation after provider return cancels before operation registration exactly once")
    func cancellationBetweenProviderReturnAndRegistration() async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("pre-registration-cancel")
        )
        try await closingOnExit({ await handle.close() }) {
            let provider = await fixture.adapter.barrier(for: .stream)
            await provider.close()
            let opening = Task {
                try await handle.access.openScreenStream()
            }
            await provider.waitForArrivals(1)

            opening.cancel()
            await provider.open()

            do {
                _ = try await opening.value
                Issue.record("A cancelled open must not register a long stream operation.")
            } catch let error as TrailError {
                #expect(error.code == .cancelled)
            }
            #expect(subscription.cancelCount == 1)
            let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(preserved.state == .ready)
            #expect(preserved.refcount == 1)
            #expect(preserved.owners.count == 1)

            await handle.close()
            #expect(subscription.cancelCount == 1)
        }
        await Self.shutdown(fixture)
    }

    @Test("A visual sample wait is deadline bounded and leaves no child operation orphaned")
    func visualSampleDeadlineCancelsAndAwaitsChild() async throws {
        let clock = FakeRuntimeClock()
        let visual = BlockingVisualSubscription(
            immediate: try Self.visualSample(fill: 0, sequence: 1)
        )
        let fixture = try Self.makeFixture(
            subscription: nil,
            visualSubscription: visual,
            clock: clock
        )
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("visual-deadline")
        )
        try await closingOnExit({ await handle.close() }) {
            let request = try SynchronizationWaitRequest(
                policy: InputCompletionPolicy(
                    mode: .change,
                    signal: .visual,
                    timeoutMilliseconds: 50,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 20
                )
            )
            let waiting = Task {
                try await handle.access.waitForSynchronization(request)
            }
            await visual.waitForLatestCalls(2)
            await clock.waitForPendingSleeps(1)

            clock.advance(to: 50_000_000)
            let result = try await waiting.value

            #expect(result.signal == .visual)
            #expect(result.terminal == .timedOut)
            #expect(result.observationCount == 0)
            #expect(visual.latestCancellationCount == 1)
            #expect(visual.subscriptionCancelCount == 1)
            #expect(visual.hasPendingLatest == false)
            #expect(clock.pendingSleeps == 0)

            await handle.close()
        }
        await Self.shutdown(fixture)
    }

    @Test("An immediately available visual sample wins a deadline tie")
    func immediateVisualSampleWinsDeadlineTie() async throws {
        let sample = try Self.visualSample(fill: 7, sequence: 1)
        let visual = BlockingVisualSubscription(immediate: sample)
        let clock = ImmediateDeadlineClock(now: 10)

        let received = try await SessionSlot.latestVisualSample(
            from: visual,
            deadline: 10,
            clock: clock
        )

        #expect(received == sample)
        #expect(visual.latestCancellationCount == 0)
        #expect(visual.hasPendingLatest == false)
    }

    @Test("Retiring a generation cancels every open stream before connection teardown")
    func retirementCancels() async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("retirement")
        )
        try await closingOnExit({ await handle.close() }) {
            let stream = try await handle.access.openScreenStream()

            try await closingOnExit({ await stream.close() }) {
                await fixture.runtime.invalidateSession(
                    deviceID: fixture.device.deviceID,
                    reason: TrailError(code: .deviceChanged, message: "Injected boot change.")
                )
                #expect(subscription.cancelCount == 1)

                await stream.close()
                await handle.close()
            }
        }
        await Self.shutdown(fixture)
    }

    @Test(
        "A terminal producer failure retires the generation before reacquire",
        arguments: [TrailErrorCode.deviceChanged, .hostTransportUnavailable]
    )
    func terminalProducerFailureRetires(code: TrailErrorCode) async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("terminal-\(code.rawValue)")
        )
        try await closingOnExit({ await handle.close() }) {
            let retiredGeneration = handle.access.generation
            let stream = try await handle.access.openScreenStream()
            try await closingOnExit({ await stream.close() }) {
                let shutdown = await fixture.adapter.barrier(for: .shutdown)
                await shutdown.close()

                subscription.fail(.producerFailure(
                    TrailError(code: code, message: "Injected terminal producer failure.")
                ))
                do {
                    _ = try await stream.next()
                    Issue.record("A terminal producer failure should be surfaced.")
                } catch let terminal as ScreenStreamTerminal {
                    #expect(terminal.disposition == .producerFailure)
                    #expect(terminal.error.code == code)
                }

                await shutdown.waitForArrivals(1)
                let retiring = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(retiring.generation == retiredGeneration)
                #expect(retiring.state == .retiring)
                #expect(retiring.refcount == 0)
                #expect(retiring.owners.isEmpty)
                #expect(retiring.lastFailure == code)
                #expect(subscription.cancelCount == 1)

                await shutdown.open()
                let replacement = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try Self.owner("replacement-\(code.rawValue)")
                )
                try await closingOnExit({ await replacement.close() }) {
                    #expect(replacement.access.generation == retiredGeneration + 1)

                    await stream.close()
                    await handle.close()
                    await replacement.close()
                }
                #expect(subscription.cancelCount == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("A subscriber terminal releases only its operation and preserves the generation")
    func subscriberTerminalPreservesGeneration() async throws {
        let subscription = TestScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("cancelled-terminal")
        )
        try await closingOnExit({ await handle.close() }) {
            let stream = try await handle.access.openScreenStream()

            try await closingOnExit({ await stream.close() }) {
                subscription.fail(.subscriberFailure(
                    TrailError(code: .cancelled, message: "Injected consumer cancellation.")
                ))
                do {
                    _ = try await stream.next()
                    Issue.record("A cancelled subscription should surface cancellation.")
                } catch let terminal as ScreenStreamTerminal {
                    #expect(terminal.disposition == .subscriberFailure)
                    #expect(terminal.error.code == .cancelled)
                }

                let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
                #expect(preserved.state == .ready)
                #expect(preserved.generation == handle.access.generation)
                #expect(preserved.refcount == 1)
                #expect(preserved.lastFailure == nil)
                #expect(subscription.cancelCount == 1)

                let peer = try await fixture.runtime.openSession(
                    deviceID: fixture.device.deviceID,
                    owner: try Self.owner("after-subscriber-terminal")
                )
                try await closingOnExit({ await peer.close() }) {
                    #expect(peer.access.generation == handle.access.generation)

                    await stream.close()
                    await peer.close()
                }
                await handle.close()
                #expect(subscription.cancelCount == 1)
            }
        }
        await Self.shutdown(fixture)
    }

    @Test("Missing Stream refinement fails typed without retiring the Session")
    func missingCapability() async throws {
        let fixture = try Self.makeFixture(subscription: nil)
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("missing")
        )

        try await closingOnExit({ await handle.close() }) {
            do {
                _ = try await handle.access.openScreenStream()
                Issue.record("Opening a missing stream should fail.")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
            }
            let preserved = try #require((await fixture.runtime.sessionSnapshots()).first)
            #expect(preserved.state == .ready)
            #expect(preserved.lastFailure == nil)

            await handle.close()
        }
        await Self.shutdown(fixture)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture(
        subscription: (any PlatformScreenStreamSubscription)?,
        visualSubscription: (any PlatformVisualObservationSubscription)? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "stream-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Stream Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-stream",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try geometry()
        let screenshot = try PlatformScreenshot(
            png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                       0, 0, 0, 200, 0, 0, 1, 144]),
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: geometry,
                screenshot: screenshot,
                perceptionByApplicationID: [:],
                screenStreamSubscription: subscription,
                visualObservationSubscription: visualSubscription
            )
        )
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-stream",
                adapters: [adapter],
                clock: clock,
                idGenerator: FakeIDGenerator()
            )
        )
    }

    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "stream-\(suffix)",
            operation: "stream.test",
            correlationID: "stream-\(suffix)"
        )
    }

    private static func visualSample(fill: UInt8, sequence: UInt64) throws -> PlatformVisualSample {
        try PlatformVisualSample(
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: sequence,
            geometry: geometry(),
            luma: Data(repeating: fill, count: VisualObservationLimits.sampleByteCount)
        )
    }

    private static func shutdown(_ fixture: Fixture) async {
        let report = await fixture.runtime.shutdown()
        #expect(report.cleanupFailures.isEmpty)
        #expect((await fixture.runtime.sessionSnapshots()).isEmpty)
        #expect((await fixture.adapter.resourceLedger()).isEmpty)
    }
}

private final class BlockingVisualSubscription: PlatformVisualObservationSubscription, Sendable {
    private typealias Waiter = CheckedContinuation<PlatformVisualSample, Error>

    private struct State {
        let immediate: PlatformVisualSample
        var latestCalls = 0
        var latestCancellationCount = 0
        var subscriptionCancelCount = 0
        var waiter: Waiter?
        var callObservers: [(Int, CheckedContinuation<Void, Never>)] = []
    }

    private let state: Mutex<State>

    init(immediate: PlatformVisualSample) {
        state = Mutex(State(immediate: immediate))
    }

    var latestCancellationCount: Int { state.withLock { $0.latestCancellationCount } }
    var subscriptionCancelCount: Int { state.withLock { $0.subscriptionCancelCount } }
    var hasPendingLatest: Bool { state.withLock { $0.waiter != nil } }

    func latest() async throws -> PlatformVisualSample {
        let call = state.withLock { state -> (Int, PlatformVisualSample, [CheckedContinuation<Void, Never>]) in
            state.latestCalls += 1
            let observers = state.callObservers
                .filter { $0.0 <= state.latestCalls }
                .map(\.1)
            state.callObservers.removeAll { $0.0 <= state.latestCalls }
            return (state.latestCalls, state.immediate, observers)
        }
        for observer in call.2 { observer.resume() }
        if call.0 == 1 { return call.1 }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { state -> Bool in
                    guard !Task.isCancelled else { return true }
                    precondition(state.waiter == nil)
                    state.waiter = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = self.state.withLock { state -> Waiter? in
                state.latestCancellationCount += 1
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func cancel() {
        let waiter = state.withLock { state -> Waiter? in
            state.subscriptionCancelCount += 1
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(throwing: CancellationError())
    }

    func waitForLatestCalls(_ count: Int) async {
        guard state.withLock({ $0.latestCalls }) < count else { return }
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Bool in
                guard state.latestCalls < count else { return true }
                state.callObservers.append((count, continuation))
                return false
            }
            if immediate { continuation.resume() }
        }
    }
}

private final class ImmediateDeadlineClock: RuntimeClock, Sendable {
    private let instant: Mutex<UInt64>

    init(now: UInt64) {
        instant = Mutex(now)
    }

    func now() -> UInt64 { instant.withLock { $0 } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        instant.withLock { $0 = max($0, deadline) }
    }
}

private final class TestScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    private typealias Waiter = CheckedContinuation<
        Result<ScreenStreamEvent?, ScreenStreamTerminal>, Never
    >

    private struct State {
        var cancelled = false
        var cancelCount = 0
        var keyframeRequests = 0
        var terminal: ScreenStreamTerminal?
        var waiters: [Waiter] = []
    }

    private let state = Mutex(State())

    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        let result: Result<ScreenStreamEvent?, ScreenStreamTerminal> = await withCheckedContinuation {
            continuation in
            let immediate = state.withLock {
                state -> Result<ScreenStreamEvent?, ScreenStreamTerminal>? in
                if let terminal = state.terminal {
                    return .failure(terminal)
                }
                guard !state.cancelled else { return .success(nil) }
                state.waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
        return try result.get()
    }

    func requestKeyframe() {
        state.withLock { $0.keyframeRequests += 1 }
    }

    func cancel() {
        let waiters = state.withLock { state -> [Waiter] in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            state.cancelCount += 1
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume(returning: .success(nil))
        }
    }

    func fail(_ terminal: ScreenStreamTerminal) {
        let waiters = state.withLock { state -> [Waiter] in
            guard !state.cancelled, state.terminal == nil else { return [] }
            state.terminal = terminal
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume(returning: .failure(terminal))
        }
    }
}
