//! Simulated location through the Session: the shell's own mock-location app op plus test providers
//! for the framework providers, and the Runner's mock mode of the Play Services fused provider,
//! which Google Maps and most apps read.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android::log::RUNNER as LOG;
use trail_android_runner::AndroidRunnerFusedMockLocationConnection;
use trail_base::{TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_device::DeviceRestoreEntry;
use trail_logging::LogValue;
use trail_runtime::DeviceSessionConnection;

use super::AndroidDeviceSessionConnection;
use crate::android_device_shell::shell_failure;
use crate::{AndroidMockLocation, AndroidMockLocationFeeder, AndroidMockLocationRestore};

const OPERATION: &str = "android-mock-location";

/// What a Tool needs from the physical Android Session to simulate its location.
#[async_trait]
pub trait AndroidMockLocationConnection: DeviceSessionConnection {
    /// Reads what the device has before Trail touches it.
    async fn mock_location_original(&self) -> TrailResult<AndroidMockLocationRestore>;
    /// First call: enable script and feeder; later calls: the feeder moves.
    async fn simulate_location(&self, latitude: f64, longitude: f64) -> TrailResult<()>;
    /// Stops the feeder and runs the restore script for what this Session changed. `true` when it
    /// put the device back (the app op and test providers confirmed); `false` when this Session had
    /// no simulation to undo, so a ledger entry of an earlier change is not settled by this call.
    async fn clear_simulated_location(&self) -> TrailResult<bool>;
}

#[derive(Clone)]
pub(super) struct ActiveMockLocation {
    feeder: Arc<AndroidMockLocationFeeder>,
    original: AndroidMockLocationRestore,
}

fn setting_unreadable() -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read the Android mock location setting.")
        .retryable(true)
}

fn refused(gate: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Android refused the simulated location.")
        .detail("reason", "blocked_by_oem")
        .detail("gate", gate)
}

impl AndroidDeviceSessionConnection {
    fn active_mock_location(&self) -> Option<ActiveMockLocation> {
        self.state().mock_location.clone()
    }

    pub(super) async fn stop_mock_location_feeder(&self) {
        if let Some(active) = self.active_mock_location() {
            active.feeder.stop().await;
        }
    }

    async fn read_original(&self) -> TrailResult<AndroidMockLocationRestore> {
        let output = self.mock_location_shell(AndroidMockLocation::READ_APP_OP_SCRIPT).await?;
        let app_op_mode = AndroidMockLocation::parse_app_op_mode(&output).ok_or_else(setting_unreadable)?;
        let providers = AndroidMockLocation::PROVIDERS.map(str::to_owned).to_vec();
        Ok(AndroidMockLocationRestore { app_op_mode, providers })
    }

    async fn mock_location_shell(&self, script: &str) -> TrailResult<String> {
        self.shell_runner
            .run(&self.serial, script, self.operation_timeout)
            .await
            .map_err(|error| shell_failure(&error, OPERATION))
    }

    async fn start_simulation(&self, latitude: f64, longitude: f64) -> TrailResult<()> {
        if let Some(active) = self.active_mock_location() {
            // `start` is idempotent and also restarts a loop that gave up after repeated failures.
            active.feeder.start(latitude, longitude);
            self.set_fused_mock(latitude, longitude).await;
            return Ok(());
        }
        // Read by `mock_location_original` (the Tool records it before this call); read here only
        // when a caller skipped it.
        let kept = self.state().mock_location_read.clone();
        let read = match kept {
            Some(kept) => kept,
            None => self.read_original().await?,
        };
        let output = self.mock_location_shell(&AndroidMockLocation::enable_script(latitude, longitude)).await?;
        let result = AndroidMockLocation::parse_enable(&output);
        // The refused states are real and silent on the device: `add-test-provider` rc and the app
        // op are the only evidence, so check both before claiming success.
        let has_gps = |providers: &[String]| providers.iter().any(|provider| provider == "gps");
        let original = AndroidMockLocationRestore { app_op_mode: read.app_op_mode, providers: result.added_providers };
        if !has_gps(&original.providers) || !has_gps(&result.fed_providers) {
            self.undo_refused_enable(&original).await;
            return Err(refused("mock_location_provider"));
        }
        if result.app_op_mode.as_deref() != Some("allow") {
            self.undo_refused_enable(&original).await;
            return Err(refused("mock_location_appop"));
        }
        let (shell_runner, serial, timeout) = (self.shell_runner.clone(), self.serial.clone(), self.operation_timeout);
        let feeder = Arc::new(AndroidMockLocationFeeder::with_timing(
            Arc::new(move |script| {
                let (shell_runner, serial) = (shell_runner.clone(), serial.clone());
                Box::pin(async move {
                    shell_runner.run(&serial, &script, timeout).await.map_err(|error| shell_failure(&error, OPERATION))
                })
            }),
            AndroidMockLocationFeeder::STANDARD_INTERVAL_NANOSECONDS,
            self.clock.clone(),
        ));
        self.state().mock_location = Some(ActiveMockLocation { feeder: feeder.clone(), original });
        feeder.start(latitude, longitude);
        self.set_fused_mock(latitude, longitude).await;
        Ok(())
    }

