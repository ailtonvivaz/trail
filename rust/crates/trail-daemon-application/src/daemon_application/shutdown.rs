//! Putting the daemon down in order.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared, join, join_all};
use tokio::sync::watch;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::{DaemonShutdownStage, SessionHoldReleaseReason};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{CleanupFailure, RuntimeShutdownReport, SessionClientKind};

use super::{DaemonApplication, DaemonLifecyclePhase, OBSERVER_CLIENT_INSTANCE_ID};
use crate::{DeviceOccupant, ShutdownStage};

static LOG: Logger = Logger::new(Area::Daemon, "shutdown");

/// The Runtime bounds each Session and adapter teardown itself; the outer bound only covers the
/// sum, so it allows several stages' worth.
const RUNTIME_STAGE_TIMEOUTS: u32 = 3;

#[derive(Debug, Clone, PartialEq)]
pub struct DaemonShutdownResult {
    pub daemon_boot_id: String,
    pub runtime_report: RuntimeShutdownReport,
}

type Running = Shared<BoxFuture<'static, DaemonShutdownResult>>;

/// Counts work that may finish on another task or be cancelled at any await. Register a child
/// before releasing its parent's permit so replacement can never see a gap between them.
#[derive(Default)]
pub(crate) struct DaemonWork(Arc<AtomicUsize>);

impl DaemonWork {
    pub(crate) fn track(&self) -> DaemonWorkPermit {
        self.0.fetch_add(1, Ordering::Relaxed);
        DaemonWorkPermit(self.0.clone())
    }

    pub(crate) fn is_active(&self) -> bool {
        self.0.load(Ordering::Acquire) != 0
    }
}

/// Keeps an admitted request or connection safe from automatic replacement until it finishes.
#[must_use]
pub struct DaemonWorkPermit(Arc<AtomicUsize>);

impl Drop for DaemonWorkPermit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Release);
    }
}

pub(super) struct Shutdown {
    stage_timeout: Duration,
    running: Mutex<Option<Running>>,
    work: DaemonWork,
    phase: watch::Sender<DaemonLifecyclePhase>,
}

impl Shutdown {
    pub(super) fn new(stage_timeout: Duration) -> Self {
        Self {
            stage_timeout,
            running: Mutex::default(),
            work: DaemonWork::default(),
            phase: watch::Sender::new(DaemonLifecyclePhase::Accepting),
        }
    }

    pub(super) fn phase(&self) -> DaemonLifecyclePhase {
        *self.phase.borrow()
    }

    fn running(&self) -> MutexGuard<'_, Option<Running>> {
        self.running.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl DaemonApplication {
    /// Starting work and deciding to retire share one lock. Finishing never takes that lock, even
    /// if cancellation drops the permit inside a feature. A background job must register with its
    /// feature before the request that starts it releases its permit.
    pub fn admit_work(&self) -> TrailResult<DaemonWorkPermit> {
        let _running = self.shutdown.running();
        self.require_admission()?;
        Ok(self.shutdown.work.track())
    }

    /// Counts work the daemon owes itself, which goes on while it stops. Requests use `admit_work`.
    pub(super) fn track_work(&self) -> DaemonWorkPermit {
        self.shutdown.work.track()
    }

    /// Reserves an idle daemon for replacement and closes admission in the same critical section.
    /// A refusal leaves the daemon accepting work. Concurrent stops join the same shutdown.
    pub fn retire_if_idle(&self) -> TrailResult<Shared<BoxFuture<'static, DaemonShutdownResult>>> {
        let mut running = self.shutdown.running();
        if running.is_none() && self.has_active_work() {
            return Err(TrailError::new(
                TrailErrorCode::DaemonUnavailable,
                "Trail is busy. Wait for active work to finish and try again.",
            )
            .detail("reason", "daemon_busy"));
        }
        Ok(self.start_shutdown(&mut running))
    }

    fn has_active_work(&self) -> bool {
        self.shutdown.work.is_active()
            || self.occupants.has_connections()
            || self.features.iter().any(|feature| feature.blocks_retirement())
            || !self.runtime.devices_in_use().is_empty()
            // Stopping the daemon ends every app instance and deletes its data. One that already
            // failed to clean up does not count: the next daemon retries that when it starts.
            || self
                .runtime
                .instances()
                .list()
                .iter()
                .any(|instance| instance.state != trail_instance::InstanceState::CleanupRequired)
            || self.runtime.has_device_control_holders()
            || self.runtime.session_snapshots().iter().any(|session| {
                !session.claims.is_empty()
                    || session.owners.iter().any(|owner| {
                        owner.client_kind != SessionClientKind::Daemon
                            || owner.client_instance_id != OBSERVER_CLIENT_INSTANCE_ID
                    })
            })
    }

