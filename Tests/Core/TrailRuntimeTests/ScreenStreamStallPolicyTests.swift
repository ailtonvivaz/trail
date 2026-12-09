import Synchronization
import Testing
@testable import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Screen stream stall policy")
struct ScreenStreamStallPolicyTests {
    private static let silence: UInt64 = 100
    private static let probeTimeout: UInt64 = 40
    private static let answerWindow: UInt64 = 10
    private static let cooldown: UInt64 = 500

    private static func timing(pictureAfterProbeMeansStall: Bool = false) -> ScreenStreamStallPolicy.Timing {
        .init(
            silenceNanoseconds: silence,
            probeTimeoutNanoseconds: probeTimeout,
            answerWindowNanoseconds: answerWindow,
            screenDiffersCooldownNanoseconds: cooldown,
            pictureAfterProbeMeansStall: pictureAfterProbeMeansStall
        )
    }

    private static func policy(
        pictureAfterProbeMeansStall: Bool = false,
        now: UInt64 = 0
    ) -> ScreenStreamStallPolicy {
        ScreenStreamStallPolicy(timing: timing(pictureAfterProbeMeansStall: pictureAfterProbeMeansStall), now: now)
    }

    @Test("Silence below the threshold does nothing; reaching it sends a probe")
    func silenceThenProbe() {
        var policy = Self.policy()
        #expect(policy.nextEvaluation(at: 0) == Self.silence)
        #expect(policy.evaluate(at: Self.silence - 1) == .none)
        #expect(policy.evaluate(at: Self.silence) == .probe)
        #expect(policy.nextEvaluation(at: Self.silence) == Self.silence + Self.probeTimeout)
    }

    @Test("A frame before the silence elapses pushes the deadline")
    func frameDefersProbe() {
        var policy = Self.policy()
        policy.noteFrame(.picture, at: 60)
        #expect(policy.nextEvaluation(at: 60) == 60 + Self.silence)
        #expect(policy.evaluate(at: Self.silence) == .none)
        #expect(policy.evaluate(at: 60 + Self.silence) == .probe)
    }

    @Test("An unanswered probe restarts the stream when the timeout elapses")
    func probeUnanswered() {
        var policy = Self.policy()
        #expect(policy.evaluate(at: Self.silence) == .probe)
        #expect(policy.evaluate(at: Self.silence + Self.probeTimeout - 1) == .none)
        #expect(policy.evaluate(at: Self.silence + Self.probeTimeout) == .restart(.probeUnanswered))
    }

    @Test("An unchanged verdict returns to silence counting without a restart")
    func unchangedVerdict() {
        var policy = Self.policy()
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteProbeVerdict(.unchanged, at: Self.silence + 5)
        #expect(policy.evaluate(at: Self.silence + 5) == .none)
        #expect(policy.nextEvaluation(at: Self.silence + 5) == Self.silence + 5 + Self.silence)
        #expect(policy.evaluate(at: Self.silence + Self.probeTimeout) == .none)
        #expect(policy.evaluate(at: Self.silence + 5 + Self.silence) == .probe)
    }

    @Test("A differs verdict restarts; a second one inside the cooldown does not loop")
    func differsCooldown() {
        var policy = Self.policy()
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteProbeVerdict(.differs, at: Self.silence)
        #expect(policy.nextEvaluation(at: Self.silence) == Self.silence)
        #expect(policy.evaluate(at: Self.silence) == .restart(.screenDiffers))

        // Next generation inside the cooldown: differs is swallowed.
        let second = 2 * Self.silence
        #expect(policy.evaluate(at: second) == .probe)
        policy.noteProbeVerdict(.differs, at: second)
        #expect(policy.evaluate(at: second) == .none)

        // Outside the cooldown: restarts again.
        let third = Self.silence + Self.cooldown + Self.silence
        #expect(policy.evaluate(at: third) == .probe)
        policy.noteProbeVerdict(.differs, at: third)
        #expect(policy.evaluate(at: third) == .restart(.screenDiffers))
    }