    async fn put_location_back(&self, original: &AndroidMockLocationRestore) -> TrailResult<()> {
        self.stop_mock_location_feeder().await;
        self.clear_fused_mock().await;
        self.run_restore(original).await?;
        let mut state = self.state();
        state.mock_location = None;
        state.mock_location_read = None;
        Ok(())
    }

    /// Undoes a simulated location. The Runtime runs it at the end of the Session, at the next
    /// acquisition after a lost connection, and when the daemon stops.
    pub(super) async fn restore_mock_location(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        self.put_location_back(&super::restore::original(entry)?).await
    }

    /// The fused provider's mock mode, through the Runner. Best effort: without Play Services or a
    /// Runner the framework providers still carry the place (apps that read the fused provider may
    /// then alternate with the real one). Coordinates are never logged.
    async fn set_fused_mock(&self, latitude: f64, longitude: f64) {
        let result = match self.fused_mock_runner() {
            Ok(Some(runner)) => runner.set_fused_mock_location(latitude, longitude).await,
            Ok(None) => {
                let reason = LogValue::public("runner_without_fused_mock");
                LOG.debug("android_fused_mock_unavailable", &[("reason", reason)]);
                return;
            }
            Err(error) => Err(error),
        };
        match result {
            Ok(result) if result.active => {}
            Ok(result) => {
                let reason = match result.reason.as_deref() {
                    Some("play_services_unavailable") => "play_services_unavailable",
                    Some("mock_mode_refused") => "mock_mode_refused",
                    _ => "unknown",
                };
                LOG.debug("android_fused_mock_inactive", &[("reason", LogValue::public(reason))]);
            }
            Err(error) => LOG.debug("android_fused_mock_set_failed", &[("error", LogValue::error(&error))]),
        }
    }

    /// Best effort: the Runner also leaves mock mode when its connection closes.
    async fn clear_fused_mock(&self) {
        let cleared = match self.fused_mock_runner() {
            Ok(Some(runner)) => runner.clear_fused_mock_location().await.map(drop),
            Ok(None) => Ok(()),
            Err(error) => Err(error),
        };
        if let Err(error) = cleared {
            LOG.debug("android_fused_mock_clear_failed", &[("error", LogValue::error(&error))]);
        }
    }

    fn fused_mock_runner(&self) -> TrailResult<Option<Arc<dyn AndroidRunnerFusedMockLocationConnection>>> {
        Ok(capability_of::<dyn AndroidRunnerFusedMockLocationConnection, _>(&self.runner("location")?))
    }

    async fn run_restore(&self, original: &AndroidMockLocationRestore) -> TrailResult<()> {
        let output = self.mock_location_shell(&AndroidMockLocation::restore_script(original)).await?;
        let mode =
            output.split(AndroidMockLocation::APP_OP_MARKER).nth(1).and_then(AndroidMockLocation::parse_app_op_mode);
        if mode.as_deref() != Some(original.app_op_mode.as_str()) {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Android did not restore the mock location setting.",
            )
            .retryable(true));
        }
        Ok(())
    }

    /// A refused enable still changed the device (the app op, maybe a provider): put it back now
    /// rather than leave it to the end of the Session. Best effort; the ledger entry covers a
    /// failure.
    async fn undo_refused_enable(&self, original: &AndroidMockLocationRestore) {
        if let Err(error) = self.run_restore(original).await {
            LOG.debug("android_mock_location_undo_pending", &[("error", LogValue::error(&error))]);
        }
    }
}

#[async_trait]
impl AndroidMockLocationConnection for AndroidDeviceSessionConnection {
    async fn mock_location_original(&self) -> TrailResult<AndroidMockLocationRestore> {
        self.admitted(async {
            // Once simulating, the device reads "allow": the true original is the one taken first.
            if let Some(active) = self.active_mock_location() {
                return Ok(active.original);
            }
            let original = self.read_original().await?;
            self.state().mock_location_read = Some(original.clone());
            Ok(original)
        })
        .await
    }

    async fn simulate_location(&self, latitude: f64, longitude: f64) -> TrailResult<()> {
        self.admitted_unlocked("simulateLocation", self.start_simulation(latitude, longitude)).await
    }

    async fn clear_simulated_location(&self) -> TrailResult<bool> {
        self.admitted(async {
            let Some(active) = self.active_mock_location() else { return Ok(false) };
            self.put_location_back(&active.original).await?;
            Ok(true)
        })
        .await
    }
}

#[cfg(test)]
mod tests;