    /// Stops admitting work and puts everything down, once: every caller awaits the same result.
    /// The work runs to its end whether or not somebody waits.
    pub fn begin_shutdown(&self) -> Shared<BoxFuture<'static, DaemonShutdownResult>> {
        self.start_shutdown(&mut self.shutdown.running())
    }

    fn start_shutdown(&self, running: &mut Option<Running>) -> Running {
        if let Some(running) = running.as_ref() {
            return running.clone();
        }
        self.shutdown.phase.send_replace(DaemonLifecyclePhase::Draining);
        let occupants = self.occupants.drain();
        drop(self.device_follow().take());
        self.sound_outputs.stop_following();
        let boot_id = self.daemon_boot_id().to_owned();
        let unfinished = DaemonShutdownResult {
            daemon_boot_id: boot_id,
            runtime_report: RuntimeShutdownReport { cleanup_failures: vec![runtime_deadline_failure()] },
        };
        let started = match self.me.upgrade() {
            Some(application) => tokio::spawn(async move { application.put_down(occupants).await })
                // The task fails only when the process is already going away.
                .map(move |finished| finished.unwrap_or(unfinished))
                .boxed()
                .shared(),
            None => futures_util::future::ready(unfinished).boxed().shared(),
        };
        *running = Some(started.clone());
        started
    }

    /// Returns once an accepted shutdown has drained the Runtime (whoever requested it).
    pub async fn wait_until_shutdown_finished(&self) {
        let mut phase = self.shutdown.phase.subscribe();
        // Fails only when the sender is gone, which this application owns.
        let _stopped = phase.wait_for(|phase| *phase == DaemonLifecyclePhase::Stopped).await;
    }

    /// Finishes microphone events before closing videos. Closing connections releases the leases
    /// the Runtime then tears down. Each stage is bounded, so one close that never resumes cannot
    /// keep the process alive with its listener already gone.
    async fn put_down(&self, occupants: Vec<std::sync::Arc<dyn DeviceOccupant>>) -> DaemonShutdownResult {
        LOG.info("Daemon shutdown started", &[]);
        let timeout = self.shutdown.stage_timeout;
        let mut occupants = Some(occupants);
        for stage in ShutdownStage::ALL {
            let features: Vec<_> =
                self.features.iter().filter(|feature| feature.shutdown_stage() == stage).cloned().collect();
            let features = async move { join_all(features.iter().map(|feature| feature.shutdown())).await };
            let connections = if stage == ShutdownStage::Connections { occupants.take() } else { None };
            let device_drivers = connections.is_some().then(|| self.device_drivers.clone());
            let connections = async move {
                let closing = connections.unwrap_or_default();
                join_all(closing.iter().map(|occupant| occupant.end(SessionHoldReleaseReason::DaemonShutdown))).await;
                if let Some(device_drivers) = device_drivers {
                    device_drivers.stop();
                }
            };
            DaemonShutdownStage::run(
                stage.name(),
                timeout * stage.timeouts(),
                &self.stream_clock,
                &LOG,
                join(connections, features),
            )
            .await;
        }
        let runtime = self.runtime.clone();
        let report = DaemonShutdownStage::run(
            "runtime",
            timeout * RUNTIME_STAGE_TIMEOUTS,
            &self.stream_clock,
            &LOG,
            async move { runtime.shutdown().await },
        )
        .await
        .unwrap_or_else(|| RuntimeShutdownReport { cleanup_failures: vec![runtime_deadline_failure()] });
        LOG.info("Daemon shutdown finished", &[("cleanup.failures", LogValue::public(report.cleanup_failures.len()))]);
        self.shutdown.phase.send_replace(DaemonLifecyclePhase::Stopped);
        DaemonShutdownResult { daemon_boot_id: self.daemon_boot_id().to_owned(), runtime_report: report }
    }
}

fn runtime_deadline_failure() -> CleanupFailure {
    CleanupFailure {
        resource: "runtime".to_owned(),
        code: TrailErrorCode::Timeout,
        message: "Runtime shutdown exceeded the daemon's deadline.".to_owned(),
    }
}
