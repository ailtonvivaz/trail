//! The one place the CLI, the MCP server and the Desktop reach for a Simulator's profile.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{
    ChangeSignal, DeviceId, DeviceNamespace, EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult,
    merged_signals,
};
use trail_device::{
    SimulatorFeatureId, SimulatorHomeLayoutChange, SimulatorProfileCatalogSummary, SimulatorProfileConfiguring,
    SimulatorProfileMeasurement, SimulatorProfileOperating, SimulatorProfileState,
};
use trail_diagnostics::{ProcessExitWatcher, ProcessExitWatching};
use trail_wire::DaemonSimulatorProfileReport;

/// Config lives in the store and needs no device; the live half (unloading a profile's jobs,
/// turning a feature on, putting everything back) belongs to the platform that has it. A host or a
/// device without that platform answers `stock` out loud rather than pretending.
pub struct DaemonSimulatorProfileController {
    store: Arc<dyn SimulatorProfileConfiguring>,
    operations: Option<Arc<dyn SimulatorProfileOperating>>,
    change_signal: ChangeSignal<DeviceId>,
    clock: SharedClock,
    /// One exit watcher per device; its watched set is replaced by every read.
    exits: Mutex<HashMap<DeviceId, Arc<ProcessExitWatcher>>>,
}

/// Tells who follows a profile that it may have changed, however the change ended.
struct Changed<'a> {
    signal: &'a ChangeSignal<DeviceId>,
    device_id: Option<&'a DeviceId>,
}

impl Drop for Changed<'_> {
    fn drop(&mut self) {
        match self.device_id {
            Some(device_id) => self.signal.notify(device_id),
            None => self.signal.notify_all(),
        }
    }
}

fn unsupported_platform() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "Simulator profiles are an iOS Simulator capability of this host.",
    )
    .detail("reason", "ios_simulator_only")
}

impl DaemonSimulatorProfileController {
    pub fn new(
        store: Arc<dyn SimulatorProfileConfiguring>,
        operations: Option<Arc<dyn SimulatorProfileOperating>>,
        clock: SharedClock,
    ) -> Self {
        Self { store, operations, change_signal: ChangeSignal::new(), clock, exits: Mutex::default() }
    }

    /// Signals after every change made through this controller (the `simulatorServices` topic reads
    /// again on it) and when a job the profile keeps off exits by itself: the processes of the last
    /// read are watched. The device booting or shutting down has no signal here.
    pub fn changes(&self, device_id: &DeviceId) -> EventStream<()> {
        merged_signals(vec![
            self.change_signal.changes(Some(device_id.clone())),
            self.exit_watcher(device_id).changes(),
        ])
    }

    fn exit_watcher(&self, device_id: &DeviceId) -> Arc<ProcessExitWatcher> {
        let mut watchers = self.exits.lock().unwrap_or_else(PoisonError::into_inner);
        let created = || {
            let label = format!("simulator-services.{}", device_id.native_identifier());
            Arc::new(ProcessExitWatcher::new(label, self.clock.clone()))
        };
        watchers.entry(device_id.clone()).or_insert_with(created).clone()
    }

    fn changed<'a>(&'a self, device_id: Option<&'a DeviceId>) -> Changed<'a> {
        Changed { signal: &self.change_signal, device_id }
    }

    fn operations(&self) -> TrailResult<&Arc<dyn SimulatorProfileOperating>> {
        self.operations.as_ref().ok_or_else(unsupported_platform)
    }

    pub async fn catalog(&self) -> TrailResult<SimulatorProfileCatalogSummary> {
        self.operations()?.simulator_profile_catalog().await.ok_or_else(unsupported_platform)
    }

