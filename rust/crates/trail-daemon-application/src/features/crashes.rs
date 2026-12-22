//! Crash capture: watches the started devices this daemon owns, and tells an action that the
//! application it acts on crashed.

use std::collections::{BTreeSet, HashSet};
use std::future::Future;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_application::InstalledApplication;
use trail_base::{ContinuousRuntimeClock, DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_daemon_services::{
    DaemonCrashEvidenceProvider, DaemonCrashGuardedOutcome, DaemonCrashMonitor, DaemonCrashStore,
};
use trail_device::{DeviceDiscoverySnapshot, DeviceObservedState};
use trail_diagnostics::CrashAssemblerConfiguration;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};

use crate::DaemonFeature;

static LOG: Logger = Logger::new(Area::Daemon, "crashes");

pub(crate) struct Crashes {
    /// `None` on a host where no platform watches crashes.
    monitor: Option<DaemonCrashMonitor>,
    started: Mutex<HashSet<DeviceId>>,
}

impl Crashes {
    pub(crate) fn new(
        providers: Vec<DaemonCrashEvidenceProvider>,
        product_data_directory: &Path,
        runtime: &Arc<DaemonRuntimeService>,
    ) -> Self {
        let monitor = (!providers.is_empty()).then(|| {
            let lookup = runtime.clone();
            let generations = runtime.clone();
            DaemonCrashMonitor::with(
                DaemonCrashStore::new(product_data_directory.join("crashes")),
                providers,
                Arc::new(move |device_id| Box::pin(installed_applications(lookup.clone(), device_id))),
                CrashAssemblerConfiguration::default(),
                std::time::SystemTime::now,
                Arc::new(ContinuousRuntimeClock),
                Some(Arc::new(move |device_id| generations.session_generations(&device_id))),
            )
        });
        Self { monitor, started: Mutex::default() }
    }

    pub(crate) fn monitor(&self) -> Option<&DaemonCrashMonitor> {
        self.monitor.as_ref()
    }

    /// Deletes what is too old, now and from then on.
    pub(crate) fn start_expiry(&self) {
        if let Some(monitor) = &self.monitor {
            monitor.start_expiry();
        }
    }

    /// Watches the devices that are both started and owned by this daemon, and no other.
    pub(crate) fn watch_owned(&self, owned: &BTreeSet<DeviceId>) {
        if let Some(monitor) = &self.monitor {
            let devices = self.started().iter().filter(|id| owned.contains(*id)).cloned().collect();
            monitor.watch_only(&devices);
        }
    }

    /// Runs `operation`, which ends the applications of the device, without reading that as a crash.
    pub(crate) async fn expecting_device_exit<T>(
        &self,
        device_id: &DeviceId,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        DaemonCrashMonitor::expecting_device_exit(self.monitor(), device_id, operation).await
    }

    /// The same for one application; `None` is any application of the device.
    pub(crate) async fn expecting_exit<T>(
        &self,
        device_id: &DeviceId,
        application_id: Option<&str>,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        match &self.monitor {
            Some(monitor) => monitor.expecting_exit(device_id, application_id, operation).await,
            None => operation.await,
        }
    }

    /// Runs `operation` on the application `scope` names, failing it as a crash when that
    /// application died under it.
    pub(crate) async fn guard<T: DaemonCrashGuardedOutcome>(
        &self,
        device_id: &DeviceId,
        scope: impl FnOnce() -> Option<String>,
        reopens_application: bool,
        operation: impl Future<Output = TrailResult<T>>,
    ) -> TrailResult<T> {
        match &self.monitor {
            Some(monitor) => monitor.guard_action(device_id, scope().as_deref(), reopens_application, operation).await,
            None => operation.await,
        }
    }

    /// The monitor, for the calls a host without crash capture refuses.
    pub(crate) fn require_monitor(&self) -> TrailResult<&DaemonCrashMonitor> {
        self.monitor().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "Crash capture is not available on this host.")
        })
    }

    fn started(&self) -> MutexGuard<'_, HashSet<DeviceId>> {
        self.started.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[async_trait]
impl DaemonFeature for Crashes {
    async fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        *self.started() = snapshot
            .devices
            .iter()
            .filter(|device| device.observed_state == DeviceObservedState::Started)
            .map(|device| device.device_id.clone())
            .collect();
    }

    async fn shutdown(&self) {
        if let Some(monitor) = &self.monitor {
            monitor.shutdown();
        }
    }
}

async fn installed_applications(runtime: Arc<DaemonRuntimeService>, device_id: DeviceId) -> Vec<InstalledApplication> {
    let list = async {
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Daemon,
            "traild-crash-capture",
            "crash-capture.applications",
            uuid::Uuid::new_v4().to_string(),
            None,
        )?;
        runtime.list_applications(&device_id, &owner).await
    };
    match list.await {
        Ok(list) => list.applications,
        Err(error) => {
            LOG.debug(
                "Crash capture has no application list",
                &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
            );
            Vec::new()
        }
    }
}
