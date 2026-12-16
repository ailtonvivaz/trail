import Foundation
import Synchronization
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

// Every fixture runs on a FakeRuntimeClock: time moves only when a test advances it, to the exact
// instants the synchronization loop sleeps until. On the real clock a loaded test process woke
// late, so a settle read twice instead of three times and a 30 ms policy expired before dispatch.
@Suite("Runtime Synchronization capability", .timeLimit(.minutes(1)))
struct RuntimeSynchronizationCapabilityTests {
    @Test("Explicit wait reuses the synchronization engine")
    func explicitWait() async throws {
        let fixture = try Self.makeFixture()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("wait")
        )
        try await closingOnExit({ await handle.close() }) {
            let baseline = try await handle.access.capturePerceptionSnapshot(
                PerceptionRequest(applicationID: Self.applicationID)
            )
            let changed = try Self.observation(label: "Changed")
            await fixture.adapter.setPerceptionSequence(
                [fixture.baseline, changed],
                applicationID: Self.applicationID
            )
            let request = try SynchronizationWaitRequest(
                applicationID: Self.applicationID,
                policy: InputCompletionPolicy(
                    mode: .change,
                    timeoutMilliseconds: 100,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 20
                ),
                baseline: baseline.reference
            )

            let result = try await handle.access.waitForSynchronization(request)
            #expect(result.terminal == .changed)
            #expect(try #require(result.baseline).snapshotID == baseline.snapshotID)
            #expect(try #require(result.terminalSnapshot).semanticFingerprint != baseline.semanticFingerprint)

            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A mutation invalidates an older observation reference")
    func mutationInvalidatesReference() async throws {
        let fixture = try Self.makeFixture()
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("stale")
        )
        try await closingOnExit({ await handle.close() }) {
            let snapshot = try await handle.access.capturePerceptionSnapshot(
                PerceptionRequest(applicationID: Self.applicationID)
            )
            _ = try await handle.access.performInput(InputActionRequest(
                actionID: Self.actionID(9),
                action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5)))
            ))
            let wait = try SynchronizationWaitRequest(
                applicationID: Self.applicationID,
                policy: InputCompletionPolicy(
                    mode: .change,
                    timeoutMilliseconds: 100,
                    pollIntervalMilliseconds: 10,
                    quietWindowMilliseconds: 20
                ),
                baseline: snapshot.reference
            )

            do {
                _ = try await handle.access.waitForSynchronization(wait)
                Issue.record("A pre-mutation observation should be stale.")
            } catch let error as TrailError {
                #expect(error.code == .observationStale)
                #expect(error.retryable)
            }

            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Synchronized element action grounds, dispatches once, and settles in one Session")
    func synchronizedElementAction() async throws {
        let fixture = try Self.makeFixture()
        let changed = try Self.observation(label: "Done", offset: 24)
        await fixture.adapter.setPerceptionSequence(
            [fixture.baseline, changed, changed, changed],
            applicationID: Self.applicationID
        )
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 5_000,
            pollIntervalMilliseconds: 10,
            quietWindowMilliseconds: 20
        )
        let request = try InputActionRequest(
            actionID: Self.actionID(1),
            action: .element(.tap(
                application: try ApplicationTarget(identifier: Self.applicationID),
                query: ElementQuery(accessibilityIdentifier: "primary")
            )),
            completion: policy
        )

        let action = Task {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("settled")
            ) { access in
                try await access.performInput(request)
            }
        }
        // The first read changes; the next wakes on the poll, the last closes the quiet window.
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(10))
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(20))
        let receipt = try await action.value

        #expect(receipt.outcome == .performed)
        #expect(receipt.synchronization?.terminal == .settled)
        #expect(receipt.synchronization?.changed == true)
        #expect(receipt.synchronization?.observationCount == 3)
        #expect(receipt.resolution?.target?.accessibilityIdentifier == "primary")
        #expect(receipt.resolution?.target?.stableID == nil)
        let stages = await fixture.adapter.recordedEvents().map(\.stage)
        #expect(stages.filter { $0 == .input }.count == 1)
        let baselineIndex = try #require(stages.firstIndex(of: .perception))
        let inputIndex = try #require(stages.firstIndex(of: .input))
        #expect(baselineIndex < inputIndex)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("No semantic change returns timedOut without repeating the action")
    func noChangeDoesNotRetry() async throws {
        let fixture = try Self.makeFixture()
        await fixture.adapter.setPerceptionSequence(
            [fixture.baseline],
            applicationID: Self.applicationID
        )
        let request = try InputActionRequest(
            actionID: Self.actionID(2),
            action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5))),
            completion: InputCompletionPolicy(
                mode: .change,
                applicationID: Self.applicationID,
                timeoutMilliseconds: 30,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )

        let action = Task {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("timeout")
            ) { try await $0.performInput(request) }
        }
        // Two unchanged polls, then the 30 ms deadline.
        for wake: UInt64 in [10, 20, 30] {
            await fixture.clock.advance(toSleepUntil: Self.milliseconds(wake))
        }
        let receipt = try await action.value

        #expect(receipt.outcome == .performed)
        #expect(receipt.synchronization?.terminal == .timedOut)
        #expect(receipt.synchronization?.changed == false)
        #expect(receipt.synchronization?.observationCount == 3)
        // Reads completed after the action, so the screen it ended on is one a scroll can use; a
        // wait that failed before its first read holds only the screen from before the action.
        let ended = try #require(receipt.synchronization)
        #expect(ended.snapshotAfterSettling == ended.terminalSnapshot)
        let beforeAnyRead = SynchronizationResult(
            mode: .settled,
            terminal: .timedOut,
            changed: false,
            observationCount: 0,
            terminalSnapshot: ended.terminalSnapshot,
            timing: ended.timing
        )
        #expect(beforeAnyRead.snapshotAfterSettling == nil)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A generation retiring while a dispatched action settles still reports the action performed")
    func retirementDuringSettleKeepsTheReceipt() async throws {
        // A production Android app: the tap moved the app to its next screen, but the generation retired
        // during the settle and the CLI reported `session_stale` for an action that happened.
        let fixture = try Self.makeFixture()
        let changed = try Self.observation(label: "Next", offset: 24)
        await fixture.adapter.setPerceptionSequence(
            [fixture.baseline, changed, changed, changed],
            applicationID: Self.applicationID
        )
        let request = try InputActionRequest(
            actionID: Self.actionID(7),
            action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5))),
            completion: InputCompletionPolicy(
                mode: .settled,
                applicationID: Self.applicationID,
                timeoutMilliseconds: 5_000,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )
        let handle = try await fixture.runtime.openSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("retired-settle")
        )
        try await closingOnExit({ await handle.close() }) {
            let generation = handle.access.generation
            let input = await fixture.adapter.barrier(for: .input)
            let perception = await fixture.adapter.barrier(for: .perception)
            await input.close()

            let action = Task { try await handle.access.performInput(request) }
            await input.waitForArrivals(1)
            // The baseline read is done; the first post-action read stalls.
            await perception.close()
            await input.open()
            await perception.waitForArrivals(2)

            await fixture.runtime.invalidateSession(
                deviceID: fixture.device.deviceID,
                reason: TrailError(code: .runnerUnavailable, message: "Injected retirement.")
            )
            await perception.open()

            let receipt = try await action.value
            #expect(receipt.outcome == .performed)
            #expect(receipt.generation == generation)
            #expect(receipt.synchronization?.terminal == .failed)
            #expect(receipt.synchronization?.failureCode == .sessionStale)
            #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
            await handle.close()
        }
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Accessibility element input never touches Perception, so a blocked Runner cannot stop it")
    func accessibilityElementInputSkipsPerception() async throws {
        let fixture = try Self.makeFixture()
        // A Mac whose Xcode is behind its simulator refuses every Perception capture with this
        // error. The accessibility path resolves on the host and must not depend on it.
        await fixture.adapter.setFault(
            FakeStageFault(error: TrailError(
                code: .runnerUnavailable,
                message: "Xcode 26.2 is selected, but this Mac's simulator comes from Xcode 27.0.",
                retryable: false
            )),
            at: .perception
        )
        let request = try InputActionRequest(
            actionID: Self.actionID(5),
            action: .element(.tap(
                application: try ApplicationTarget(identifier: Self.applicationID),
                query: ElementQuery(accessibilityIdentifier: "primary")
            )),
            completion: InputCompletionPolicy(mode: .dispatch)
        )

        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("accessibility-blocked-runner")
        ) { try await $0.performInput(request) }

        #expect(receipt.outcome == .performed)
        let stages = await fixture.adapter.recordedEvents().map(\.stage)
        #expect(stages.filter { $0 == .input }.count == 1)
        #expect(!stages.contains(.perception))
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Visual physical action needs no application or Perception capture")
    func visualPhysicalAction() async throws {
        let subscription = VisualSampleScript([
            try Self.visualSample(fill: 0, sequence: 1),
            try Self.visualSample(fill: 255, sequence: 2),
        ])
        let fixture = try Self.makeFixture(visualSubscription: subscription)
        let request = try InputActionRequest(
            actionID: Self.actionID(4),
            action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5))),
            completion: InputCompletionPolicy(
                mode: .change,
                signal: .visual,
                timeoutMilliseconds: 5_000,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )

        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("visual")
        ) { try await $0.performInput(request) }

        #expect(receipt.synchronization?.signal == .visual)
        #expect(receipt.synchronization?.terminal == .changed)
        #expect(receipt.synchronization?.baseline == nil)
        #expect(receipt.synchronization?.terminalVisualObservation != nil)
        #expect(subscription.cancelCount == 1)
        let stages = await fixture.adapter.recordedEvents().map(\.stage)
        #expect(stages.filter { $0 == .visual }.count == 1)
        #expect(stages.filter { $0 == .perception }.isEmpty)
        #expect(stages.filter { $0 == .input }.count == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("Best-effort Back fails when the screen does not visibly change")
    func bestEffortBackRequiresChange() async throws {
        let subscription = VisualSampleScript([
            try Self.visualSample(fill: 0, sequence: 1),
            try Self.visualSample(fill: 0, sequence: 2),
        ])
        let fixture = try Self.makeFixture(visualSubscription: subscription)
        let request = try InputActionRequest(
            actionID: Self.actionID(5),
            action: .physical(.back(bestEffort: true)),
            completion: InputCompletionPolicy(
                mode: .change,
                signal: .visual,
                timeoutMilliseconds: 30,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )

        let action = Task {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("best-effort-back")
            ) { try await $0.performInput(request) }
        }
        // Two unchanged visual polls, then the 30 ms deadline. Each visual read also parks a
        // guard until that deadline, so the last step may release the read's guard or the
        // loop's sleep: both end the wait at the deadline with `.timeout`.
        for wake: UInt64 in [10, 20, 30] {
            await fixture.clock.advance(toSleepUntil: Self.milliseconds(wake))
        }
        do {
            _ = try await action.value
            Issue.record("Best-effort Back must not report success without a visible change.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A visual baseline slower than the wait can afford is dropped and the action still settles on the tree")
    func slowVisualBaselineFallsBackToSemantic() async throws {
        // A physical phone whose every visual sample (a screenshot over USB) takes 2 s against a
        // 3 s wait. The baseline may take half of it, so the visual signal is dropped before the
        // gesture, instead of the action failing.
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(
            visualSubscription: SlowVisualSubscription(
                clock: clock,
                sampleNanoseconds: Self.milliseconds(2_000),
                sample: try Self.visualSample(fill: 0, sequence: 1)
            ),
            clock: clock
        )
        let changed = try Self.observation(label: "Done", offset: 24)
        await fixture.adapter.setPerceptionSequence(
            [fixture.baseline, changed, changed, changed],
            applicationID: Self.applicationID
        )
        let request = try InputActionRequest(
            actionID: Self.actionID(6),
            action: .physical(.swipe(
                from: NormalizedPoint(x: 0.5, y: 0.7),
                to: NormalizedPoint(x: 0.5, y: 0.3),
                duration: InputDuration(milliseconds: 350)
            )),
            completion: InputCompletionPolicy(
                mode: .settled,
                signal: .semanticAndVisual,
                applicationID: Self.applicationID,
                timeoutMilliseconds: 3_000,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )

        let action = Task {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("slow-baseline")
            ) { try await $0.performInput(request) }
        }
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(1_500))
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(1_510))
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(1_520))
        let receipt = try await action.value

        #expect(receipt.outcome == .performed)
        #expect(receipt.synchronization?.signal == .semantic)
        #expect(receipt.synchronization?.terminal == .settled)
        #expect(receipt.synchronization?.snapshotAfterSettling != nil)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    @Test("A visual-only wait whose baseline never arrives sends nothing and keeps the Session")
    func slowVisualBaselineWithoutTreeFailsBeforeDispatch() async throws {
        let clock = FakeRuntimeClock()
        let fixture = try Self.makeFixture(
            visualSubscription: SlowVisualSubscription(
                clock: clock,
                sampleNanoseconds: Self.milliseconds(4_000),
                sample: try Self.visualSample(fill: 0, sequence: 1)
            ),
            clock: clock
        )
        let swipe = try InputActionRequest(
            actionID: Self.actionID(7),
            action: .physical(.swipe(
                from: NormalizedPoint(x: 0.5, y: 0.7),
                to: NormalizedPoint(x: 0.5, y: 0.3),
                duration: InputDuration(milliseconds: 350)
            )),
            completion: InputCompletionPolicy(
                mode: .settled,
                signal: .visual,
                timeoutMilliseconds: 3_000,
                pollIntervalMilliseconds: 10,
                quietWindowMilliseconds: 20
            )
        )
        let tap = try InputActionRequest(
            actionID: Self.actionID(8),
            action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5)))
        )

        let action = Task {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("slow-visual-only")
            ) { access -> (TrailError?, ActionReceipt) in
                var failure: TrailError?
                do {
                    _ = try await access.performInput(swipe)
                } catch let error as TrailError {
                    failure = error
                }
                // The same Session takes the next action: the slow sample did not retire it.
                return (failure, try await access.performInput(tap))
            }
        }
        // The baseline may take half the 3 s wait.
        await fixture.clock.advance(toSleepUntil: Self.milliseconds(1_500))
        let (failure, receipt) = try await action.value

        #expect(failure?.code == .timeout)
        #expect(failure?.details.contains { $0.key == "reason" && $0.value == "action_not_dispatched" } == true)
        #expect(receipt.outcome == .performed)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        await Self.shutdownAndExpectDrained(fixture)
    }

    private static let applicationID = "app.trail.fixture"

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
        let clock: FakeRuntimeClock
        let baseline: PlatformPerceptionObservation
    }

    private static func makeFixture(
        visualSubscription: (any PlatformVisualObservationSubscription)? = nil,
        clock: FakeRuntimeClock = FakeRuntimeClock()
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sync-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Sync Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-sync",
            observedMonotonicNanoseconds: 1
        )
        let baseline = try observation(label: "Continue")
        let geometry = baseline.geometry
        let output = FakeOutputFixture(
            screen: geometry,
            screenshot: try PlatformScreenshot(
                png: pngHeader(width: 200, height: 400),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: baseline],
            visualObservationSubscription: visualSubscription
        )
        let input = FakeInputFixture { action in
            let resolution: InputResolution?
            if case let .element(elementAction) = action {
                let target: ElementTarget?
                switch elementAction {
                case let .tap(_, value), let .doubleTap(_, value),
                     let .longPress(_, value, _), let .type(_, value, _),
                     let .fill(_, value, _):
                    target = value
                }
                resolution = InputResolution(method: .nativeElement, target: target)
            } else {
                resolution = InputResolution(method: .explicitPoint)
            }
            return PlatformActionResult(
                resolution: resolution,
                resolutionNanoseconds: 10,
                dispatchNanoseconds: 20
            )
        }
        let adapter = FakeSessionAdapter(
            devices: [device],
            outputFixture: output,
            inputFixture: input
        )
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-sync",
                adapters: [adapter],
                clock: clock,
                idGenerator: FakeIDGenerator()
            ),
            clock: clock,
            baseline: baseline
        )
    }

    private static func observation(
        label: String,
        offset: Double = 0
    ) throws -> PlatformPerceptionObservation {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let nodes = [
            PlatformPerceptionNode(
                index: 0,
                parentIndex: nil,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: geometry.viewportInScreenPoints,
                enabled: true
            ),
            PlatformPerceptionNode(
                index: 1,
                parentIndex: 0,
                role: .button,
                platformRole: "Button",
                accessibilityIdentifier: "primary",
                label: label,
                frameInScreenPoints: try ScreenRect(
                    x: 10 + offset,
                    y: 20,
                    width: 80,
                    height: 44
                ),
                enabled: true
            ),
        ]
        return PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: nodes
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "sync-\(suffix)",
            operation: "synchronization.test",
            correlationID: "correlation-\(suffix)"
        )
    }

    private static func shutdownAndExpectDrained(_ fixture: Fixture) async {
        let report = await fixture.runtime.shutdown()
        #expect(report.cleanupFailures.isEmpty)
        #expect(await fixture.runtime.sessionSnapshots().isEmpty)
        #expect(await fixture.adapter.resourceLedger().isEmpty)
    }

    private static func milliseconds(_ value: UInt64) -> UInt64 {
        value * 1_000_000
    }

    private static func actionID(_ suffix: Int) -> String {
        String(format: "00000000-0000-0000-0000-%012d", suffix)
    }

    private static func visualSample(fill: UInt8, sequence: UInt64) throws -> PlatformVisualSample {
        try PlatformVisualSample(
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: sequence,
            geometry: observation(label: "Visual").geometry,
            luma: Data(repeating: fill, count: VisualObservationLimits.sampleByteCount)
        )
    }

    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        bytes += uint32Bytes(width)
        bytes += uint32Bytes(height)
        return Data(bytes)
    }

    private static func uint32Bytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }
}

