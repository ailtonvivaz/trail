//! Idempotent reverse-order cleanup for one Android Runner generation.

use std::path::PathBuf;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_android_stream::AndroidScreenStreamHubbing;
use trail_base::{OwnedTask, TrailErrorCode};
use trail_runtime::{CleanupFailure, GenerationToken, SessionTeardownReport};

use crate::connection::AndroidRunnerRecoverableConnection;
use crate::generation_state::AndroidRunnerGenerationState;
use crate::memoized_task::MemoizedTeardown;
use crate::process_supervisor::AndroidRunnerProcessSupervisor;

type HostResourceClose = Box<dyn FnOnce() -> Pin<Box<dyn Future<Output = ()> + Send>> + Send>;

/// Held while the watcher is cancelled and awaited, so every teardown waits for it to settle.
type UnlockWatcher = Arc<tokio::sync::Mutex<Option<OwnedTask<()>>>>;

#[derive(Default)]
struct Attached {
    connection: Option<Arc<dyn AndroidRunnerRecoverableConnection>>,
    stream_hub: Option<Arc<dyn AndroidScreenStreamHubbing>>,
    unlock_watcher: Option<UnlockWatcher>,
    /// A host-side resource of the generation the screen stream rides on (the Emulator's gRPC
    /// connection); closed after the stream, before the Runner.
    host_resource_close: Option<HostResourceClose>,
    cleanup: Option<MemoizedTeardown>,
}

struct Inner {
    adb_path: PathBuf,
    serial: String,
    token: GenerationToken,
    process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    state: Arc<AndroidRunnerGenerationState>,
    timeout: Duration,
    attached: Mutex<Attached>,
}

pub struct AndroidRunnerSessionCleanup {
    inner: Arc<Inner>,
}

async fn settle(watcher: Option<UnlockWatcher>) {
    let Some(watcher) = watcher else { return };
    let mut watcher = watcher.lock().await;
    if let Some(task) = watcher.as_mut() {
        task.cancel();
        // A cancelled watcher has no value; only that it ended matters.
        let _ = task.value().await;
    }
    *watcher = None;
}

fn proven() -> SessionTeardownReport {
    SessionTeardownReport::clean()
}

fn combined(reports: [SessionTeardownReport; 3]) -> SessionTeardownReport {
    let proven = reports.iter().all(|report| report.resource_absence_proven);
    SessionTeardownReport::new(proven, reports.into_iter().flat_map(|report| report.failures).collect())
}

impl Inner {
    fn attached(&self) -> MutexGuard<'_, Attached> {
        self.attached.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn stop_process_and_prove_absence(&self, guest_serial: Option<&str>) -> SessionTeardownReport {
        let absence = self
            .process_supervisor
            .stop_and_prove_absence(&self.adb_path, &self.serial, guest_serial, self.timeout)
            .await;
        match absence {
            Ok(absence) => {
                let mut failures = Vec::new();
                if !absence.guest_process_absent {
                    failures.push(CleanupFailure::new(
                        "android-runner-guest-process",
                        TrailErrorCode::RunnerUnavailable,
                        "The Android Runner guest process could not be stopped.",
                    ));
                }
                SessionTeardownReport::new(absence.resource_absence_proven(), failures)
            }
            Err(error) => SessionTeardownReport::new(
                false,
                vec![CleanupFailure::new(
                    "android-runner-process",
                    TrailErrorCode::HostTransportUnavailable,
                    error.diagnostic().message.clone(),
                )],
            ),
        }
    }

    async fn settle_reservation(&self, report: &SessionTeardownReport) {
        if report.resource_absence_proven {
            self.state.release(&self.token);
        } else {
            self.state.mark_teardown_unproven(&self.token);
        }
    }
}

