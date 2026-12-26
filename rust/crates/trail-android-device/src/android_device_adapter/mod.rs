//! The Session adapter of physical Android devices.

mod live_state;
mod restart;
mod session_setup;
mod wireless;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::join_all;
use trail_android::adb::{AdbPairingControlling, AdbServerClient};
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner, SubprocessRunner};
use trail_android::log::{RUNNER, SCREEN_READER};
use trail_android::{
    AndroidRunningInstance, AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreMoment, command_failure,
};
use trail_android_runner::{
    AndroidRunnerArtifactInputs, AndroidRunnerArtifactMaterializer, AndroidRunnerArtifactMaterializing,
    AndroidRunnerGenerationState, AndroidRunnerInstaller, AndroidRunnerInstalling, AndroidRunnerProcessSupervisor,
    AndroidRunnerSessionOpener, AndroidRunnerSessionOpening, AndroidSubprocessRunnerProcessExecutor,
};
use trail_android_stream::AndroidScrcpyServerArtifactStore;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, EventStream, OwnedTask, SharedClock,
    TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{
    AdbLocalNetworkEvidenceProviding, DeviceDescriptor, DeviceDiscoveryProvider, DeviceObservedState,
    DeviceRestartResult, HostReadinessEvidence, HostReadinessProbe, HostToolchainEvidence, LocalNetworkIntent,
    PhysicalDevicePairingAdapter, PhysicalDeviceWirelessUsing, SafeDiagnostic, WirelessOnPlugPolicy,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionSetupFailure, SessionTeardownReport,
};
use trail_screen_recording::{ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::{
    AdbServerVersionReading, AndroidADBServerRecordStore, AndroidADBServerSteward, AndroidDeviceDescriptorMapper,
    AndroidDeviceReadinessChecks, AndroidDeviceShellRunning, AndroidHostReadinessChecks, AndroidLocalNetworkRecovery,
    AndroidNoWirelessServiceBrowser, AndroidPhysicalDeviceObservation, AndroidPhysicalDevicePresence,
    AndroidPhysicalRoute, AndroidWirelessPairing, AndroidWirelessPairingDependencies, AndroidWirelessServiceBrowsing,
    AnotherTrailUsesAdb, SystemProcessInspector, default_adb_service_browser,
};

static LOG: Logger = Logger::new(Area::Android, "device.discovery");

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// How Sessions on physical Android devices get their Runner: the same APK and adb the emulator
/// uses, resolved by the daemon.
#[derive(Clone)]
pub struct AndroidDeviceRunnerSetup {
    pub adb_path: PathBuf,
    pub artifact_inputs: AndroidRunnerArtifactInputs,
    pub guest_port: u16,
    /// How often a Session waiting for the first unlock after a boot reads the user's storage (the
    /// Runner cannot start before it; no signal reports it).
    pub unlock_poll_interval: Duration,
    /// Where the pinned scrcpy server jar is kept once downloaded and checked (SHA-256); `None`
    /// leaves the Session without a mirror and without input before the Runner.
    pub scrcpy_cache_directory: Option<PathBuf>,
    pub rotation_journal_directory: Option<PathBuf>,
    /// Where Trail stores TalkBack restore records for physical Android devices.
    pub data_directory: Option<PathBuf>,
    /// How long `restart_device` waits for a rebooted physical device to return with a new
    /// `boot_id` and complete booting (`sys.boot_completed == 1`).
    pub reboot_timeout: Duration,
    /// How often `restart_device` checks `sys.boot_completed` once the new boot appears over adb.
    pub boot_completed_poll_interval: Duration,
}

impl AndroidDeviceRunnerSetup {
    pub fn new(adb_path: impl Into<PathBuf>, artifact_inputs: AndroidRunnerArtifactInputs, guest_port: u16) -> Self {
        Self {
            adb_path: adb_path.into(),
            artifact_inputs,
            guest_port,
            unlock_poll_interval: Duration::from_secs(1),
            scrcpy_cache_directory: None,
            rotation_journal_directory: None,
            data_directory: None,
            reboot_timeout: Duration::from_secs(120),
            boot_completed_poll_interval: Duration::from_millis(500),
        }
    }
}

/// What the adapter is made of. [`AndroidDeviceAdapterParts::new`] fills every part a test does not
/// replace, without a Bonjour browser and without an adb server record;
/// [`AndroidDeviceAdapterParts::host`] is the daemon's.
pub struct AndroidDeviceAdapterParts {
    /// `None`: Sessions are unavailable (no adb executable or Runner configured).
    pub runner_setup: Option<AndroidDeviceRunnerSetup>,
    pub presence: Arc<AndroidPhysicalDevicePresence>,
    pub clock: SharedClock,
    pub command_runner: SharedCommandRunner,
    pub artifact_materializer: Arc<dyn AndroidRunnerArtifactMaterializing>,
    pub installer: Arc<dyn AndroidRunnerInstalling>,
    pub process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    pub session_opener: Arc<dyn AndroidRunnerSessionOpening>,
    pub server_version_reader: Arc<dyn AdbServerVersionReading>,
    pub device_shell: Arc<dyn AndroidDeviceShellRunning>,
    pub pairing_control: Arc<dyn AdbPairingControlling>,
    /// The daemon browses Bonjour for real; without a browser nothing asks for Local Network.
    pub wireless_service_browser: Arc<dyn AndroidWirelessServiceBrowsing>,
    /// Where the record of the adb server Trail started is; `None` leaves no steward.
    pub adb_server_record: Option<PathBuf>,
    /// Opt-in: the daemon turns a phone's Wi‑Fi on through the cable on each plug only when its
    /// setting is on.
    pub wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    /// The user's Wi-Fi gesture: the Bonjour browse and the adb server's mDNS wait for it.
    pub local_network: Arc<LocalNetworkIntent>,
    /// Whether another Trail drives an Android device through the shared adb server: the automatic
    /// server restart leaves it alone while one does.
    pub adb_in_use_by_another_trail: AnotherTrailUsesAdb,
    /// Writes the sound of a recording; a host without it says the sound could not be captured.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
}

impl AndroidDeviceAdapterParts {
    pub fn new(
        runner_setup: Option<AndroidDeviceRunnerSetup>,
        presence: Arc<AndroidPhysicalDevicePresence>,
        command_runner: SharedCommandRunner,
        clock: SharedClock,
    ) -> Self {
        Self {
            runner_setup,
            presence,
            artifact_materializer: Arc::new(AndroidRunnerArtifactMaterializer::new()),
            installer: Arc::new(AndroidRunnerInstaller::new(command_runner.clone())),
            process_supervisor: Arc::new(AndroidRunnerProcessSupervisor::new(
                Arc::new(AndroidSubprocessRunnerProcessExecutor::new(command_runner.clone())),
                command_runner.clone(),
                clock.clone(),
            )),
            session_opener: Arc::new(AndroidRunnerSessionOpener::new(clock.clone())),
            server_version_reader: Arc::new(AdbServerClient::default()),
            device_shell: Arc::new(AdbServerClient::default()),
            pairing_control: Arc::new(AdbServerClient::default()),
            wireless_service_browser: Arc::new(AndroidNoWirelessServiceBrowser),
            adb_server_record: None,
            wireless_on_plug: Arc::default(),
            local_network: Arc::default(),
            adb_in_use_by_another_trail: Arc::new(|| Box::pin(async { false })),
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            command_runner,
            clock,
        }
    }

    /// This computer's adb server, commands and Bonjour.
    pub fn host(runner_setup: Option<AndroidDeviceRunnerSetup>, clock: SharedClock) -> Self {
        let mut parts = Self::new(runner_setup, Arc::default(), Arc::new(SubprocessRunner), clock);
        parts.wireless_service_browser = default_adb_service_browser();
        parts
    }
}

/// Session adapter of physical Android devices (`android-device:<ro.serialno>`).
///
/// Presence comes pushed from the adb server (`track-devices-l`), identity is read once per
/// transport, and nothing is polled. A Session is one Runner generation on one adb route
/// (`AndroidDeviceSessionConnection`). Trail never powers a physical device on or off:
/// `start_device` and `stop_device` keep the protocol defaults, which only succeed as a no-op on a
/// device already in that state and otherwise fail `capability_unavailable`.
pub struct AndroidDeviceAdapter {
    this: Weak<Self>,
    presence: Arc<AndroidPhysicalDevicePresence>,
    /// One store for every generation: the jar is checked and written once per process.
    scrcpy_artifact_store: Arc<AndroidScrcpyServerArtifactStore>,
    sounds: Arc<dyn ScreenVideoSoundFiles>,
    clock: SharedClock,
    /// The adb route each live generation rides on (bound at `create_session`). A generation is
    /// tied to one transport id: a replug or a Wi‑Fi reconnect is a new transport.
    live_routes: Mutex<HashMap<DeviceId, AndroidPhysicalRoute>>,
    runner_setup: Option<AndroidDeviceRunnerSetup>,
    command_runner: SharedCommandRunner,
    artifact_materializer: Arc<dyn AndroidRunnerArtifactMaterializing>,
    installer: Arc<dyn AndroidRunnerInstalling>,
    process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    /// Devices that were out of this daemon's hands since their last generation
    /// (`SessionAdapter::device_returned`): their next Session checks the Runner install again.
    returned_devices: Mutex<HashSet<DeviceId>>,
    session_opener: Arc<dyn AndroidRunnerSessionOpening>,
    state: Arc<AndroidRunnerGenerationState>,
    server_version_reader: Arc<dyn AdbServerVersionReading>,
    device_shell: Arc<dyn AndroidDeviceShellRunning>,
    /// Set once the adapter used its single `adb start-server`.
    server_start_claimed: Arc<AtomicBool>,
    /// Pairing, Wi‑Fi connection and reconnect (`PhysicalDevicePairingAdapter`).
    wireless: Arc<AndroidWirelessPairing>,
    /// Knows who started the adb server and restarts it; `None` without a record file.
    adb_server_steward: Option<Arc<AndroidADBServerSteward<SharedCommandRunner>>>,
    /// Carries which devices this daemon owns: only those get the input probe of the readiness
    /// check.
    wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    /// Restarts a server a quit Trail left, by itself, when Local Network access is denied.
    local_network_recovery: Option<Arc<AndroidLocalNetworkRecovery>>,
    /// The user's Wi-Fi gesture (see `LocalNetworkIntent`).
    local_network: Arc<LocalNetworkIntent>,
}

impl AndroidDeviceAdapter {
    pub const ADAPTER_ID: &'static str = "android-device";

    /// How long the first discovery waits for adb's first answer and the identity reads it starts.
    /// Measured on the moto g54: the whole inventory settles in ~210 ms over USB.
    const DISCOVERY_SETTLE: Duration = Duration::from_millis(1_500);

    pub fn new(parts: AndroidDeviceAdapterParts) -> Arc<Self> {
        let wireless = Arc::new(AndroidWirelessPairing::new(AndroidWirelessPairingDependencies {
            service_browser: parts.wireless_service_browser,
            wireless_on_plug: parts.wireless_on_plug.clone(),
            local_network: parts.local_network.clone(),
            ..AndroidWirelessPairingDependencies::new(
                parts.pairing_control,
                parts.presence.clone(),
                parts.device_shell.clone(),
            )
        }));
        let steward = parts.adb_server_record.map(|record| {
            Arc::new(AndroidADBServerSteward::new(
                parts.runner_setup.as_ref().map(|setup| setup.adb_path.clone()),
                parts.command_runner.clone(),
                AndroidADBServerRecordStore::new(record),
                Arc::new(SystemProcessInspector::new(parts.command_runner.clone())),
                parts.adb_in_use_by_another_trail,
            ))
        });
        let local_network_recovery = steward.as_ref().map(|steward| {
            Arc::new(AndroidLocalNetworkRecovery::new(steward.clone(), wireless.clone(), parts.local_network.clone()))
        });
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            presence: parts.presence,
            scrcpy_artifact_store: Arc::default(),
            sounds: parts.sounds,
            clock: parts.clock,
            live_routes: Mutex::default(),
            runner_setup: parts.runner_setup,
            command_runner: parts.command_runner,
            artifact_materializer: parts.artifact_materializer,
            installer: parts.installer,
            process_supervisor: parts.process_supervisor,
            returned_devices: Mutex::default(),
            session_opener: parts.session_opener,
            state: Arc::new(AndroidRunnerGenerationState::new("Android device")),
            server_version_reader: parts.server_version_reader,
            device_shell: parts.device_shell,
            server_start_claimed: Arc::default(),
            wireless,
            adb_server_steward: steward,
            wireless_on_plug: parts.wireless_on_plug,
            local_network_recovery,
            local_network: parts.local_network,
        })
    }

    /// Resolved adb path when configured, for sibling physical Android targets (Tools, Wi-Fi).
    pub fn resolved_adb_path(&self) -> Option<&Path> {
        self.runner_setup.as_ref().map(|setup| setup.adb_path.as_path())
    }

    /// Fires when a physical device appears, disappears, changes route or finishes identifying.
    /// Opening it starts the presence, so the daemon's catalog watch keeps adb tracking alive.
    pub fn catalog_changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let relayed = sender.clone();
        let (presence, wireless, recovery) =
            (self.presence.clone(), self.wireless.clone(), self.local_network_recovery.clone());
        let relay = OwnedTask::spawn(async move {
            presence.start();
            wireless.start_reconnect_watch();
            if let Some(recovery) = recovery {
                recovery.start();
            }
            let mut updates = presence.updates();
            while updates.next().await.is_some() {
                relayed.send(());
            }
            relayed.finish();
        });
        // The relay ends with its consumer.
        sender.on_termination(move |_| drop(relay));
        stream
    }

    async fn discover(&self) -> Vec<DeviceDescriptor> {
        self.presence.start();
        let snapshot = self.presence.settled(Self::DISCOVERY_SETTLE).await;
        let observed_at = self.clock.now();
        let mut descriptors = Vec::with_capacity(snapshot.devices.len());
        for observation in &snapshot.devices {
            let live_route = self.live_route(&observation.device_id);
            match AndroidDeviceDescriptorMapper::descriptor(observation, live_route.as_ref(), observed_at) {
                Ok(descriptor) => descriptors.push(descriptor),
                Err(error) => LOG.debug(
                    "physical device skipped: its descriptor is invalid",
                    &[("device", LogValue::id(&observation.serial_number)), ("error", LogValue::error(&error))],
                ),
            }
        }
        descriptors.sort_by(|a, b| a.device_id.cmp(&b.device_id));
        descriptors
    }

    /// The Doctor's host checks, then the device inventory. A silent adb server makes the probe
    /// `unavailable`; the adapter starts the SDK's server once if nothing listens and never kills or
    /// restarts one.
    async fn probe(&self) -> TrailResult<HostReadinessProbe> {
        let outcome = self.host_readiness_checks().run().await?;
        // Without a resolved adb the Android toolchain is absent (the emulator adapter reports that
        // as not configured): a silent server then only means no device, never an unavailable
        // platform that would degrade a computer running iOS alone.
        if !outcome.server_reachable && self.runner_setup.is_some() {
            let diagnostic = outcome.server_diagnostic().cloned().unwrap_or_else(|| {
                SafeDiagnostic::new("adb_server_unavailable", "The adb server is not running on port 5037.", Vec::new())
            });
            return HostReadinessProbe::unavailable(
                Self::ADAPTER_ID,
                DeviceNamespace::AndroidDevice,
                diagnostic,
                outcome.toolchain,
                outcome.host_checks,
            );
        }
        let mut devices = Vec::new();
        let mut physical_devices = Vec::new();
        if outcome.server_reachable {
            devices = self.discover().await;
            // `discover` just settled the presence: this is the inventory it mapped.
            let observations = self.presence.current().devices;
            let policy = self.wireless_on_plug.clone();
            let checks = AndroidDeviceReadinessChecks::new(
                self.device_shell.clone(),
                Arc::new(move |device_id| policy.may_change(device_id)),
            );
            physical_devices = checks.run(&observations).await;
        }
        HostReadinessProbe::discovery(
            Self::ADAPTER_ID,
            DeviceNamespace::AndroidDevice,
            &devices,
            HostReadinessEvidence {
                toolchain: outcome.toolchain,
                host_checks: outcome.host_checks,
                physical_devices,
                ..HostReadinessEvidence::default()
            },
        )
    }

    fn host_readiness_checks(&self) -> AndroidHostReadinessChecks {
        let claimed = self.server_start_claimed.clone();
        let wireless = self.wireless.clone();
        let recording = self.adb_server_steward.clone();
        let starting = self.adb_server_steward.clone();
        AndroidHostReadinessChecks {
            adb_path: self.runner_setup.as_ref().map(|setup| setup.adb_path.clone()),
            server_reader: self.server_version_reader.clone(),
            executor: self.command_runner.clone(),
            // True exactly once per adapter: the single `adb start-server` it is allowed.
            claim_server_start: Arc::new(move || !claimed.swap(true, Ordering::SeqCst)),
            // Until the user's Wi-Fi gesture the server starts without mDNS on purpose: not a fault
            // to report.
            mdns: self.local_network.is_granted().then(|| self.wireless.adb().clone()),
            local_network: Some(Arc::new(move || wireless.local_network_evidence())),
            record_server_start: recording.map(|steward| {
                Arc::new(move |since| {
                    let steward = steward.clone();
                    Box::pin(async move {
                        steward.record_started_server(since).await;
                    }) as futures_util::future::BoxFuture<'static, ()>
                }) as Arc<dyn Fn(_) -> _ + Send + Sync>
            }),
            adb_server_starter: starting.map(|steward| {
                Arc::new(move || {
                    let steward = steward.clone();
                    Box::pin(async move { steward.starter().await }) as futures_util::future::BoxFuture<'static, _>
                }) as Arc<dyn Fn() -> _ + Send + Sync>
            }),
        }
    }

    fn device_not_found(device_id: &DeviceId) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotFound, "The physical device was not found.")
            .detail("deviceId", device_id.as_str())
    }

    /// Forgets the healthy install remembered for `serial` when the device came back from another
    /// Trail or a disconnection: that Trail may have put its own Runner there.
    async fn forget_install_if_returned(&self, device_id: &DeviceId, serial: &str) {
        if !locked(&self.returned_devices).remove(device_id) {
            return;
        }
        RUNNER.debug(
            "android_runner_install_record_forgotten",
            &[("device", LogValue::public(device_id.clone())), ("why", LogValue::public("device_returned"))],
        );
        self.installer.invalidate(serial).await;
    }

    async fn shut_down(&self) -> Vec<CleanupFailure> {
        self.restore_talkback_left_on().await;
        let actions = self.state.begin_shutdown();
        let reports = join_all(actions.iter().map(|action| action())).await;
        self.state.finish_shutdown();
        self.wireless.shutdown();
        self.presence.stop();
        let mut failures: Vec<CleanupFailure> = reports.iter().flat_map(|report| report.failures.clone()).collect();
        for _ in reports.iter().filter(|report| !report.resource_absence_proven) {
            failures.push(CleanupFailure::new(
                Self::ADAPTER_ID,
                TrailErrorCode::RunnerUnavailable,
                "Adapter shutdown could not prove Android Runner absence.",
            ));
        }
        failures
    }

    /// Restores TalkBack settings Trail changed on any still-connected physical device when the
    /// daemon shuts down.
    async fn restore_talkback_left_on(&self) {
        let Some(setup) = &self.runner_setup else { return };
        let Some(data_directory) = &setup.data_directory else { return };
        let files = AndroidTalkBackRestoreFiles::new(data_directory);
        let instances = self.active_instances().await;
        join_all(instances.iter().map(|instance| self.restore_talkback_on(instance, &files, &setup.adb_path))).await;
    }

    async fn restore_talkback_on(
        &self,
        instance: &AndroidRunningInstance,
        files: &AndroidTalkBackRestoreFiles,
        adb_path: &Path,
    ) {
        const FAILED: &str = "TalkBack restore at shutdown failed";
        let device = ("device", LogValue::id(instance.device_id.as_str()));
        let record = match files.load(&instance.device_id) {
            Ok(Some(record)) if AndroidTalkBackRestoreMoment::RuntimeShutdown.applies_to(&record) => record,
            Ok(_) => return,
            Err(error) => {
                SCREEN_READER.debug(FAILED, &[device, ("error", LogValue::error(&error))]);
                return;
            }
        };
        let script = record.settings.write_script();
        let mut command = AndroidCommand::new(adb_path, ["-s", instance.serial.as_str(), "shell", script.as_str()]);
        command.output_limit_bytes = 16 * 1_024;
        match self.command_runner.run(command, Duration::from_secs(10)).await {
            Ok(result) if result.termination.succeeded() => {
                if let Err(error) = files.remove(&instance.device_id) {
                    SCREEN_READER.debug(FAILED, &[device, ("error", LogValue::error(&error))]);
                }
            }
            Ok(_) => SCREEN_READER.debug(FAILED, &[device]),
            Err(error) => {
                let error = command_failure(&error, "android-talkback-restore");
                SCREEN_READER.debug(FAILED, &[device, ("error", LogValue::error(&error))]);
            }
        }
    }
}

