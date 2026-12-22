//! Runs the stall policy for one provider's stream.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use trail_base::{OwnedTask, SharedClock};

use super::{
    FrameEvidence, ProbeVerdict, ScreenStreamStallAction, ScreenStreamStallPolicy,
    ScreenStreamStallReason, ScreenStreamStallTiming,
};

/// The provider's cheap probe. A direct comparison returns its verdict; a probe whose answer
/// arrives as frames (a keyframe request, a framebuffer re-read) returns `None` and the provider
/// reports those frames through `note_frame`. A failing probe logs its own cause and returns
/// `None`: an unanswered probe restarts the stream after the policy's timeout.
pub type ScreenStreamProbe =
    Arc<dyn Fn() -> Pin<Box<dyn Future<Output = Option<ProbeVerdict>> + Send>> + Send + Sync>;

pub type ScreenStreamRestart = Arc<dyn Fn(ScreenStreamStallReason) + Send + Sync>;

struct State {
    policy: ScreenStreamStallPolicy,
    run: Option<OwnedTask<()>>,
    probe_task: Option<OwnedTask<()>>,
    stopped: bool,
}

struct Inner {
    clock: SharedClock,
    probe: ScreenStreamProbe,
    restart: ScreenStreamRestart,
    state: Mutex<State>,
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The next instant the policy asks to be evaluated at; `None` once stopped.
    fn deadline(&self) -> Option<u64> {
        let now = self.clock.now();
        let state = self.state();
        (!state.stopped).then(|| state.policy.next_evaluation(now))
    }

    fn step(self: &Arc<Self>) {
        let now = self.clock.now();
        let action = {
            let mut state = self.state();
            if state.stopped {
                return;
            }
            state.policy.evaluate(now)
        };
        match action {
            ScreenStreamStallAction::None => {}
            ScreenStreamStallAction::Restart(reason) => (self.restart)(reason),
            ScreenStreamStallAction::Probe => {
                let weak = Arc::downgrade(self);
                let probe = (self.probe)();
                let task = OwnedTask::spawn(async move {
                    let Some(verdict) = probe.await else { return };
                    let Some(inner) = weak.upgrade() else { return };
                    let answered_at = inner.clock.now();
                    inner
                        .state()
                        .policy
                        .note_probe_verdict(verdict, answered_at);
                    inner.step();
                });
                let mut state = self.state();
                // Dropping the task cancels it.
                if !state.stopped {
                    state.probe_task = Some(task);
                }
            }
        }
    }
}

async fn run(inner: Weak<Inner>) {
    loop {
        let Some(strong) = inner.upgrade() else {
            return;
        };
        let Some(deadline) = strong.deadline() else {
            return;
        };
        let clock = strong.clock.clone();
        drop(strong);
        clock.sleep_until(deadline).await;
        let Some(strong) = inner.upgrade() else {
            return;
        };
        strong.step();
    }
}

/// Runs `ScreenStreamStallPolicy` on a `RuntimeClock` for one provider's stream: sleeps until the
/// policy's next instant (no periodic tick), sends the provider's probe, and calls `restart` with
/// the reason. The provider restarts through the same path as a reconnect and logs the reason.
/// Dropping it stops it.
pub struct ScreenStreamWatchdog(Arc<Inner>);

impl ScreenStreamWatchdog {
    pub fn new(
        timing: ScreenStreamStallTiming,
        clock: SharedClock,
        probe: ScreenStreamProbe,
        restart: ScreenStreamRestart,
    ) -> Self {
        let policy = ScreenStreamStallPolicy::new(timing, clock.now());
        Self(Arc::new(Inner {
            clock,
            probe,
            restart,
            state: Mutex::new(State {
                policy,
                run: None,
                probe_task: None,
                stopped: false,
            }),
        }))
    }

    /// Starts watching; silence counts from now. Calling it again is a no-op. Needs a Tokio
    /// runtime.
    pub fn start(&self) {
        let now = self.0.clock.now();
        let mut state = self.0.state();
        if state.stopped || state.run.is_some() {
            return;
        }
        state.policy.reset(now);
        state.run = Some(OwnedTask::spawn(run(Arc::downgrade(&self.0))));
    }

    pub fn stop(&self) {
        let tasks = {
            let mut state = self.0.state();
            state.stopped = true;
            (state.run.take(), state.probe_task.take())
        };
        // Dropped outside the lock: that cancels them.
        drop(tasks);
    }

    /// A new stream generation (the provider restarted its source in place).
    pub fn reset(&self) {
        let now = self.0.clock.now();
        self.0.state().policy.reset(now);
    }

    pub fn note_frame(&self, evidence: FrameEvidence) {
        let now = self.0.clock.now();
        self.0.state().policy.note_frame(evidence, now);
    }
}
