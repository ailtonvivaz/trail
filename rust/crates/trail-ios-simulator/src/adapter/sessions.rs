use std::sync::Arc;

use futures_util::future::join_all;
use trail_base::{DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_ios_guest::{
    IosSimulatorVoiceOver, IosSimulatorVoiceOverOptions, IosVoiceOverRestoreFiles, IosVoiceOverRestoreMoment,
};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{DeviceRecovery, RuntimePolicy};

use super::setup_failure::merging_cleanup_report;
use super::{IosSimulatorAdapter, device_error};
use crate::session::{IosSimulatorSessionConnection, IosSimulatorSessionParts};

/// A connection being set up. Dropped before it is handed over (the caller gave up), it shuts the
/// connection down, which also releases the reservation.
struct SettingUp(Option<Arc<IosSimulatorSessionConnection>>);

impl SettingUp {
    fn connection(&self) -> &Arc<IosSimulatorSessionConnection> {
        self.0.as_ref().expect("the connection stays until it is handed over")
    }

    fn hand_over(mut self) -> Arc<IosSimulatorSessionConnection> {
        self.0.take().expect("the connection is handed over once")
    }
}

impl Drop for SettingUp {
    fn drop(&mut self) {
        if let Some(connection) = self.0.take() {
            tokio::spawn(async move { connection.shutdown().await });
        }
    }
}

impl IosSimulatorAdapter {
    pub(super) async fn create(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if device.device_id != token.device_id || token.device_id.namespace() != DeviceNamespace::IosSimulator {
            return Err(SessionSetupFailure {
                error: TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The Session token does not match the iOS Simulator.",
                ),
                resource_absence_proven: true,
            });
        }
        self.reserve(device, token)
            .await
            .map_err(|error| SessionSetupFailure { error, resource_absence_proven: true })?;

        // The generation publishes on its host substrate.
        let setting_up = SettingUp(Some(self.connection(device, token, policy)));
        if let Err(error) = setting_up.connection().prepare_host_substrate().await {
            let report = setting_up.hand_over().shutdown().await;
            let failure = SessionSetupFailure { error, resource_absence_proven: true };
            return Err(merging_cleanup_report(&report, failure));
        }
        if !self.state.publish(setting_up.connection().clone(), token) {
            let report = setting_up.hand_over().shutdown().await;
            let error = TrailError::new(
                TrailErrorCode::SessionStale,
                "The iOS Simulator generation became stale before publication.",
            );
            return Err(merging_cleanup_report(&report, SessionSetupFailure { error, resource_absence_proven: true }));
        }
        setting_up.connection().restore_voice_over_left_by_dead_daemon().await;
        // After publication, so the minute ticks always end with this Session's release.
        self.status_bar_clock.resume(&token.device_id, token.ordinal).await;
        Ok(setting_up.hand_over())
    }

    /// Checks that the booted device is the one the token names, heals nothing and starts nothing,
    /// and reserves the generation.
    async fn reserve(&self, device: &DeviceDescriptor, token: &GenerationToken) -> TrailResult<()> {
        let device_id = &device.device_id;
        let current = self.resolve(device_id).await?;
        let Some(boot_identity) =
            current.boot_identity.filter(|_| current.observed_state == DeviceObservedState::Started)
        else {
            return Err(device_error(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator is not already booted.",
                device_id,
            ));
        };
        // A device that runs with services Trail should have off is slimmed in place, beside the
        // Session rather than before it: unloading takes seconds and the mirror and input do not
        // wait for it.
        let slim_service = self.slim_service.clone();
        let (udid, runtime, boot) = (device_id.native_identifier().to_owned(), current.runtime, boot_identity.clone());
        tokio::spawn(async move { slim_service.slim_on_session_open(&udid, &runtime, &boot).await });

        if device.boot_identity.as_ref() != Some(&boot_identity) || boot_identity != token.boot_identity {
            return Err(device_error(
                TrailErrorCode::DeviceChanged,
                "The iOS Simulator boot identity changed before Session setup.",
                device_id,
            ));
        }
        // A guest booted without its display can never stream or take input; the coordinator
        // restarts it once instead of surfacing a dead Session.
        if self.display_is_absent(device_id).await {
            return Err(DeviceRecovery::restart_required(
                "The iOS Simulator booted without its display.",
                device_id,
                Self::DISPLAY_UNAVAILABLE,
            ));
        }
        // Before anything launches the app under test, so it starts in the zone set for it.
        self.regional_environment.restore_time_zone(device_id, &boot_identity).await;
        self.state.reserve(token)
    }

    fn connection(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Arc<IosSimulatorSessionConnection> {
        let mut parts = IosSimulatorSessionParts::new(
            token.device_id.clone(),
            &device.runtime,
            token.ordinal,
            policy.ping_deadline_nanoseconds,
            &self.configuration.xcrun_path,
            self.command_executor.clone(),
            Some(self.feature_gate.clone()),
            self.sound.clone(),
        );
        parts.accessibility_surface = self.accessibility_surface();
        parts.voice_over = Some(self.voice_over(&token.device_id));
        let (clock, state, token) = (self.status_bar_clock.clone(), self.state.clone(), token.clone());
        parts.release_reservation = Box::new(move || {
            Box::pin(async move {
                clock.suspend(&token.device_id, token.ordinal);
                state.release(&token);
            })
        });
        IosSimulatorSessionConnection::new(parts)
    }

    fn voice_over(&self, device_id: &trail_base::DeviceId) -> Arc<IosSimulatorVoiceOver> {
        Arc::new(IosSimulatorVoiceOver::new(
            device_id.clone(),
            &self.configuration,
            self.command_executor.clone(),
            IosSimulatorVoiceOverOptions {
                launcher: None,
                preferences: None,
                restore_files: Some(IosVoiceOverRestoreFiles::new(&self.configuration.data_directory)),
            },
        ))
    }

    pub(super) async fn shut_down(&self) -> Vec<CleanupFailure> {
        self.restore_voice_over_left_on().await;
        let connections = self.state.begin_shutdown();
        let reports: Vec<SessionTeardownReport> =
            join_all(connections.iter().map(|connection| connection.shutdown())).await;
        self.state.finish_shutdown();

        let unproven = reports.iter().filter(|report| !report.resource_absence_proven).count();
        let mut failures: Vec<CleanupFailure> = reports.into_iter().flat_map(|report| report.failures).collect();
        failures.extend((0..unproven).map(|_| {
            CleanupFailure::new(
                Self::ADAPTER_ID,
                TrailErrorCode::RunnerUnavailable,
                "Adapter shutdown could not prove the Session resources absent.",
            )
        }));
        failures
    }

    /// A Session that retired for idleness keeps VoiceOver on (the CLI's `on` must outlive it), so
    /// a ready Session's own restore (`prepare_for_runtime_shutdown`) never sees it. The daemon
    /// stopping puts back what this process turned on, on every booted Simulator.
    async fn restore_voice_over_left_on(&self) {
        let files = IosVoiceOverRestoreFiles::new(&self.configuration.data_directory);
        let devices = match self.discover().await {
            Ok(devices) => devices,
            Err(error) => {
                LOG.debug(
                    "VoiceOver restore at shutdown skipped: discovery failed",
                    &[("cause", LogValue::error(&error))],
                );
                return;
            }
        };
        let owned =
            devices.iter().filter(|device| device.observed_state == DeviceObservedState::Started).filter(|device| {
                match files.load(&device.device_id) {
                    Ok(record) => {
                        record.is_some_and(|record| IosVoiceOverRestoreMoment::RuntimeShutdown.applies(&record))
                    }
                    Err(error) => {
                        LOG.debug(
                            "VoiceOver restore record unreadable",
                            &[("device", LogValue::id(&device.device_id)), ("cause", LogValue::error(&error))],
                        );
                        false
                    }
                }
            });
        join_all(owned.map(|device| async {
            let voice_over = self.voice_over(&device.device_id);
            voice_over.restore(IosVoiceOverRestoreMoment::RuntimeShutdown).await;
            voice_over.close().await;
        }))
        .await;
    }
}