private final class VisualSampleScript: PlatformVisualObservationSubscription, Sendable {
    private struct State: Sendable {
        let values: [PlatformVisualSample]
        var index = 0
        var cancelled = false
        var cancelCount = 0
    }

    private let state: Mutex<State>

    init(_ values: [PlatformVisualSample]) {
        state = Mutex(State(values: values))
    }

    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func latest() async throws -> PlatformVisualSample {
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            guard !state.values.isEmpty else {
                throw TrailError(code: .internal, message: "Visual sample script is empty.")
            }
            let value = state.values[min(state.index, state.values.count - 1)]
            state.index += 1
            return value
        }
    }

    func cancel() {
        state.withLock { state in
            guard !state.cancelled else { return }
            state.cancelled = true
            state.cancelCount += 1
        }
    }
}

/// A visual subscription whose every sample takes `sampleNanoseconds` of the injected clock.
private final class SlowVisualSubscription: PlatformVisualObservationSubscription, Sendable {
    private let clock: any RuntimeClock
    private let sampleNanoseconds: UInt64
    private let sample: PlatformVisualSample

    init(clock: any RuntimeClock, sampleNanoseconds: UInt64, sample: PlatformVisualSample) {
        self.clock = clock
        self.sampleNanoseconds = sampleNanoseconds
        self.sample = sample
    }

    func latest() async throws -> PlatformVisualSample {
        try await clock.sleep(untilMonotonicNanoseconds: clock.now() + sampleNanoseconds)
        return sample
    }

    func cancel() {}
}
