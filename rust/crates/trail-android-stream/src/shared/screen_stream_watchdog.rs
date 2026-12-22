//! Runs `ScreenStreamStallPolicy` on a `RuntimeClock` for one provider's stream: sleeps until the
//! policy's next instant (no periodic tick), sends the provider's probe, and calls `restart` with
//! the reason. The provider restarts through the same path as a reconnect and logs the reason.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::future::BoxFuture;
use trail_base::{OwnedTask, SharedClock};
use trail_runtime::{
    FrameEvidence, ProbeVerdict, ScreenStreamStallAction, ScreenStreamStallPolicy, ScreenStreamStallReason,
    ScreenStreamStallTiming,
};

/// The provider's cheap probe. A direct comparison returns its verdict; a probe whose answer
/// arrives as frames (a keyframe request) returns `None` and the provider reports those frames
/// through `note_frame`. A failing probe logs its own cause and returns `None`: an unanswered
/// probe restarts the stream after the policy's timeout.
pub type ScreenStreamProbe = Arc<dyn Fn() -> BoxFuture<'static, Option<ProbeVerdict>> + Send + Sync>;
pub type ScreenStreamRestart = Arc<dyn Fn(ScreenStreamStallReason) + Send + Sync>;

/// The reason as the debug log names it.
pub fn stall_reason_name(reason: ScreenStreamStallReason) -> &'static str {
    match reason {
        ScreenStreamStallReason::ProbeUnanswered => "probeUnanswered",
        ScreenStreamStallReason::ScreenDiffers => "screenDiffers",
    }
}

struct State {
    policy: ScreenStreamStallPolicy,
    run: Option<OwnedTask<()>>,
    probe: Option<OwnedTask<()>>,
    stopped: bool,
}

struct Inner {
    clock: SharedClock,
    probe: ScreenStreamProbe,
    restart: ScreenStreamRestart,
    state: Mutex<State>,
}

pub struct ScreenStreamWatchdog {
    inner: Arc<Inner>,
}

impl ScreenStreamWatchdog {
    pub fn new(
        timing: ScreenStreamStallTiming,
        clock: SharedClock,
        probe: ScreenStreamProbe,
        restart: ScreenStreamRestart,
    ) -> Self {
        let policy = ScreenStreamStallPolicy::new(timing, clock.now());
        let state = State { policy, run: None, probe: None, stopped: false };
        Self { inner: Arc::new(Inner { clock, probe, restart, state: Mutex::new(state) }) }
    }

    /// Starts watching; silence counts from now. Calling it again is a no-op.
    pub fn start(&self) {
        let now = self.inner.clock.now();
        let mut state = self.inner.lock();
        if state.stopped || state.run.is_some() {
            return;
        }
        state.policy.reset(now);
        let inner = Arc::downgrade(&self.inner);
        let clock = self.inner.clock.clone();
        state.run = Some(OwnedTask::spawn(async move {
            loop {
                let now = clock.now();
                let deadline = {
                    let Some(inner) = inner.upgrade() else { return };
                    let state = inner.lock();
                    if state.stopped {
                        return;
                    }
                    state.policy.next_evaluation(now)
                };
                clock.sleep_until(deadline).await;
                let Some(inner) = inner.upgrade() else { return };
                inner.step();
            }
        }));
    }

    pub fn stop(&self) {
        let tasks = {
            let mut state = self.inner.lock();
            state.stopped = true;
            (state.run.take(), state.probe.take())
        };
        drop(tasks);
    }

    /// A new stream generation (the provider restarted its source in place).
    pub fn reset(&self) {
        let now = self.inner.clock.now();
        self.inner.lock().policy.reset(now);
    }

    pub fn note_frame(&self, evidence: FrameEvidence) {
        let now = self.inner.clock.now();
        self.inner.lock().policy.note_frame(evidence, now);
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn step(self: &Arc<Self>) {
        let now = self.clock.now();
        let action = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            state.policy.evaluate(now)
        };
        match action {
            ScreenStreamStallAction::None => {}
            ScreenStreamStallAction::Restart(reason) => (self.restart)(reason),
            ScreenStreamStallAction::Probe => {
                let inner = self.clone();
                let task = OwnedTask::spawn(async move {
                    let Some(verdict) = (inner.probe)().await else { return };
                    let answered_at = inner.clock.now();
                    inner.lock().policy.note_probe_verdict(verdict, answered_at);
                    // Run in a task of its own: a restart may stop this watchdog, which would
                    // cancel the probe task in the middle of the callback.
                    let next = inner.clone();
                    tokio::spawn(async move { next.step() });
                });
                let mut state = self.lock();
                if !state.stopped {
                    state.probe = Some(task);
                }
            }
        }
    }
}

impl Drop for ScreenStreamWatchdog {
    fn drop(&mut self) {
        self.stop();
    }
}