impl Capabilities for AndroidDeviceAdapter {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn PhysicalDeviceWirelessUsing>(|| self.clone())
            .offer::<dyn PhysicalDevicePairingAdapter>(|| self.clone())
            .offer::<dyn AdbLocalNetworkEvidenceProviding>(|| self.clone());
    }
}

#[async_trait]
impl DeviceDiscoveryProvider for AndroidDeviceAdapter {
    fn adapter_id(&self) -> String {
        Self::ADAPTER_ID.to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(self.discover().await)
    }
}

#[async_trait]
impl SessionAdapter for AndroidDeviceAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidDevice
    }

    async fn probe_host_readiness(&self) -> TrailResult<HostReadinessProbe> {
        self.probe().await
    }

    /// The adb of the SDK, as it reports itself (`android_sdk`), `None` without a configured adb.
    async fn host_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        self.host_readiness_checks().toolchain_evidence().await
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if device_id.namespace() != DeviceNamespace::AndroidDevice {
            return Err(Self::device_not_found(device_id));
        }
        let devices = self.discover().await;
        devices
            .into_iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| Self::device_not_found(device_id))
    }

    async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        self.restart(device_id).await
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.create(device, token, policy).await
    }

    /// From the in-memory presence, never a device round trip.
    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        self.power_state_now(device_id)
    }

    async fn live_preferred_route_available(&self, device_id: &DeviceId) -> bool {
        self.preferred_route_available_now(device_id)
    }

    async fn live_unavailability(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        self.unavailability_now(device_id)
    }

    async fn device_returned(&self, device_id: &DeviceId) {
        locked(&self.returned_devices).insert(device_id.clone());
    }

    async fn recover_session_absence(&self, device_id: &DeviceId) -> SessionTeardownReport {
        self.recover(device_id).await
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        self.shut_down().await
    }
}

fn observation_of<'a>(
    devices: &'a [AndroidPhysicalDeviceObservation],
    device_id: &DeviceId,
) -> Option<&'a AndroidPhysicalDeviceObservation> {
    devices.iter().find(|device| device.device_id == *device_id)
}

#[cfg(test)]
mod tests;
