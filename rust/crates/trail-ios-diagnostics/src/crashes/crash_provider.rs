//! The watcher and the reports as the platform's crash evidence.

use std::sync::Arc;

use async_trait::async_trait;
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{Buffering, DeviceNamespace, Termination, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_diagnostics::{
    CrashEvidenceProvider, CrashEvidenceSubscription, CrashSystemReport, CrashWatchTarget, Subscription,
};
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::LogValue;

use super::crash_watcher::CrashWatcher;
use super::log_signals::LogSignals;
use super::{CRASH_LOG_PREDICATE, LOG};
use crate::IosSimulatorDiagnosticsProvider;

const BUFFERED_EVIDENCE: usize = 256;

struct Watch {
    stop: CancellationToken,
    tasks: Mutex<Vec<JoinHandle<()>>>,
}

impl Watch {
    async fn close(&self) {
        self.stop.cancel();
        // Held while waiting, so a second close returns only once the tasks are gone too.
        let mut tasks = self.tasks.lock().await;
        for task in tasks.drain(..) {
            if let Err(error) = task.await {
                LOG.debug("A crash watch task failed", &[("cause", LogValue::error(&error))]);
            }
        }
    }
}

#[async_trait]
impl<S: Send + Sync + 'static> CrashEvidenceProvider<S> for IosSimulatorDiagnosticsProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn watch(&self, target: &CrashWatchTarget<S>) -> TrailResult<CrashEvidenceSubscription> {
        self.require_crash_device(&target.device_id)?;
        let udid = target.device_id.native_identifier().to_owned();
        let command = SimulatorCommand::new(
            &self.configuration.xcrun_path,
            ["simctl", "spawn", &udid, "log", "stream", "--style", "ndjson", "--predicate", CRASH_LOG_PREDICATE],
        );
        let (output, events) = event_stream(Buffering::Oldest(BUFFERED_EVIDENCE));
        let stop = CancellationToken::new();
        let cancelled = stop.clone();
        output.on_termination(move |termination| {
            if termination == Termination::Cancelled {
                cancelled.cancel();
            }
        });
        let watcher =
            CrashWatcher::arm(udid, target.applications.clone(), self.reports.clone(), output.clone()).await?;
        let signals = LogSignals {
            follower: self.log_follower.clone(),
            command,
            maximum_line_bytes: self.maximum_log_line_bytes(),
            processes: watcher.processes(),
            output,
        };
        let tasks = vec![tokio::spawn(watcher.run(stop.clone())), tokio::spawn(signals.run(stop.clone()))];
        let watch = Arc::new(Watch { stop, tasks: Mutex::new(tasks) });
        Ok(Subscription::new(events, move || {
            let watch = watch.clone();
            async move { watch.close().await }
        }))
    }

    async fn history(&self, target: &CrashWatchTarget<S>) -> TrailResult<Vec<CrashSystemReport>> {
        self.require_crash_device(&target.device_id)?;
        let (scanner, udid) = (self.reports.clone(), target.device_id.native_identifier().to_owned());
        tokio::task::spawn_blocking(move || scanner.reports(&udid)).await.map_err(|error| {
            LOG.debug("Could not read the crash reports", &[("cause", LogValue::error(&error))]);
            TrailError::new(TrailErrorCode::Internal, "The crash reports could not be read.")
        })
    }
}
