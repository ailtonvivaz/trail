//! Choosing a device's microphone source, its presets and the Trail Microphone driver.

use std::collections::HashSet;
use std::sync::Arc;

use trail_base::{
    Buffering, DeviceId, EventStream, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream, merged_signals,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionOwnerRequest;
use trail_tools::{HostMicrophoneRecording, MicrophoneSelection, MicrophoneState};

use super::DaemonApplication;
use crate::{
    DaemonMicrophoneDriverAction, DaemonMicrophoneDriverControlling, DaemonMicrophoneDriverReport,
    DaemonMicrophoneDriverSimulator, DaemonMicrophoneDriverStatus, DaemonMicrophonePresetLibrary,
};

static LOG: Logger = Logger::new(Area::Daemon, "microphone-driver");

impl DaemonApplication {
    pub async fn microphone(&self, device_id: &DeviceId, owner: &SessionOwnerRequest) -> TrailResult<MicrophoneState> {
        self.require_admission()?;
        if device_id.is_instance() && self.runtime.instances().microphone_updates(device_id)?.is_some() {
            let observed = self.runtime.instance_microphone(device_id, owner).await?;
            let chosen = self.microphone.controller.state(device_id);
            return Ok(trail_instance::microphone::with_choice(observed, chosen));
        }
        let state = self.microphone.controller.state(device_id);
        if state.unsupported_reason.is_some() {
            return Ok(state);
        }
        let controller = &self.microphone.controller;
        self.runtime.with_microphone_session(device_id, owner, |_| async move { Ok(controller.state(device_id)) }).await
    }

    pub async fn set_microphone(
        &self,
        device_id: &DeviceId,
        selection: MicrophoneSelection,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<MicrophoneState> {
        let _work = self.admit_work()?;
        let state = self.microphone.controller.state(device_id);
        state.require_support()?;
        let sessions = &self.microphone.sessions;
        let result = self
            .runtime
            .with_microphone_session(device_id, owner, |access| {
                let selection = selection.clone();
                async move { sessions.set(selection, &access).await }
            })
            .await;
        let permission = self.microphone.provider.as_ref().map(|provider| provider.permission_for(device_id));
        if permission.is_some_and(|permission| permission != state.permission) {
            self.microphone.grant_signal.notify_all();
        }
        if device_id.is_instance() {
            result?;
            return self.microphone(device_id, owner).await;
        }
        result
    }

    /// The state of a device's microphone now, then each change.
    pub fn microphone_changes(&self, device_id: &DeviceId) -> EventStream<MicrophoneState> {
        self.microphone.controller.changes(device_id)
    }

    /// Signals each choice of a source and each recording it reports.
    pub fn microphone_choices(&self, device_id: &DeviceId) -> EventStream<()> {
        let mut states = self.microphone.controller.changes(device_id);
        let (sender, signals) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            while states.next().await.is_some() {
                relayed.send(());
            }
        });
        sender.on_termination(move |_| drop(relay));
        signals
    }

    /// Opens one of the host's inputs only to measure it; `None` when this host has none.
    pub fn monitor_host_microphone(
        &self,
        input: Option<&str>,
        on_level: Arc<dyn Fn(f64) + Send + Sync>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
    ) -> TrailResult<Option<Box<dyn HostMicrophoneRecording>>> {
        match &self.microphone.provider {
            Some(provider) => provider.monitor_host_input(input, on_level, on_failure),
            None => Ok(None),
        }
    }

    /// Signals each change of the host's microphone access or of its inputs.
    pub fn host_microphone_changes(&self) -> EventStream<()> {
        let mut signals = vec![self.microphone.grant_signal.changes(None)];
        signals.extend(self.microphone.provider.as_ref().and_then(|provider| provider.host_input_changes()));
        merged_signals(signals)
    }

    pub fn microphone_preset_changes(&self, application_id: &str) -> EventStream<()> {
        self.microphone.presets.changes(application_id)
    }

    pub fn microphone_presets(&self, application_id: &str) -> TrailResult<DaemonMicrophonePresetLibrary> {
        self.require_admission()?;
        self.microphone.presets.list(application_id)
    }

    pub fn save_microphone_preset(
        &self,
        id: &str,
        name: &str,
        selection: MicrophoneSelection,
        pinned: bool,
    ) -> TrailResult<DaemonMicrophonePresetLibrary> {
        self.require_admission()?;
        self.microphone.presets.save(id, name, selection, pinned)
    }

    pub fn delete_microphone_preset(
        &self,
        application_id: &str,
        id: &str,
    ) -> TrailResult<DaemonMicrophonePresetLibrary> {
        self.require_admission()?;
        self.microphone.presets.delete(application_id, id)
    }

    fn require_microphone_driver(&self) -> TrailResult<Arc<dyn DaemonMicrophoneDriverControlling>> {
        self.microphone.driver.clone().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "Trail Microphone is not available on this host.")
        })
    }

    pub async fn microphone_driver_status(&self) -> TrailResult<DaemonMicrophoneDriverReport> {
        self.require_admission()?;
        let driver = self.require_microphone_driver()?;
        let status = driver.status().await;
        Ok(self.microphone_driver_report(driver.as_ref(), status).await)
    }

    /// Installing or removing the driver restarts Core Audio, which leaves every open simulator
    /// without sound. With `restart_simulators`, the ones that lost it are restarted afterwards; a
    /// restart that fails leaves that simulator listed without sound.
    pub async fn change_microphone_driver(
        &self,
        action: DaemonMicrophoneDriverAction,
        restart_simulators: bool,
        confirmed_simulator_ids: Option<&[String]>,
    ) -> TrailResult<DaemonMicrophoneDriverReport> {
        self.require_admission()?;
        let driver = self.require_microphone_driver()?;
        let result = self.change_driver(driver.as_ref(), action, restart_simulators, confirmed_simulator_ids).await;
        self.microphone.driver_signal.notify_all();
        result
    }

    async fn change_driver(
        &self,
        driver: &dyn DaemonMicrophoneDriverControlling,
        action: DaemonMicrophoneDriverAction,
        restart_simulators: bool,
        confirmed_simulator_ids: Option<&[String]>,
    ) -> TrailResult<DaemonMicrophoneDriverReport> {
        // The confirmation, authorization prompt and restart can be minutes apart. A fresh
        // report may narrow the restart list, but must never add a simulator to it.
        let initial: HashSet<DeviceId> =
            self.runtime.open_simulators().await.into_iter().map(|device| device.device_id).collect();
        if let Some(confirmed) = confirmed_simulator_ids
            && !initial.iter().all(|device| confirmed.iter().any(|id| id == device.as_str()))
        {
            return Err(TrailError::new(
                TrailErrorCode::ConfirmationRequired,
                "Another simulator opened. Review the open simulators and confirm the driver change again.",
            ));
        }
        if initial.iter().any(|device| self.runtime.foreign_holder(device).is_some()) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceInUse,
                "Another Trail is using a simulator. Changing the driver would interrupt its audio.",
            ));
        }
        let mut phase_start = self.stream_clock.now();
        // Each phase can wait on the system (the password, Core Audio, CoreSimulator), so its
        // duration is logged.
        let mut log_phase = |phase: &'static str| {
            let now = self.stream_clock.now();
            let milliseconds = now.saturating_sub(phase_start) / 1_000_000;
            phase_start = now;
            LOG.debug(
                "Trail Microphone change phase finished",
                &[("phase", LogValue::public(phase)), ("duration.ms", LogValue::public(milliseconds))],
            );
        };
        // Observers learn which sources simulators offer now, whether the change worked or not.
        let changed = match action {
            DaemonMicrophoneDriverAction::Install => driver.install().await,
            DaemonMicrophoneDriverAction::Remove => driver.remove().await,
        };
        let status = match changed {
            Ok(status) => status,
            Err(error) => {
                self.microphone.controller.republish();
                return Err(error);
            }
        };
        log_phase("driver");
        if restart_simulators {
            let silenced: Vec<DeviceId> = self
                .microphone_driver_report(driver, status)
                .await
                .simulators_without_sound
                .into_iter()
                .map(|simulator| simulator.device_id)
                .filter(|device| initial.contains(device))
                .collect();
            log_phase("discovery");
            // One at a time: two simulators restarting together took longer than in sequence and
            // starved the daemon's other requests.
            for (index, device_id) in silenced.iter().enumerate() {
                if self.runtime.foreign_holder(device_id).is_some() {
                    LOG.debug("Skipped simulator held by another Trail", &[("device", LogValue::id(device_id))]);
                    continue;
                }
                LOG.debug(
                    "Restarting a simulator without sound",
                    &[
                        ("index", LogValue::public(index + 1)),
                        ("count", LogValue::public(silenced.len())),
                        ("device", LogValue::id(device_id)),
                    ],
                );
                if let Err(error) = self.restart_device(device_id).await {
                    LOG.debug(
                        "Could not restart a simulator without sound",
                        &[("device", LogValue::id(device_id)), ("error", LogValue::error(&error))],
                    );
                }
                // A failed restart can spend the entire boot timeout. Charged to this simulator.
                log_phase("restart");
            }
        }
        self.microphone.controller.republish();
        self.sound_outputs.controller.host_changed().await;
        let report = self.microphone_driver_report(driver, status).await;
        log_phase("report");
        Ok(report)
    }

    /// Signals a driver change, a device that started or stopped, or a change of the host's audio
    /// devices (Core Audio restarting included).
    pub fn microphone_driver_changes(&self) -> EventStream<()> {
        merged_signals(vec![
            self.microphone.driver_signal.changes(None),
            self.device_availability_changes(),
            self.host_microphone_changes(),
        ])
    }

    async fn microphone_driver_report(
        &self,
        driver: &dyn DaemonMicrophoneDriverControlling,
        status: DaemonMicrophoneDriverStatus,
    ) -> DaemonMicrophoneDriverReport {
        let open: Vec<DaemonMicrophoneDriverSimulator> = self
            .runtime
            .open_simulators()
            .await
            .into_iter()
            .map(|device| DaemonMicrophoneDriverSimulator { device_id: device.device_id, name: device.name })
            .collect();
        let udids = open.iter().map(|simulator| simulator.device_id.native_identifier().to_owned()).collect();
        let silenced = driver.simulators_without_sound(&udids);
        let without_sound = open
            .iter()
            .filter(|simulator| silenced.contains(simulator.device_id.native_identifier()))
            .cloned()
            .collect();
        DaemonMicrophoneDriverReport { status, open_simulators: open, simulators_without_sound: without_sound }
    }
}
