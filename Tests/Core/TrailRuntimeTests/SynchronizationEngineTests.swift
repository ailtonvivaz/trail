import Foundation
import Synchronization
import Testing
@testable import TrailRuntime

@Suite("R4 synchronization engine")
struct SynchronizationEngineTests {
    @Test("Change returns the first semantically different observation")
    func change() async throws {
        let baseline = try Self.snapshot(label: "A")
        let changed = try Self.snapshot(id: "changed", label: "B")
        let script = SnapshotScript([baseline, changed])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .change,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .changed)
        #expect(result.changed)
        #expect(result.observationCount == 2)
        #expect(try #require(result.terminalSnapshot).snapshotID == "changed")
        #expect(result.timing.firstChangeNanoseconds == 100_000_000)
        #expect(result.timing.settleNanoseconds == nil)
    }

    @Test("A retryable read failure keeps a settle polling; the deadline reports the last error")
    func settleSurvivesTransientReadFailures() async throws {
        let baseline = try Self.snapshot(label: "A")
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )
        let changed = try Self.snapshot(id: "changed", label: "B")
        let failures = Mutex(2)
        let recovered = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            capture: {
                let fail = failures.withLock { remaining -> Bool in
                    guard remaining > 0 else { return false }
                    remaining -= 1
                    return true
                }
                if fail { throw TrailError(code: .runnerUnavailable, message: "restarting", retryable: true) }
                return changed
            }
        )
        #expect(recovered.terminal == .settled)

        let exhausted = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            capture: { throw TrailError(code: .runnerUnavailable, message: "restarting", retryable: true) }
        )
        #expect(exhausted.terminal == .timedOut)
        #expect(exhausted.failureCode == .runnerUnavailable)
        #expect(exhausted.failureContained)

        let fatal = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            capture: { throw TrailError(code: .applicationNotForeground, message: "gone") }
        )
        #expect(fatal.terminal == .failed)
    }

    @Test("Every fingerprint transition resets the quiet window, including return to baseline")
    func settleResetsOnReturnToBaseline() async throws {
        let baseline = try Self.snapshot(label: "A")
        let changed = try Self.snapshot(id: "changed", label: "B")
        let returned = try Self.snapshot(id: "returned", label: "A")
        let script = SnapshotScript([changed, returned, returned, returned])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .settled)
        #expect(result.changed)
        #expect(result.observationCount == 4)
        #expect(try #require(result.terminalSnapshot).semanticFingerprint == baseline.semanticFingerprint)
        #expect(result.timing.totalNanoseconds == 300_000_000)
    }

    @Test("Settled requires change followed by a quiet window")
    func settled() async throws {
        let baseline = try Self.snapshot(label: "A")
        let transient = try Self.snapshot(id: "transient", label: "B")
        let terminal = try Self.snapshot(id: "terminal", label: "C")
        let script = SnapshotScript([transient, terminal, terminal, terminal])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .settled)
        #expect(result.changed)
        #expect(result.observationCount == 4)
        #expect(try #require(result.terminalSnapshot).snapshotID == "terminal")
        #expect(result.timing.totalNanoseconds == 300_000_000)
    }

    @Test("The read that closes the quiet window starts early by what a read takes")
    func closingReadStartsBeforeTheWindowCloses() async throws {
        let baseline = try Self.snapshot(label: "A")
        let changed = try Self.snapshot(id: "changed", label: "B")
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 2_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 300
        )

        // Every read takes 100 ms. The change is seen at 100 ms, so the window closes at 400 ms;
        // a read started at 400 ms would end the wait at 500 ms.
        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 2_000_000_000,
            clock: clock,
            capture: {
                clock.advance(to: clock.now() + 100_000_000)
                return changed
            }
        )

        #expect(result.terminal == .settled)
        #expect(result.observationCount == 3)
        #expect(result.timing.firstChangeNanoseconds == 100_000_000)
        #expect(result.timing.totalNanoseconds == 420_000_000)
    }

    @Test("Settled waits out a loading screen and starts its quiet window on ready (J9)")
    func settledWaitsForReady() async throws {
        let baseline = try Self.snapshot(label: "A")
        let loading = try Self.snapshot(id: "loading", label: "In progress", spinner: true)
        let done = try Self.snapshot(id: "done", label: "Done")
        #expect(loading.readiness == .loading)
        #expect(done.readiness == .ready)
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 2_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        // A still loading screen would have settled at 300 ms; it waits for ready instead.
        let script = SnapshotScript([loading, loading, loading, loading, loading, done, done, done])
        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 2_000_000_000,
            clock: AdvancingClock(),
            capture: { try await script.next() }
        )
        #expect(result.terminal == .settled)
        #expect(try #require(result.terminalSnapshot).snapshotID == "done")

        // Never ready: the ceiling answers timedOut, changed, with the loading screen to read.
        let stuck = SnapshotScript([loading])
        let ceiling = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 2_000_000_000,
            clock: AdvancingClock(),
            capture: { try await stuck.next() }
        )
        #expect(ceiling.terminal == .timedOut)
        #expect(ceiling.changed)
        #expect(ceiling.terminalSnapshot?.readiness == .loading)

        // `change` ignores readiness: the first difference is the answer.
        let change = try await SynchronizationEngine.observe(
            policy: try InputCompletionPolicy(mode: .change, timeoutMilliseconds: 2_000),
            baseline: baseline,
            deadline: 2_000_000_000,
            clock: AdvancingClock(),
            capture: { try await SnapshotScript([loading]).next() }
        )
        #expect(change.terminal == .changed)
    }

    @Test("Timeout is data and preserves the last observation")
    func timedOut() async throws {
        let baseline = try Self.snapshot(label: "A")
        let same = try Self.snapshot(id: "same", label: "A")
        let script = SnapshotScript([same, same, same, same])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 250,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 250_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .timedOut)
        #expect(!result.changed)
        #expect(result.observationCount == 3)
        #expect(try #require(result.terminalSnapshot).snapshotID == "same")
        #expect(result.timing.totalNanoseconds == 250_000_000)
    }

    @Test("An observation completed at the deadline cannot satisfy change")
    func lateObservationIsTimedOut() async throws {
        let baseline = try Self.snapshot(label: "A")
        let changed = try Self.snapshot(id: "late-change", label: "B")
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .change,
            timeoutMilliseconds: 100,
            pollIntervalMilliseconds: 10,
            quietWindowMilliseconds: 20
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 100_000_000,
            clock: clock
        ) {
            clock.advance(to: 100_000_000)
            return changed
        }

        #expect(result.terminal == .timedOut)
        #expect(!result.changed)
        #expect(result.observationCount == 0)
        #expect(try #require(result.terminalSnapshot).snapshotID == baseline.snapshotID)
        #expect(result.snapshotAfterSettling == nil)
        #expect(result.timing.totalNanoseconds == 100_000_000)
    }

    @Test("Policies reject unbounded and incoherent timings")
    func policyValidation() throws {
        #expect(throws: TrailError.self) {
            try InputCompletionPolicy(mode: .change, timeoutMilliseconds: 0)
        }
        #expect(throws: TrailError.self) {
            try InputCompletionPolicy(
                mode: .settled,
                timeoutMilliseconds: 100,
                pollIntervalMilliseconds: 200,
                quietWindowMilliseconds: 50
            )
        }
        #expect(throws: TrailError.self) {
            try SynchronizationWaitRequest(
                applicationID: "app.trail.fixture",
                policy: .dispatch
            )
        }
    }

    @Test("Visual change detects pixels without semantic evidence")
    func visualChange() async throws {
        let baseline = try Self.visual(fill: 0, sequence: 1)
        let changed = try Self.visual(fill: 255, sequence: 2)
        let script = VisualScript([baseline, changed])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .change,
            signal: .visual,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observeSignals(
            policy: policy,
            semanticBaseline: nil,
            visualBaseline: baseline,
            deadline: 1_000_000_000,
            clock: clock
        ) {
            SynchronizationEngine.ObservationSet(visual: try await script.next())
        }

        #expect(result.signal == .visual)
        #expect(result.terminal == .changed)
        #expect(result.baseline == nil)
        #expect(result.terminalSnapshot == nil)
        #expect(try #require(result.terminalVisualObservation).fingerprint == changed.fingerprint)
    }

    @Test("Leaving the foreground settles Home, and stays a failure for any other action", arguments: [true, false])
    func applicationLeavingForeground(expected: Bool) async throws {
        let baseline = try Self.snapshot(label: "A")
        let policy = try InputCompletionPolicy(
            mode: .settled,
            signal: .semantic,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observeSignals(
            policy: policy,
            semanticBaseline: baseline,
            visualBaseline: nil,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            expectsApplicationToLeave: expected
        ) {
            throw TrailError(code: .applicationNotForeground, message: "left")
        }

        #expect(result.snapshotAfterSettling == nil)
        if expected {
            #expect(result.terminal == .settled)
            #expect(result.changed)
            #expect(result.failureCode == nil)
        } else {
            #expect(result.terminal == .failed)
            #expect(result.failureCode == .applicationNotForeground)
        }
    }

    @Test("Combined settle waits until semantic and visual channels are both quiet")
    func combinedSettle() async throws {
        let semanticBaseline = try Self.snapshot(label: "A")
        let semanticChanged = try Self.snapshot(id: "semantic-changed", label: "B")
        let visualBaseline = try Self.visual(fill: 0, sequence: 1)
        let visualChanged = try Self.visual(fill: 255, sequence: 2)
        let visualTransition = try Self.visual(fill: 128, sequence: 3)
        let script = CombinedScript([
            .init(semantic: semanticChanged, visual: visualChanged),
            .init(semantic: semanticChanged, visual: visualTransition),
            .init(semantic: semanticChanged, visual: visualTransition),
            .init(semantic: semanticChanged, visual: visualTransition),
        ])
        let clock = AdvancingClock()
        let policy = try InputCompletionPolicy(
            mode: .settled,
            signal: .semanticAndVisual,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observeSignals(
            policy: policy,
            semanticBaseline: semanticBaseline,
            visualBaseline: visualBaseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .settled)
        #expect(result.observationCount == 4)
        #expect(result.timing.totalNanoseconds == 300_000_000)
        #expect(try #require(result.terminalSnapshot).semanticFingerprint == semanticChanged.semanticFingerprint)
        #expect(try #require(result.terminalVisualObservation).fingerprint == visualTransition.fingerprint)
    }

    @Test("A switch tap that flips only the check state is a change (D1)")
    func checkStateIsAChange() async throws {
        let baseline = try Self.snapshot(label: "Wi-Fi", checked: false)
        let toggled = try Self.snapshot(id: "toggled", label: "Wi-Fi", checked: true)
        let script = SnapshotScript([toggled])
        let policy = try InputCompletionPolicy(
            mode: .change,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            capture: { try await script.next() }
        )

        #expect(result.terminal == .changed)
        #expect(result.changed)
    }

    @Test("Settled without a baseline returns once the screen is quiet for the window (D2)")
    func settledWithoutBaselineAcceptsAQuietScreen() async throws {
        let still = try Self.snapshot(label: "A")
        let script = SnapshotScript([still])
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observeSignals(
            policy: policy,
            semanticBaseline: still,
            visualBaseline: nil,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            requiresChange: false,
            capture: { SynchronizationEngine.ObservationSet(semantic: try await script.next()) }
        )

        #expect(result.terminal == .settled)
        #expect(!result.changed)
        #expect(result.timing.totalNanoseconds == 200_000_000)
        #expect(result.timing.firstChangeNanoseconds == nil)
        #expect(result.timing.settleNanoseconds == 200_000_000)
    }

    @Test("Settled without a baseline restarts the quiet window on every change (D2)")
    func settledWithoutBaselineWaitsForMovementToStop() async throws {
        let first = try Self.snapshot(label: "A")
        let loading = try Self.snapshot(id: "loading", label: "B")
        let done = try Self.snapshot(id: "done", label: "C")
        let script = SnapshotScript([first, loading, done, done, done])
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observeSignals(
            policy: policy,
            semanticBaseline: first,
            visualBaseline: nil,
            deadline: 1_000_000_000,
            clock: AdvancingClock(),
            requiresChange: false,
            capture: { SynchronizationEngine.ObservationSet(semantic: try await script.next()) }
        )

        #expect(result.terminal == .settled)
        #expect(result.changed)
        #expect(try #require(result.terminalSnapshot).snapshotID == "done")
        // Observed B at 100 ms and C at 200 ms; quiet from 200 ms for the 200 ms window.
        #expect(result.timing.totalNanoseconds == 400_000_000)
        #expect(result.timing.firstChangeNanoseconds == 100_000_000)
    }

    @Test("Settled with a baseline still requires a change first")
    func settledWithBaselineStillRequiresChange() async throws {
        let still = try Self.snapshot(label: "A")
        let script = SnapshotScript([still])
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 500,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: still,
            deadline: 500_000_000,
            clock: AdvancingClock(),
            capture: { try await script.next() }
        )

        #expect(result.terminal == .timedOut)
        #expect(!result.changed)
    }

    @Test("A read abandoned with its Runner kept is not a failure: the settle reads again")
    func abandonedReadKeepsSettling() async throws {
        // A production React Native Android app: a read during a screen transition outlived its deadline.
        // The Runner kept answering, so the settle must keep going, and a screen too busy to
        // read is not quiet.
        let baseline = try Self.snapshot(label: "A")
        let terminal = try Self.snapshot(id: "terminal", label: "C")
        let clock = AdvancingClock()
        let script = AbandoningScript(
            steps: [.value(terminal), .abandoned(advanceTo: 150_000_000), .value(terminal), .value(terminal), .value(terminal)],
            clock: clock
        )
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .settled)
        #expect(result.failureCode == nil)
        #expect(try #require(result.terminalSnapshot).snapshotID == "terminal")
        // Quiet restarted at the abandoned read (150 ms), so it settles 200 ms later.
        #expect(result.timing.totalNanoseconds == 350_000_000)
    }

    @Test("A read abandoned at the deadline answers timedOut, never failed")
    func abandonedReadAtDeadlineTimesOut() async throws {
        let baseline = try Self.snapshot(label: "A")
        let clock = AdvancingClock()
        let script = AbandoningScript(
            steps: [.abandoned(advanceTo: 1_000_000_000)],
            clock: clock
        )
        let policy = try InputCompletionPolicy(
            mode: .settled,
            timeoutMilliseconds: 1_000,
            pollIntervalMilliseconds: 100,
            quietWindowMilliseconds: 200
        )

        let result = try await SynchronizationEngine.observe(
            policy: policy,
            baseline: baseline,
            deadline: 1_000_000_000,
            clock: clock,
            capture: { try await script.next() }
        )

        #expect(result.terminal == .timedOut)
        #expect(result.failureCode == nil)
    }

    private static func snapshot(
        id: String = "baseline",
        label: String,
        checked: Bool? = nil,
        spinner: Bool = false
    ) throws -> PerceptionSnapshot {
        let applicationID = "app.trail.fixture"
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            scale: 2
        )
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: applicationID,
                geometry: geometry,
                nodes: [
                    PlatformPerceptionNode(
                        index: 0,
                        parentIndex: nil,
                        role: .application,
                        platformRole: "Application",
                        frameInScreenPoints: try ScreenRect(
                            x: 0,
                            y: 0,
                            width: 100,
                            height: 200
                        ),
                        enabled: true
                    ),
                    PlatformPerceptionNode(
                        index: 1,
                        parentIndex: 0,
                        role: spinner ? .progressIndicator : checked == nil ? .text : .switch,
                        platformRole: spinner
                            ? "ActivityIndicator" : checked == nil ? "StaticText" : "Switch",
                        label: label,
                        frameInScreenPoints: try ScreenRect(
                            x: 10,
                            y: 10,
                            width: 80,
                            height: 20
                        ),
                        enabled: true,
                        checkable: checked == nil ? nil : true,
                        checked: checked
                    ),
                ]
            ),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: id,
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 1,
            capturedAtMonotonicNanoseconds: 1
        )
    }

    private static func visual(fill: UInt8, sequence: UInt64) throws -> VisualObservation {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
        return VisualObservation(
            sample: try PlatformVisualSample(
                epoch: ScreenStreamEpoch(rawValue: 1),
                sequence: sequence,
                capturedAtMonotonicNanoseconds: sequence,
                geometry: geometry,
                luma: Data(repeating: fill, count: VisualObservationLimits.sampleByteCount)
            ),
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 1
        )
    }
}