    /// The report, plus what the bundle of `bundle_id` declares.
    pub async fn report_with_application(
        &self,
        device_id: Option<&DeviceId>,
        bundle_id: Option<&str>,
    ) -> TrailResult<DaemonSimulatorProfileReport> {
        // A physical iPhone has no Simulator profile: its services are the device's own, never
        // Trail's to switch.
        if device_id.is_some_and(|device_id| device_id.namespace() != DeviceNamespace::IosSimulator) {
            return Err(unsupported_platform());
        }
        let mut report = self.report(device_id).await;
        if let (Some(device_id), Some(bundle_id), Some(operations)) = (device_id, bundle_id, &self.operations) {
            let evidence = operations.simulator_app_feature_evidence(bundle_id, device_id).await?;
            report.application = Some((bundle_id.to_owned(), evidence));
        }
        Ok(report)
    }

    pub async fn report(&self, device_id: Option<&DeviceId>) -> DaemonSimulatorProfileReport {
        let config = self.store.configuration().await;
        let Some(device_id) = device_id else {
            return DaemonSimulatorProfileReport {
                config,
                device_id: None,
                settings: None,
                state: None,
                notices: Vec::new(),
                home_layout: None,
                application: None,
            };
        };
        let udid = device_id.native_identifier();
        // The jobs watched follow the last read; one that is gone drops out, a new one arms.
        let process_ids = match &self.operations {
            Some(operations) => operations.simulator_profile_process_ids(device_id).await,
            None => Default::default(),
        };
        self.exit_watcher(device_id).watch(&process_ids);
        let home_layout = match &self.operations {
            Some(operations) => operations.simulator_home_layout(device_id).await,
            None => None,
        };
        DaemonSimulatorProfileReport {
            settings: Some(config.settings(udid)),
            state: self.profile_state(device_id).await,
            notices: self.store.notices(udid).await,
            home_layout,
            application: None,
            device_id: Some(device_id.clone()),
            config,
        }
    }

    async fn profile_state(&self, device_id: &DeviceId) -> Option<SimulatorProfileState> {
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            // Android has no equivalent that is safe to do to someone's AVD, and saying so is
            // better than an empty field (the asymmetry stays visible).
            return Some(SimulatorProfileState::unmanaged());
        }
        self.operations.as_ref()?.simulator_profile_state(device_id).await
    }

    pub async fn measure(&self, device_id: &DeviceId, top_count: usize) -> TrailResult<SimulatorProfileMeasurement> {
        self.operations()?.measure_simulator(device_id, top_count).await.ok_or_else(unsupported_platform)
    }

    pub async fn set_slim(
        &self,
        enabled: bool,
        device_id: Option<&DeviceId>,
    ) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(device_id);
        self.store.set_slim(enabled, device_id.map(DeviceId::native_identifier)).await?;
        Ok(self.report(device_id).await)
    }

    /// Every listed feature on or off at once; the platform applies it live when the device runs.
    pub async fn set_all(
        &self,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.set_all_simulator_features(enabled, reason, device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }

    pub async fn cancel_home_layout_change(&self, device_id: &DeviceId) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.cancel_simulator_home_layout_change(device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }

    pub async fn reset_device(&self, device_id: &DeviceId) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.store.reset_device(device_id.native_identifier()).await?;
        Ok(self.report(Some(device_id)).await)
    }

    /// The platform owns this write, not the controller: turning a feature on means moving the jobs
    /// between the profile before the change and the profile after it, so whoever computes that
    /// difference has to be the one that records the choice.
    pub async fn set_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.set_simulator_feature(feature, enabled, reason, device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }

    pub async fn slim_now(&self, device_id: &DeviceId) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.slim_running_simulator(device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }

    pub async fn restore_stock(&self, device_id: &DeviceId) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.restore_simulator_stock(device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }

    /// Records a home screen change for the next boot Trail does. Only the person asks for one.
    pub async fn request_home_layout_change(
        &self,
        change: SimulatorHomeLayoutChange,
        device_id: &DeviceId,
    ) -> TrailResult<DaemonSimulatorProfileReport> {
        let _changed = self.changed(Some(device_id));
        self.operations()?.request_simulator_home_layout_change(change, device_id).await?;
        Ok(self.report(Some(device_id)).await)
    }
}