    @Test("A picture after a differs restart makes the next stop inside the cooldown a real one")
    func differsRestartsAgainAfterPicture() {
        var policy = Self.policy()
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteProbeVerdict(.differs, at: Self.silence)
        #expect(policy.evaluate(at: Self.silence) == .restart(.screenDiffers))

        // New image arrives, then the stream stops again inside the cooldown.
        policy.noteFrame(.picture, at: Self.silence + 1)
        let second = 2 * Self.silence + 1
        #expect(second - Self.silence < Self.cooldown)
        #expect(policy.evaluate(at: second) == .probe)
        policy.noteProbeVerdict(.differs, at: second)
        #expect(policy.evaluate(at: second) == .restart(.screenDiffers))
    }

    @Test("A verdict without a pending probe is ignored")
    func verdictWithoutProbe() {
        var policy = Self.policy()
        policy.noteProbeVerdict(.differs, at: 5)
        #expect(policy.evaluate(at: 5) == .none)
    }

    @Test("Picture frame inside the answer window after a probe is a stall")
    func pictureInsideWindowIsStall() {
        var policy = Self.policy(pictureAfterProbeMeansStall: true)
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteFrame(.picture, at: Self.silence + 3)
        #expect(policy.evaluate(at: Self.silence + 3) == .restart(.screenDiffers))
    }

    @Test("Liveness frame inside the window answers the probe; no restart afterwards")
    func livenessInsideWindowAnswers() {
        var policy = Self.policy(pictureAfterProbeMeansStall: true)
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteFrame(.liveness, at: Self.silence + 3)
        #expect(policy.nextEvaluation(at: Self.silence + 3) == Self.silence + Self.answerWindow)
        #expect(policy.evaluate(at: Self.silence + 3) == .none)
        #expect(policy.evaluate(at: Self.silence + Self.answerWindow) == .none)
        // Probe closed: no restart even after the probe timeout.
        #expect(policy.evaluate(at: Self.silence + Self.probeTimeout + 1) == .none)
    }

    @Test("A picture arriving after a liveness answer inside the window still counts as a stall")
    func pictureAfterLivenessInsideWindow() {
        var policy = Self.policy(pictureAfterProbeMeansStall: true)
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.noteFrame(.liveness, at: Self.silence + 2)
        policy.noteFrame(.picture, at: Self.silence + 4)
        #expect(policy.evaluate(at: Self.silence + 4) == .restart(.screenDiffers))
    }

    @Test("A frame outside the answer window is ordinary activity")
    func frameOutsideWindow() {
        var policy = Self.policy(pictureAfterProbeMeansStall: true)
        #expect(policy.evaluate(at: Self.silence) == .probe)
        let late = Self.silence + Self.answerWindow + 1
        policy.noteFrame(.picture, at: late)
        #expect(policy.evaluate(at: late) == .none)
        #expect(policy.nextEvaluation(at: late) == late + Self.silence)
    }

    @Test("Without pictureAfterProbeMeansStall any frame after a probe answers it")
    func anyFrameAnswersProbe() {
        for evidence in [ScreenStreamStallPolicy.FrameEvidence.liveness, .picture] {
            var policy = Self.policy(pictureAfterProbeMeansStall: false)
            #expect(policy.evaluate(at: Self.silence) == .probe)
            policy.noteFrame(evidence, at: Self.silence + 3)
            #expect(policy.evaluate(at: Self.silence + 3) == .none)
            #expect(policy.nextEvaluation(at: Self.silence + 3) == Self.silence + 3 + Self.silence)
            #expect(policy.evaluate(at: Self.silence + Self.probeTimeout) == .none)
        }
    }

