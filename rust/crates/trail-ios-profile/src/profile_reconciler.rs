use std::collections::BTreeSet;
use std::time::Duration;

use trail_device::{SimulatorProfileCondition, SimulatorProfilePhase, SimulatorProfileState};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::SimulatorLaunchdControl;

/// Checks what Trail asked for against what the guest did, and finishes the job where it can.
///
/// Two things go wrong on their own. The first-boot setup rewrites some override entries back to
/// enabled, so a label Trail disabled can come up anyway. And a job can stay alive after being
/// disabled, because disabling only keeps it from being loaded again. The first is reported; the
/// second is chased with a bounded number of `bootout` calls and then reported too.
///
/// A device that does not match what was asked is `ineffective`, with the list. It is never
/// reported slim.
pub struct SimulatorProfileReconciler {
    control: SimulatorLaunchdControl,
    bootout_attempts: usize,
    settle: Vec<Duration>,
}

impl SimulatorProfileReconciler {
    pub const DEFAULT_BOOTOUT_ATTEMPTS: usize = 2;
    /// How long a job gets to exit before it is read again, per attempt. A job just booted out is
    /// still listed while it shuts down (chronod takes about a second), and reading it at once
    /// calls a job that is leaving one that disobeyed.
    pub const DEFAULT_SETTLE: [Duration; 2] = [Duration::from_millis(500), Duration::from_millis(1500)];

    pub fn new(control: SimulatorLaunchdControl) -> Self {
        Self { control, bootout_attempts: Self::DEFAULT_BOOTOUT_ATTEMPTS, settle: Self::DEFAULT_SETTLE.to_vec() }
    }

    #[must_use]
    pub fn bootout_attempts(mut self, attempts: usize) -> Self {
        self.bootout_attempts = attempts;
        self
    }

    #[must_use]
    pub fn settle(mut self, settle: Vec<Duration>) -> Self {
        self.settle = settle;
        self
    }

    pub async fn reconcile(
        &self,
        desired_disabled: &BTreeSet<String>,
        phase: SimulatorProfilePhase,
        missing_in_runtime: Vec<String>,
        catalog_version: i64,
        runtime_build: &str,
    ) -> SimulatorProfileState {
        let mut state = SimulatorProfileState {
            missing_in_runtime,
            catalog_version,
            runtime_build: runtime_build.to_owned(),
            ..SimulatorProfileState::new(SimulatorProfileCondition::Stock)
        };
        if desired_disabled.is_empty() {
            return state;
        }
        state.phase = Some(phase);
        state.desired_disabled = desired_disabled.iter().cloned().collect();

        // Two crossings; the guest answers both of them independently.
        let read = tokio::try_join!(self.control.disabled_labels(), self.control.running_labels());
        let (store_view, mut running) = match read {
            Ok(views) => views,
            Err(error) => {
                LOG.debug(
                    "Could not read the guest's launchd view; reporting the profile as ineffective",
                    &[("udid", LogValue::id(&self.control.udid)), ("cause", LogValue::error(&error))],
                );
                state.condition = SimulatorProfileCondition::Ineffective;
                return state;
            }
        };

        // In a live slim nothing was written, so the store says nothing about these labels; the
        // only proof there is the absence of a process.
        let lost: BTreeSet<String> = if phase == SimulatorProfilePhase::Boot {
            desired_disabled.difference(&store_view).cloned().collect()
        } else {
            BTreeSet::new()
        };

        let still = |running: &BTreeSet<String>| -> Vec<String> {
            desired_disabled.intersection(running).cloned().collect()
        };
        let mut still_running = still(&running);
        let mut attempt = 0;
        while !still_running.is_empty() && attempt < self.bootout_attempts {
            attempt += 1;
            let outcome = self.control.bootout(&still_running).await;
            LOG.debug(
                "Chased disabled jobs that were still alive",
                &[
                    ("jobs", LogValue::public(still_running.len())),
                    ("udid", LogValue::id(&self.control.udid)),
                    ("attempt", LogValue::public(attempt)),
                    ("bootedOut", LogValue::public(outcome.succeeded.len())),
                ],
            );
            if let Some(&settle) = self.settle.get(attempt - 1).or_else(|| self.settle.last())
                && !settle.is_zero()
            {
                tokio::time::sleep(settle).await;
            }
            match self.control.running_labels().await {
                Ok(refreshed) => running = refreshed,
                Err(error) => {
                    LOG.debug(
                        "Could not read the running jobs again",
                        &[("udid", LogValue::id(&self.control.udid)), ("cause", LogValue::error(&error))],
                    );
                    break;
                }
            }
            still_running = still(&running);
        }

        state.effective_disabled = desired_disabled
            .iter()
            .filter(|label| !lost.contains(*label) && !still_running.contains(label))
            .cloned()
            .collect();
        state.condition = if lost.is_empty() && still_running.is_empty() {
            SimulatorProfileCondition::Slim
        } else {
            SimulatorProfileCondition::Ineffective
        };
        state.lost = lost.into_iter().collect();
        state.running_but_disabled = still_running;
        state
    }
}
