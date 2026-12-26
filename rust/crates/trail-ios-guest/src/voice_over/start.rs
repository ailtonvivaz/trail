//! How Trail waits for a simulator's VoiceOver to come up after turning it on.
//!
//! Measured on iOS 27.2: the VoiceOver server answers 1.3–20 s after the setting flips, longer
//! on a loaded Mac, and a status read takes ~1.6 s while the server is not up yet. VoiceOver also
//! turns itself back off when it starts while the previous one is still going down, and a server
//! that answers right after the toggle can be that previous one, about to vanish. So VoiceOver is
//! turned on once and given one deadline: it is up when its server keeps answering for `hold`; a
//! setting read off twice in a row fell back off and is turned on again (never off first; one read
//! can lag the toggle); a server that answered and went away, or a helper that says it is stale,
//! leaves the helper tied to a dead VoiceOver, so the helper is replaced.

use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosSimulatorVoiceOverStatus {
    pub enabled: bool,
    /// The server answered through the helper.
    pub server: bool,
    /// The helper's connection belongs to a VoiceOver that has gone away.
    pub stale: bool,
}

/// What a start does to the device and how it sees time.
#[async_trait]
pub trait IosSimulatorVoiceOverStartActions: Send + Sync {
    async fn enable(&self) -> TrailResult<()>;
    async fn restart_helper(&self);
    async fn status(&self) -> TrailResult<IosSimulatorVoiceOverStatus>;
    async fn sleep(&self, duration: Duration);
    /// Monotonic time from any fixed origin.
    fn now(&self) -> Duration;
}

#[derive(Debug, Clone, Copy)]
pub struct IosSimulatorVoiceOverStart {
    /// The whole wait, from the toggle to a server that holds.
    pub deadline: Duration,
    /// How long the server must keep answering to count as up.
    pub hold: Duration,
    /// How long a VoiceOver that turned itself back off is left to finish going down before it is
    /// turned on again.
    pub settle: Duration,
    pub poll_interval: Duration,
}

impl Default for IosSimulatorVoiceOverStart {
    fn default() -> Self {
        Self {
            deadline: Duration::from_secs(30),
            hold: Duration::from_millis(1_500),
            settle: Duration::from_secs(3),
            poll_interval: Duration::from_millis(100),
        }
    }
}

/// What a start ended with, for the debug log.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IosSimulatorVoiceOverStartOutcome {
    pub started: bool,
    pub reads: usize,
    pub reenabled: usize,
    pub helper_restarts: usize,
    pub last: Option<IosSimulatorVoiceOverStatus>,
}

impl IosSimulatorVoiceOverStart {
    pub async fn run(
        &self,
        actions: &dyn IosSimulatorVoiceOverStartActions,
    ) -> TrailResult<IosSimulatorVoiceOverStartOutcome> {
        let end = actions.now() + self.deadline;
        let mut outcome = IosSimulatorVoiceOverStartOutcome::default();
        actions.enable().await?;
        // The helper's server connection is from before this VoiceOver started: always a fresh one.
        actions.restart_helper().await;
        let mut answering_since: Option<Duration> = None;
        let mut off_reads = 0;
        while actions.now() < end {
            let status = actions.status().await?;
            outcome.reads += 1;
            outcome.last = Some(status);
            if !status.enabled {
                answering_since = None;
                off_reads += 1;
                if off_reads < 2 {
                    actions.sleep(self.poll_interval).await;
                    continue;
                }
                // It turned itself back off: once it is down, turning it on again is enough.
                off_reads = 0;
                actions.sleep(self.settle).await;
                actions.enable().await?;
                actions.restart_helper().await;
                outcome.reenabled += 1;
                outcome.helper_restarts += 1;
                continue;
            }
            off_reads = 0;
            if status.server {
                let since = *answering_since.get_or_insert_with(|| actions.now());
                if actions.now().saturating_sub(since) >= self.hold {
                    outcome.started = true;
                    return Ok(outcome);
                }
            } else if answering_since.is_some() || status.stale {
                // The VoiceOver that answered went away; this helper stays tied to it.
                answering_since = None;
                actions.restart_helper().await;
                outcome.helper_restarts += 1;
                continue;
            }
            actions.sleep(self.poll_interval).await;
        }
        Ok(outcome)
    }
}
