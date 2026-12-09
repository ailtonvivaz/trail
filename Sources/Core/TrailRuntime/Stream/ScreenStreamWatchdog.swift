import Foundation
import Synchronization

/// Runs `ScreenStreamStallPolicy` on a `RuntimeClock` for one provider's stream: sleeps until the
/// policy's next instant (no periodic tick), sends the provider's probe, and calls `restart` with
/// the reason. The provider restarts through the same path as a reconnect and logs the reason.
public final class ScreenStreamWatchdog: Sendable {
    /// The provider's cheap probe. A direct comparison returns its verdict; a probe whose answer
    /// arrives as frames (a keyframe request, a framebuffer re-read) returns nil and the provider
    /// reports those frames through `noteFrame`. A failing probe logs its own cause and returns
    /// nil: an unanswered probe restarts the stream after the policy's timeout.
    public typealias Probe = @Sendable () async -> ScreenStreamStallPolicy.ProbeVerdict?
    public typealias Restart = @Sendable (ScreenStreamStallPolicy.Reason) -> Void

    private struct State {
        var policy: ScreenStreamStallPolicy
        var loop: Task<Void, Never>?
        var probeTask: Task<Void, Never>?
        var stopped = false
    }

    private let clock: any RuntimeClock
    private let probe: Probe
    private let restart: Restart
    private let state: Mutex<State>

    public init(
        timing: ScreenStreamStallPolicy.Timing,
        clock: any RuntimeClock,
        probe: @escaping Probe,
        restart: @escaping Restart
    ) {
        self.clock = clock
        self.probe = probe
        self.restart = restart
        state = Mutex(State(policy: ScreenStreamStallPolicy(timing: timing, now: clock.now())))
    }

    deinit {
        state.withLock { state in
            state.loop?.cancel()
            state.probeTask?.cancel()
        }
    }

    /// Starts watching; silence counts from now. Calling it again is a no-op.
    public func start() {
        let now = clock.now()
        state.withLock { state in
            guard !state.stopped, state.loop == nil else { return }
            state.policy.reset(at: now)
            state.loop = Task { [weak self] in await self?.run() }
        }
    }

    public func stop() {
        let tasks = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?) in
            state.stopped = true
            defer {
                state.loop = nil
                state.probeTask = nil
            }
            return (state.loop, state.probeTask)
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
    }

    /// A new stream generation (the provider restarted its source in place).
    public func reset() {
        let now = clock.now()
        state.withLock { $0.policy.reset(at: now) }
    }

    public func noteFrame(_ evidence: ScreenStreamStallPolicy.FrameEvidence = .liveness) {
        let now = clock.now()
        state.withLock { $0.policy.noteFrame(evidence, at: now) }
    }

    private func run() async {
        while !Task.isCancelled {
            let now = clock.now()
            let deadline = state.withLock { state -> UInt64? in
                state.stopped ? nil : state.policy.nextEvaluation(at: now)
            }
            guard let deadline else { return }
            do {
                try await clock.sleep(untilMonotonicNanoseconds: deadline)
            } catch {
                return
            }
            step()
        }
    }

    private func step() {
        let now = clock.now()
        let action = state.withLock { state -> ScreenStreamStallPolicy.Action in
            guard !state.stopped else { return .none }
            return state.policy.evaluate(at: now)
        }
        switch action {
        case .none:
            return
        case .restart(let reason):
            restart(reason)
        case .probe:
            let task = Task { [weak self] in
                guard let self else { return }
                let verdict = await probe()
                guard !Task.isCancelled, let verdict else { return }
                let answeredAt = clock.now()
                state.withLock { $0.policy.noteProbeVerdict(verdict, at: answeredAt) }
                step()
            }
            state.withLock { state in
                guard !state.stopped else {
                    task.cancel()
                    return
                }
                state.probeTask = task
            }
        }
    }
}