private actor SnapshotScript {
    private var values: [PerceptionSnapshot]
    private var index = 0

    init(_ values: [PerceptionSnapshot]) {
        self.values = values
    }

    func next() throws -> PerceptionSnapshot {
        guard !values.isEmpty else {
            throw TrailError(code: .internal, message: "Snapshot script is empty.")
        }
        let value = values[min(index, values.count - 1)]
        index += 1
        return value
    }
}

private actor VisualScript {
    private let values: [VisualObservation]
    private var index = 0

    init(_ values: [VisualObservation]) {
        self.values = values
    }

    func next() throws -> VisualObservation {
        guard !values.isEmpty else {
            throw TrailError(code: .internal, message: "Visual script is empty.")
        }
        let value = values[min(index, values.count - 1)]
        index += 1
        return value
    }
}

private actor CombinedScript {
    private let values: [SynchronizationEngine.ObservationSet]
    private var index = 0

    init(_ values: [SynchronizationEngine.ObservationSet]) {
        self.values = values
    }

    func next() throws -> SynchronizationEngine.ObservationSet {
        guard !values.isEmpty else {
            throw TrailError(code: .internal, message: "Combined script is empty.")
        }
        let value = values[min(index, values.count - 1)]
        index += 1
        return value
    }
}

private actor AbandoningScript {
    enum Step: Sendable {
        case value(PerceptionSnapshot)
        /// A read that stalls until `advanceTo`, then is abandoned with its Runner kept.
        case abandoned(advanceTo: UInt64)
    }

    private let steps: [Step]
    private let clock: AdvancingClock
    private var index = 0

    init(steps: [Step], clock: AdvancingClock) {
        self.steps = steps
        self.clock = clock
    }

    func next() throws -> PerceptionSnapshot {
        let step = steps[min(index, steps.count - 1)]
        index += 1
        switch step {
        case let .value(snapshot):
            return snapshot
        case let .abandoned(advanceTo):
            clock.advance(to: advanceTo)
            throw TrailError(
                code: .timeout,
                message: "The Android Runner operation exceeded its deadline.",
                retryable: true
            ).abandonedRunnerRead()
        }
    }
}

private final class AdvancingClock: RuntimeClock, Sendable {
    private let instant = Mutex<UInt64>(0)

    func now() -> UInt64 {
        instant.withLock { $0 }
    }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        instant.withLock { current in
            current = max(current, deadline)
        }
    }

    func advance(to deadline: UInt64) {
        instant.withLock { current in
            current = max(current, deadline)
        }
    }
}