impl AndroidRunnerSessionCleanup {
    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        token: GenerationToken,
        process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
        state: Arc<AndroidRunnerGenerationState>,
        timeout: Duration,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                adb_path: adb_path.into(),
                serial: serial.into(),
                token,
                process_supervisor,
                state,
                timeout,
                attached: Mutex::default(),
            }),
        }
    }

    pub fn attach_connection(&self, connection: Arc<dyn AndroidRunnerRecoverableConnection>) -> bool {
        let mut attached = self.inner.attached();
        if attached.cleanup.is_some() || attached.connection.is_some() {
            return false;
        }
        attached.connection = Some(connection);
        true
    }

    pub fn attach_stream_hub(&self, stream_hub: Arc<dyn AndroidScreenStreamHubbing>) -> bool {
        let mut attached = self.inner.attached();
        if attached.cleanup.is_some() || attached.stream_hub.is_some() {
            return false;
        }
        attached.stream_hub = Some(stream_hub);
        true
    }

    /// A host-side resource the generation's screen stream rides on (the Emulator's gRPC
    /// connection). Cleanup closes it after the stream has shut down.
    pub fn attach_host_resource<F>(&self, close: impl FnOnce() -> F + Send + 'static) -> bool
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let mut attached = self.inner.attached();
        if attached.cleanup.is_some() || attached.host_resource_close.is_some() {
            return false;
        }
        attached.host_resource_close = Some(Box::new(move || Box::pin(close())));
        true
    }

    /// The task that waits for a locked device to be unlocked and then starts the Runner. Cleanup
    /// cancels and awaits it first, so a Runner it starts is either attached here (and shut down)
    /// or retired by the absence proof that follows.
    pub fn attach_unlock_watcher(&self, watcher: OwnedTask<()>) -> bool {
        let mut attached = self.inner.attached();
        if attached.cleanup.is_some() || attached.unlock_watcher.is_some() {
            return false;
        }
        attached.unlock_watcher = Some(Arc::new(tokio::sync::Mutex::new(Some(watcher))));
        true
    }

    /// Ends the generation's Runner before the device reboots inside the Session (the reboot would
    /// end it anyway): cancels the unlock watcher, shuts the Runner down and proves its process
    /// absent. The stream hub and the Emulator connection stay; afterwards a new Runner and unlock
    /// watcher can be attached.
    pub async fn release_runner(&self) -> SessionTeardownReport {
        let watcher = {
            let attached = self.inner.attached();
            if attached.cleanup.is_some() {
                return SessionTeardownReport::new(
                    false,
                    vec![CleanupFailure::new(
                        "android-runner-process",
                        TrailErrorCode::RunnerUnavailable,
                        "The Android Session is shutting down.",
                    )],
                );
            }
            attached.unlock_watcher.clone()
        };
        settle(watcher).await;
        let released = {
            let mut attached = self.inner.attached();
            attached.unlock_watcher = None;
            attached.connection.take()
        };
        let connection_report = match released {
            Some(connection) => connection.shutdown().await,
            None => proven(),
        };
        let process_report = self.inner.stop_process_and_prove_absence(None).await;
        combined([proven(), connection_report, process_report])
    }

    pub async fn run(&self) -> SessionTeardownReport {
        let report = {
            let mut attached = self.inner.attached();
            if let Some(cleanup) = &attached.cleanup {
                cleanup.report()
            } else {
                let watcher = attached.unlock_watcher.clone();
                let stream_hub = attached.stream_hub.clone();
                let host_resource_close = attached.host_resource_close.take();
                let inner = self.inner.clone();
                let cleanup = MemoizedTeardown::start(async move {
                    settle(watcher).await;
                    // Read after the watcher settled: a Runner it attached is shut down here.
                    let connection = inner.attached().connection.clone();
                    let stream_report = match stream_hub {
                        Some(stream_hub) => stream_hub.shutdown().await,
                        None => proven(),
                    };
                    // Host-side only (an HTTP/2 connection to the Emulator): nothing in the guest
                    // to prove.
                    if let Some(close) = host_resource_close {
                        close().await;
                    }
                    let connection_report = match connection {
                        Some(connection) => connection.shutdown().await,
                        None => proven(),
                    };
                    let process_report = inner.stop_process_and_prove_absence(None).await;
                    let report = combined([stream_report, connection_report, process_report]);
                    inner.settle_reservation(&report).await;
                    report
                });
                let report = cleanup.report();
                attached.cleanup = Some(cleanup);
                report
            }
        };
        report.await
    }

    /// `guest_serial` carries the adb guest commands over another route of the same-boot device
    /// when the generation's own serial is gone; the host-side process stays keyed by the serial.
    pub async fn recover(&self, guest_serial: Option<String>) -> SessionTeardownReport {
        let watcher = self.inner.attached().unlock_watcher.clone();
        settle(watcher).await;
        let (stream_hub, connection) = {
            let attached = self.inner.attached();
            (attached.stream_hub.clone(), attached.connection.clone())
        };
        let stream_report = match stream_hub {
            Some(stream_hub) => stream_hub.recover_absence(guest_serial.clone()).await,
            None => proven(),
        };
        let connection_report = match connection {
            Some(connection) => connection.recover_absence().await,
            None => proven(),
        };
        let process_report = self.inner.stop_process_and_prove_absence(guest_serial.as_deref()).await;
        let report = combined([stream_report, connection_report, process_report]);
        self.inner.settle_reservation(&report).await;
        report
    }
}
