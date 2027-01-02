use std::collections::HashSet;
use std::path::Path;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceObservedState, SimulatorAppFeatureEvidence, SimulatorFeatureId, SimulatorHomeLayoutChange,
    SimulatorHomeLayoutStatus, SimulatorProcessEntry, SimulatorProfileCatalogSummary, SimulatorProfileCondition,
    SimulatorProfileMeasurement, SimulatorProfileOperating, SimulatorProfileState,
};
use trail_ios_profile::{LaunchdSimProcessSampler, SimulatorAppFeatureInference};
use trail_ios_toolchain::SimulatorCommand;

use super::{IosSimulatorAdapter, device_error};

/// The profile operations the daemon's surfaces reach, on the one adapter that has them.
///
/// Each one resolves the device's runtime itself: a surface asks about a device, not about a
/// runtime, and the answer must be the same from the CLI, the MCP and the Desktop.
#[async_trait]
impl SimulatorProfileOperating for IosSimulatorAdapter {
    async fn simulator_profile_catalog(&self) -> Option<SimulatorProfileCatalogSummary> {
        self.slim_service.catalog_summary()
    }

    async fn simulator_profile_state(&self, device_id: &DeviceId) -> Option<SimulatorProfileState> {
        self.slim_service.state(device_id.native_identifier())
    }

    async fn slim_running_simulator(&self, device_id: &DeviceId) -> TrailResult<SimulatorProfileState> {
        let device = self.resolve(device_id).await?;
        if device.observed_state != DeviceObservedState::Started {
            return Err(device_error(
                TrailErrorCode::DeviceNotReady,
                "Slimming a running Simulator needs it booted.",
                device_id,
            ));
        }
        let udid = device_id.native_identifier();
        if let Some(state) = self.slim_service.slim_running_device(udid, &device.runtime).await {
            return Ok(state);
        }
        let unverified = self
            .slim_service
            .state(udid)
            .filter(|state| state.condition == SimulatorProfileCondition::UnsupportedRuntime);
        let refusal = match unverified {
            Some(state) => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail has not verified its list of services on this iOS build yet, so it leaves this Simulator alone.",
            )
            .detail("runtimeBuild", state.runtime_build),
            None => TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Simulator's profile leaves nothing to turn off.",
            ),
        };
        Err(refusal.detail("deviceId", device_id.as_str()))
    }

    async fn set_simulator_feature(
        &self,
        feature: SimulatorFeatureId,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorProfileState> {
        let device = self.resolve(device_id).await?;
        let udid = device_id.native_identifier();
        self.slim_service.change_feature(feature, enabled, udid, &device.runtime, reason).await
    }

    async fn restore_simulator_stock(&self, device_id: &DeviceId) -> TrailResult<SimulatorProfileState> {
        let device = self.resolve(device_id).await?;
        self.slim_service.restore_stock(device_id.native_identifier(), &device.runtime).await
    }

    async fn measure_simulator(&self, device_id: &DeviceId, top_count: usize) -> Option<SimulatorProfileMeasurement> {
        let udid = device_id.native_identifier().to_owned();
        // The sample walks the whole process table.
        let measured = tokio::task::spawn_blocking(move || {
            let sample = LaunchdSimProcessSampler::default().sample(&udid, top_count);
            let Some(sample) = sample else {
                let pressure = LaunchdSimProcessSampler::host_pressure();
                return SimulatorProfileMeasurement {
                    process_count: None,
                    physical_footprint_bytes: None,
                    heaviest: Vec::new(),
                    host_load_average_1m: pressure.load_average_1m,
                    host_swap_used_bytes: pressure.swap_used_bytes,
                };
            };
            SimulatorProfileMeasurement {
                process_count: i64::try_from(sample.process_count).ok(),
                physical_footprint_bytes: Some(sample.physical_footprint_bytes),
                heaviest: sample
                    .heaviest
                    .into_iter()
                    .map(|process| SimulatorProcessEntry {
                        pid: process.pid,
                        name: process.name,
                        physical_footprint_bytes: process.physical_footprint_bytes,
                    })
                    .collect(),
                host_load_average_1m: sample.host_load_average_1m,
                host_swap_used_bytes: sample.host_swap_used_bytes,
            }
        });
        match measured.await {
            Ok(measurement) => Some(measurement),
            Err(error) => {
                trail_ios_toolchain::LOG.debug(
                    "The Simulator measurement did not finish",
                    &[("cause", trail_logging::LogValue::error(&error))],
                );
                None
            }
        }
    }

    async fn simulator_home_layout(&self, device_id: &DeviceId) -> Option<SimulatorHomeLayoutStatus> {
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            return None;
        }
        Some(self.slim_service.home_layout_status_measured(device_id.native_identifier()).await)
    }

    async fn request_simulator_home_layout_change(
        &self,
        change: SimulatorHomeLayoutChange,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorHomeLayoutStatus> {
        self.resolve(device_id).await?;
        self.slim_service.request_home_layout_change(change, device_id.native_identifier())
    }

    async fn cancel_simulator_home_layout_change(
        &self,
        device_id: &DeviceId,
    ) -> TrailResult<SimulatorHomeLayoutStatus> {
        self.resolve(device_id).await?;
        self.slim_service.cancel_home_layout_change(device_id.native_identifier())
    }

    async fn set_all_simulator_features(
        &self,
        enabled: bool,
        reason: &str,
        device_id: &DeviceId,
    ) -> TrailResult<Option<SimulatorProfileState>> {
        let device = self.resolve(device_id).await?;
        let udid = device_id.native_identifier();
        self.slim_service.set_all_features(enabled, udid, &device.runtime, reason).await.map(Some)
    }

    async fn simulator_app_feature_evidence(
        &self,
        bundle_id: &str,
        device_id: &DeviceId,
    ) -> TrailResult<Vec<SimulatorAppFeatureEvidence>> {
        self.resolve(device_id).await?;
        let udid = device_id.native_identifier();
        let command = SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "get_app_container", udid, bundle_id, "app"]);
        let result = self.command_executor.run(command, Duration::from_secs(20)).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "This app is not installed on the Simulator.",
            )
            .detail("bundleId", bundle_id)
            .detail("deviceId", device_id.as_str()));
        }
        let bundle = Path::new(result.standard_output.trim());
        Ok(SimulatorAppFeatureInference::new(self.command_executor.clone()).inspect(bundle).await)
    }

    async fn simulator_profile_process_ids(&self, device_id: &DeviceId) -> HashSet<i32> {
        self.slim_service.profile_process_ids(device_id.native_identifier()).await
    }
}