    @Test("reset clears a pending probe and restarts silence counting")
    func resetClearsProbe() {
        var policy = Self.policy()
        #expect(policy.evaluate(at: Self.silence) == .probe)
        policy.reset(at: 120)
        #expect(policy.evaluate(at: Self.silence + Self.probeTimeout) == .none)
        #expect(policy.nextEvaluation(at: 120) == 120 + Self.silence)
        #expect(policy.evaluate(at: 120 + Self.silence) == .probe)
    }

    @Test("nextEvaluation saturates instead of overflowing")
    func nextEvaluationSaturates() {
        let policy = ScreenStreamStallPolicy(timing: Self.timing(), now: UInt64.max - 1)
        #expect(policy.nextEvaluation(at: UInt64.max - 1) == UInt64.max)
    }
}

/// Records what the watchdog's closures were asked, with a signal tests can wait on.
private final class WatchdogRecorder: Sendable {
    private struct State {
        var probes = 0
        var restarts: [ScreenStreamStallPolicy.Reason] = []
    }

    private let state = Mutex(State())

    var probes: Int { state.withLock { $0.probes } }
    var restarts: [ScreenStreamStallPolicy.Reason] { state.withLock { $0.restarts } }
    func recordProbe() { state.withLock { $0.probes += 1 } }
    func recordRestart(_ reason: ScreenStreamStallPolicy.Reason) { state.withLock { $0.restarts.append(reason) } }

    /// Polls with a real-time limit; the fake clock does not drive the closures' tasks.
    func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}

@Suite("Screen stream watchdog", .timeLimit(.minutes(1)))
struct ScreenStreamWatchdogTests {
    private static let timing = ScreenStreamStallPolicy.Timing(
        silenceNanoseconds: 100,
        probeTimeoutNanoseconds: 40,
        answerWindowNanoseconds: 10,
        screenDiffersCooldownNanoseconds: 500,
        pictureAfterProbeMeansStall: false
    )

    @Test("Silence makes the watchdog call the provider's probe")
    func probesAfterSilence() async {
        let clock = FakeRuntimeClock(now: 1_000)
        let recorder = WatchdogRecorder()
        let watchdog = ScreenStreamWatchdog(
            timing: Self.timing,
            clock: clock,
            probe: { recorder.recordProbe(); return nil },
            restart: { recorder.recordRestart($0) }
        )
        watchdog.start()
        defer { watchdog.stop() }

        await clock.advance(toSleepUntil: 1_100)
        #expect(await recorder.waitUntil { recorder.probes == 1 })
        #expect(recorder.restarts.isEmpty)
    }

    @Test("A probe that returns nil and gets no frame restarts with probeUnanswered")
    func unansweredProbeRestarts() async {
        let clock = FakeRuntimeClock(now: 1_000)
        let recorder = WatchdogRecorder()
        let watchdog = ScreenStreamWatchdog(
            timing: Self.timing,
            clock: clock,
            probe: { recorder.recordProbe(); return nil },
            restart: { recorder.recordRestart($0) }
        )
        watchdog.start()
        defer { watchdog.stop() }

        await clock.advance(toSleepUntil: 1_100)
        #expect(await recorder.waitUntil { recorder.probes == 1 })
        await clock.advance(toSleepUntil: 1_140)
        #expect(await recorder.waitUntil { recorder.restarts.count == 1 })
        #expect(recorder.restarts == [.probeUnanswered])
    }

    @Test("A differs verdict from the probe restarts with screenDiffers")
    func differsVerdictRestarts() async {
        let clock = FakeRuntimeClock(now: 1_000)
        let recorder = WatchdogRecorder()
        let watchdog = ScreenStreamWatchdog(
            timing: Self.timing,
            clock: clock,
            probe: { recorder.recordProbe(); return .differs },
            restart: { recorder.recordRestart($0) }
        )
        watchdog.start()
        defer { watchdog.stop() }

        await clock.advance(toSleepUntil: 1_100)
        #expect(await recorder.waitUntil { recorder.restarts.count == 1 })
        #expect(recorder.restarts == [.screenDiffers])
    }
}
