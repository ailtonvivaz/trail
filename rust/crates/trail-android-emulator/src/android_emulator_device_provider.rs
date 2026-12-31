//! The Android Emulator adapter: its devices, their life cycle and one warm Runner generation per
//! Session.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::join_all;
use trail_android::command::{
    AndroidCommand, CommandError, CommandErrorKind, CommandRunner, CommandTermination, SharedCommandRunner,
    SubprocessRunner,
};
use trail_android::emulator::discovery::EmulatorDiscovery;
use trail_android::emulator::resolver::EmulatorInstanceResolver;
use trail_android::emulator::silent::SilentEmulators;
use trail_android::log::{DEVICE as LOG, DEVICE_FRAME, SCREEN_READER};
use trail_android::tooling::{
    HostEnvironment, HostToolOverrides, HostToolResolution, HostToolResolver, HostToolSource, LocalHostToolFileSystem,
};
use trail_android::{
    AndroidApplicationContextProvider, AndroidApplicationProvider, AndroidDeviceChangeWaiter, AndroidDeviceListChanges,
    AndroidDisplayGeometryReader, AndroidHostFrameCapturing, AndroidLauncherSettleProbe, AndroidScreenshotCapturer,
    AndroidSubprocessApplicationContextEventStreamOpener, AndroidTalkBackRestoreFiles, AndroidTalkBackRestoreMoment,
    LauncherObservation, process_exit_waiter,
};
use trail_android_control::{
    AndroidEmulatorControlling, AndroidEmulatorFoldControlling, AndroidEmulatorInputting,
    AndroidEmulatorScreenCapturing,
};
use trail_android_runner::{
    AndroidRunnerArtifactMaterializer, AndroidRunnerArtifactMaterializing, AndroidRunnerGenerationState,
    AndroidRunnerInstaller, AndroidRunnerInstalling, AndroidRunnerLaunchContext, AndroidRunnerLaunchError,
    AndroidRunnerLaunchRequest, AndroidRunnerLauncher, AndroidRunnerLauncherParts, AndroidRunnerProcessSupervisor,
    AndroidRunnerRecovery, AndroidRunnerSessionCleanup, AndroidRunnerSessionOpener, AndroidRunnerSessionOpening,
    AndroidRunnerTeardown, AndroidRunnerUserStorageState, AndroidSubprocessRunnerProcessExecutor,
};
use trail_android_stream::{
    AndroidEmulatorScreenConnectionProvider, AndroidEmulatorScreenStreamConfiguration,
    AndroidEmulatorScreenStreamDependencies, AndroidEmulatorScreenStreamSource, AndroidEmulatorSessionHostFrameCapture,
    AndroidGeometryResolver, AndroidInterfaceRotationReader, AndroidLogcatDisplayRotationSignal,
    AndroidScreenStreamHub, AndroidScreenStreamHubbing, H264EncoderFactory, UnavailableH264EncoderFactory,
};
use trail_base::{
    Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, DevicePlatform, EventStream,
    OnDrop, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline,
};
use trail_device::{
    DeviceDeleteResult, DeviceDescriptor, DeviceDiscoveryProvider, DeviceObservedState, DeviceRestartResult,
    DeviceShellArtProviding, DeviceShellFrameDiagnosis, DeviceShellFrameRepairResult, DeviceShellFrameRepairing,
    DeviceStartResult, DeviceStopResult, DiagnosticField, HostPlatformConfiguration, HostPlatformSetup,
    HostPlatformSetupReason, HostReadinessEvidence, HostReadinessProbe, HostToolchainEvidence, SafeDiagnostic,
};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, DeviceShellFrameProvider, GenerationToken, PlatformDeviceFrame,
    SessionReadiness, SessionSetupFailure, SessionTeardownReport,
};
use trail_screen_recording::{ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::AndroidAVDHome;
use crate::android_avd_skin_inspector::{AndroidAVDSkinInspector, AndroidAVDSkinInspectorOptions};
use crate::android_device_frame_resolver::{
    AndroidAVDDeviceFrameResolver, AndroidAVDDeviceFrameResolverOptions, AndroidDeviceFrameResolving,
};
use crate::android_emulator_configuration::AndroidEmulatorConfiguration;
use crate::android_emulator_launcher::{
    AndroidEmulatorBootMode, AndroidEmulatorLaunching, AndroidEmulatorQuickbootSnapshot, LocalAndroidEmulatorLauncher,
};
use crate::android_emulator_session_connection::{
    AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts, AndroidSessionRestarter,
};
use crate::android_emulator_session_emulator_connection::{
    AndroidEmulatorConnectionAttaching, AndroidEmulatorSessionConnections, AndroidEmulatorSessionEmulatorConnection,
    emulator_control_endpoint,
};
use crate::device_art::{AndroidDeviceArtManifest, AndroidDeviceArtStore, GitilesDeviceArtFetcher};
use crate::fold::{AndroidADBFoldGuestReader, AndroidFoldLayoutProbe, AndroidHostFoldController};
use crate::text::{lines, trim_horizontal};
use trail_android::{command_failure, display_read_error};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole, so a panic elsewhere cannot corrupt it.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Whether an AVD is installed under an AVD home (its folder holds `config.ini`).
pub type AndroidAVDInstalledCheck = Arc<dyn Fn(&str, &Path) -> bool + Send + Sync>;

/// How long an Emulator adb no longer lists may take to close by itself.
const EXIT_AFTER_ADB_LOST_IT: Duration = Duration::from_secs(10);

/// The host the daemon's adapter runs on: where its tools are, how it hears about adb's device
/// list, and how it encodes the mirror. [`Default`] is this process's host.
pub struct AndroidEmulatorAdapterHost {
    pub configuration: AndroidEmulatorConfiguration,
    pub overrides: HostToolOverrides,
    pub environment: HostEnvironment,
    pub session_connections: Arc<AndroidEmulatorSessionConnections>,
    /// adb's device-list change signal; `None` keeps the start/restart waits on the poll interval.
    pub device_changes: Option<AndroidDeviceListChanges>,
    /// The mirror's H.264 encoder; a host without one refuses the Emulator's mirror.
    pub encoder_factory: Arc<dyn H264EncoderFactory>,
    /// Writes the sound of a recording; a host without it says the sound could not be captured.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
    /// Starts the Emulators; by default each one plays its own sound.
    pub emulator_launcher: Option<Arc<dyn AndroidEmulatorLaunching>>,
    pub clock: SharedClock,
}

impl Default for AndroidEmulatorAdapterHost {
    fn default() -> Self {
        Self {
            configuration: AndroidEmulatorConfiguration::development_default(),
            overrides: HostToolOverrides::default(),
            environment: HostEnvironment::process(),
            session_connections: AndroidEmulatorSessionConnections::process(),
            device_changes: None,
            encoder_factory: Arc::new(UnavailableH264EncoderFactory),
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            emulator_launcher: None,
            clock: ContinuousRuntimeClock::shared(),
        }
    }
}

/// What the adapter is made of. [`AndroidEmulatorAdapterParts::new`] fills every part a test does
/// not replace.
pub struct AndroidEmulatorAdapterParts {
    pub configuration: AndroidEmulatorConfiguration,
    pub tools: Option<HostToolResolution>,
    /// No tools because the host has no Android SDK at all (an optional platform), as opposed to a
    /// broken one.
    pub absent_sdk: bool,
    pub host_tool_diagnostic: Option<SafeDiagnostic>,
    pub command_runner: SharedCommandRunner,
    pub artifact_materializer: Arc<dyn AndroidRunnerArtifactMaterializing>,
    pub installer: Arc<dyn AndroidRunnerInstalling>,
    pub process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    pub session_opener: Arc<dyn AndroidRunnerSessionOpening>,
    pub screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    /// The AVD skin reader; by default one over this host's files and the adapter's art store.
    pub device_frame_resolver: Option<Arc<dyn AndroidDeviceFrameResolving>>,
    /// The skin diagnosis and repair; by default one over this host's files and the adapter's art
    /// store.
    pub skin_inspector: Option<AndroidAVDSkinInspector>,
    pub emulator_launcher: Option<Arc<dyn AndroidEmulatorLaunching>>,
    pub session_connections: Arc<AndroidEmulatorSessionConnections>,
    pub device_changes: Option<AndroidDeviceListChanges>,
    /// The AVD home the discovery, the quickboot snapshot and the delete read; by default
    /// [`AndroidAVDHome::directory`].
    pub avd_directory: PathBuf,
    pub avd_is_installed: Option<AndroidAVDInstalledCheck>,
    /// The Emulators that cannot answer while this adapter saves or turns them off.
    pub silent_emulators: SilentEmulators,
    pub encoder_factory: Arc<dyn H264EncoderFactory>,
    /// Writes the sound of a recording; a host without it says the sound could not be captured.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
    pub clock: SharedClock,
    pub state: Arc<AndroidRunnerGenerationState>,
}

impl AndroidEmulatorAdapterParts {
    pub fn new(
        configuration: AndroidEmulatorConfiguration,
        tools: Option<HostToolResolution>,
        command_runner: SharedCommandRunner,
        clock: SharedClock,
    ) -> Self {
        Self {
            configuration,
            tools,
            absent_sdk: false,
            host_tool_diagnostic: None,
            artifact_materializer: Arc::new(AndroidRunnerArtifactMaterializer::new()),
            installer: Arc::new(AndroidRunnerInstaller::new(command_runner.clone())),
            process_supervisor: Arc::new(AndroidRunnerProcessSupervisor::new(
                Arc::new(AndroidSubprocessRunnerProcessExecutor::new(command_runner.clone())),
                command_runner.clone(),
                clock.clone(),
            )),
            session_opener: Arc::new(AndroidRunnerSessionOpener::new(clock.clone())),
            screenshot_capturer: Arc::new(AndroidScreenshotCapturer::new()),
            device_frame_resolver: None,
            skin_inspector: None,
            emulator_launcher: None,
            session_connections: AndroidEmulatorSessionConnections::process(),
            device_changes: None,
            avd_directory: AndroidAVDHome::directory(),
            avd_is_installed: None,
            silent_emulators: SilentEmulators::default(),
            encoder_factory: Arc::new(UnavailableH264EncoderFactory),
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            command_runner,
            clock,
            state: Arc::new(AndroidRunnerGenerationState::new("Android Emulator")),
        }
    }
}

/// Android Emulator adapter backed by one authenticated, warm Runner generation per device.
pub struct AndroidEmulatorAdapter {
    this: Weak<Self>,
    configuration: AndroidEmulatorConfiguration,
    /// Where this adapter publishes each generation's Emulator connection for the Tools.
    session_connections: Arc<AndroidEmulatorSessionConnections>,
    sdk: OnceLock<EmulatorSdk>,
    tool_source: ToolSource,
    avd_is_installed: Option<AndroidAVDInstalledCheck>,
    command_runner: SharedCommandRunner,
    silent_emulators: SilentEmulators,
    artifact_materializer: Arc<dyn AndroidRunnerArtifactMaterializing>,
    installer: Arc<dyn AndroidRunnerInstalling>,
    process_supervisor: Arc<AndroidRunnerProcessSupervisor>,
    /// Devices that were out of this daemon's hands since their last generation
    /// (`SessionAdapter::device_returned`): their next Session checks the Runner install again.
    returned_devices: Mutex<HashSet<DeviceId>>,
    session_opener: Arc<dyn AndroidRunnerSessionOpening>,
    screenshot_capturer: Arc<AndroidScreenshotCapturer>,
    /// One art store for the mirror and the repair: Android Studio's art for a hardware profile
    /// without a local skin, downloaded on demand into Trail's data folder.
    art_store: Arc<AndroidDeviceArtStore>,
    device_frame_resolver: Arc<dyn AndroidDeviceFrameResolving>,
    skin_inspector: AndroidAVDSkinInspector,
    emulator_launcher: Arc<dyn AndroidEmulatorLaunching>,
    encoder_factory: Arc<dyn H264EncoderFactory>,
    sounds: Arc<dyn ScreenVideoSoundFiles>,
    clock: SharedClock,
    state: Arc<AndroidRunnerGenerationState>,
    /// adb's device-list change signal; `None` keeps the start/restart waits on the poll interval.
    device_changes: Option<AndroidDeviceListChanges>,
    avd_directory: PathBuf,
}

/// Discovery and lifecycle commands must use the same adb.
struct EmulatorSdk {
    tools: HostToolResolution,
    discovery: EmulatorDiscovery<SharedCommandRunner>,
    instance_resolver: Arc<EmulatorInstanceResolver<SharedCommandRunner>>,
}

enum ToolSource {
    Host(HostToolOverrides, HostEnvironment),
    Injected(MissingTools),
}

#[derive(Clone)]
struct MissingTools {
    absent_sdk: bool,
    diagnostic: Option<SafeDiagnostic>,
}

/// Why one device's TalkBack could not be put back at shutdown.
enum RestoreFailure {
    Files(std::io::Error),
    Trail(TrailError),
}

impl From<std::io::Error> for RestoreFailure {
    fn from(error: std::io::Error) -> Self {
        Self::Files(error)
    }
}

impl From<TrailError> for RestoreFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

/// Why a reboot failed: a Trail error, or an `adb reboot` that could not run at all, which the
/// restart and the restart inside a Session each name in their own terms.
enum RebootFailure {
    Trail(TrailError),
    Command(CommandError),
}

impl From<TrailError> for RebootFailure {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

/// What a Session setup has started so far, for its rollback.
#[derive(Default)]
struct SetupProgress {
    cleanup: Option<Arc<AndroidRunnerSessionCleanup>>,
    reserved: bool,
}

impl AndroidEmulatorAdapter {
    pub const ADAPTER_ID: &'static str = "android-emulator";
    pub const TALKBACK_RESTORE_TIMEOUT_NANOSECONDS: u64 = 10_000_000_000;
    const STYLUS_HANDWRITING_TIMEOUT_NANOSECONDS: u64 = 5_000_000_000;
    /// `null` is a setting nobody wrote.
    const STYLUS_HANDWRITING_OFF_SCRIPT: &str = "if [ \"$(settings get secure stylus_handwriting_enabled)\" = null ]; \
         then settings put secure stylus_handwriting_enabled 0; fi";

    /// The adapter of this host: its tools resolved from `host`, and every other part at its
    /// default.
    pub fn new(host: AndroidEmulatorAdapterHost) -> Arc<Self> {
        Self::from_host(host, Arc::new(SubprocessRunner), AndroidAVDHome::directory())
    }

    pub fn from_host(
        host: AndroidEmulatorAdapterHost,
        runner: SharedCommandRunner,
        avd_directory: PathBuf,
    ) -> Arc<Self> {
        let mut parts = AndroidEmulatorAdapterParts::new(host.configuration, None, runner, host.clock);
        parts.avd_directory = avd_directory;
        parts.session_connections = host.session_connections;
        parts.device_changes = host.device_changes;
        parts.encoder_factory = host.encoder_factory;
        parts.sounds = host.sounds;
        parts.emulator_launcher = host.emulator_launcher;
        parts.silent_emulators = SilentEmulators::process();
        Self::build(parts, ToolSource::Host(host.overrides, host.environment))
    }

    pub fn from_parts(mut parts: AndroidEmulatorAdapterParts) -> Arc<Self> {
        let missing = MissingTools { absent_sdk: parts.absent_sdk, diagnostic: parts.host_tool_diagnostic.take() };
        Self::build(parts, ToolSource::Injected(missing))
    }

    fn build(parts: AndroidEmulatorAdapterParts, tool_source: ToolSource) -> Arc<Self> {
        let avd_directory = parts.avd_directory;
        let art_store = AndroidDeviceArtStore::with(
            &parts.configuration.data_directory,
            AndroidDeviceArtManifest::pinned().clone(),
            Arc::new(GitilesDeviceArtFetcher::default()),
            AndroidDeviceArtStore::RETRY_DELAY,
            parts.clock.clone(),
        );
        let device_frame_resolver = parts.device_frame_resolver.unwrap_or_else(|| {
            Arc::new(AndroidAVDDeviceFrameResolver::new(AndroidAVDDeviceFrameResolverOptions {
                avd_directory: Some(avd_directory.clone()),
                art_store: Some(art_store.clone()),
                ..Default::default()
            }))
        });
        let skin_inspector = parts.skin_inspector.unwrap_or_else(|| {
            AndroidAVDSkinInspector::new(AndroidAVDSkinInspectorOptions {
                avd_directory: Some(avd_directory.clone()),
                art_store: Some(art_store.clone()),
                ..Default::default()
            })
        });
        let adapter = Arc::new_cyclic(|this| Self {
            this: this.clone(),
            sdk: OnceLock::new(),
            tool_source,
            avd_is_installed: parts.avd_is_installed,
            configuration: parts.configuration,
            session_connections: parts.session_connections,
            command_runner: parts.command_runner,
            silent_emulators: parts.silent_emulators,
            artifact_materializer: parts.artifact_materializer,
            installer: parts.installer,
            process_supervisor: parts.process_supervisor,
            returned_devices: Mutex::default(),
            session_opener: parts.session_opener,
            screenshot_capturer: parts.screenshot_capturer,
            art_store,
            device_frame_resolver,
            skin_inspector,
            emulator_launcher: parts
                .emulator_launcher
                .unwrap_or_else(|| Arc::new(LocalAndroidEmulatorLauncher::new(avd_directory.clone()))),
            avd_directory,
            encoder_factory: parts.encoder_factory,
            sounds: parts.sounds,
            clock: parts.clock,
            state: parts.state,
            device_changes: parts.device_changes,
        });
        if let Some(tools) = parts.tools {
            adapter.initialize_sdk(tools);
        }
        adapter
    }

    fn initialize_sdk(&self, tools: HostToolResolution) -> &EmulatorSdk {
        self.sdk.get_or_init(|| {
            let mut discovery =
                EmulatorDiscovery::new(tools.clone(), self.command_runner.clone(), self.avd_directory.clone())
                    .with_silent(self.silent_emulators.clone());
            if let Some(check) = self.avd_is_installed.clone() {
                discovery = discovery.with_installed_check(move |name, directory| check(name, directory));
            }
            let resolver = EmulatorInstanceResolver::new(&tools.adb.executable_path, self.command_runner.clone())
                .with_silent(self.silent_emulators.clone());
            EmulatorSdk { tools, discovery, instance_resolver: Arc::new(resolver) }
        })
    }

    /// Setup can install the SDK while the daemon runs. Only cache a complete toolchain.
    fn resolve_sdk(&self) -> Result<&EmulatorSdk, MissingTools> {
        if let Some(sdk) = self.sdk.get() {
            return Ok(sdk);
        }
        let (overrides, environment) = match &self.tool_source {
            ToolSource::Host(overrides, environment) => (overrides, environment),
            ToolSource::Injected(missing) => return Err(missing.clone()),
        };
        match HostToolResolver::new(LocalHostToolFileSystem).resolve(overrides, environment) {
            Ok(tools) => Ok(self.initialize_sdk(tools)),
            Err(error) => {
                let absent_sdk = error.indicates_absent_sdk(environment, |directory| Path::new(directory).is_dir());
                LOG.debug(
                    "Android host tools unavailable",
                    &[
                        ("error.code", LogValue::private(error.code())),
                        ("tool", LogValue::public(error.tool.name())),
                        ("attempts", LogValue::public(error.search_attempts.len())),
                        ("sdk.absent", LogValue::public(absent_sdk)),
                    ],
                );
                let diagnostic = SafeDiagnostic::new(
                    error.code(),
                    error.message,
                    vec![
                        DiagnosticField::new("tool", error.tool.name()),
                        DiagnosticField::new("searchAttemptCount", error.search_attempts.len().to_string()),
                    ],
                );
                Err(MissingTools { absent_sdk, diagnostic: Some(diagnostic) })
            }
        }
    }

    pub fn configuration(&self) -> &AndroidEmulatorConfiguration {
        &self.configuration
    }

    pub fn command_runner(&self) -> SharedCommandRunner {
        self.command_runner.clone()
    }

    /// Tools must address the same adb and running instance as discovery and the Session.
    pub fn tool_resolver(&self) -> Result<&EmulatorInstanceResolver<SharedCommandRunner>, SafeDiagnostic> {
        self.resolve_sdk().map(|sdk| sdk.instance_resolver.as_ref()).map_err(|missing| {
            missing.diagnostic.unwrap_or_else(|| {
                SafeDiagnostic::new("android_adb_unavailable", "Android host tooling is unavailable.", Vec::new())
            })
        })
    }

    fn require_sdk(&self) -> TrailResult<&EmulatorSdk> {
        self.resolve_sdk().map_err(|missing| Self::unavailable_host_tools(missing.diagnostic.as_ref()))
    }

    fn strong(&self) -> Arc<Self> {
        self.this.upgrade().expect("the adapter only exists inside the Arc its constructor returned")
    }

    /// Forgets the healthy install remembered for `serial` when the device came back from another
    /// Trail or a disconnection: that Trail may have put its own Runner there.
    async fn forget_install_if_returned(&self, device_id: &DeviceId, serial: &str) {
        if !locked(&self.returned_devices).remove(device_id) {
            return;
        }
        trail_android::log::RUNNER.debug(
            "android_runner_install_record_forgotten",
            &[("device", LogValue::public(device_id.clone())), ("why", LogValue::public("device_returned"))],
        );
        self.installer.invalidate(serial).await;
    }

    async fn discover(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.require_sdk()?.discovery.discover(self.clock.now()).await
    }

    fn resolved_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        let tools = &self.resolve_sdk().ok()?.tools;
        let sdk_root = tools.sdk_root_path();
        let selection = match tools.emulator.source {
            HostToolSource::AndroidHome => "android_home",
            HostToolSource::AndroidSdkRoot => "android_sdk_root",
            HostToolSource::ExplicitOverride => "explicit_override",
            HostToolSource::Path(_) => "path",
            HostToolSource::PackageManager(_) => "package_manager",
            HostToolSource::KnownLocation => "known_location",
        };
        let version = Self::read_sdk_revision(&sdk_root).unwrap_or_else(|| "detected".to_owned());
        Some(HostToolchainEvidence::new(selection, sdk_root.to_string_lossy(), version))
    }

    fn read_sdk_revision(sdk_root: &Path) -> Option<String> {
        let candidates =
            [sdk_root.join("platform-tools/source.properties"), sdk_root.join("emulator/source.properties")];
        for file in candidates {
            let Ok(text) = std::fs::read_to_string(&file) else { continue };
            for raw_line in lines(&text) {
                let line = trim_horizontal(raw_line);
                if let Some(value) = line.strip_prefix("Pkg.Revision=") {
                    let value = trim_horizontal(value);
                    if !value.is_empty() {
                        return Some(value.to_owned());
                    }
                }
            }
        }
        None
    }

    async fn resolve(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "The device does not belong to the Android Emulator adapter.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        self.discover().await?.into_iter().find(|device| device.device_id == *device_id).ok_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotFound, "The Android Emulator was not found.")
                .detail("deviceId", device_id.as_str())
        })
    }

    /// Boots from the AVD's quickboot snapshot when it has one and `cold_boot` is false. The first
    /// cold boot of an AVD (or one after the Emulator refused the snapshot) saves it once the guest
    /// is ready. The snapshot never makes a boot fail: any refusal or failed save ends in a usable
    /// cold boot.
    async fn start(&self, device_id: &DeviceId, cold_boot: bool) -> TrailResult<DeviceStartResult> {
        let initial = self.resolve(device_id).await?;
        if initial.observed_state == DeviceObservedState::Started {
            // A running Emulator cannot change how it booted: say so instead of reporting a start
            // that changed nothing.
            if cold_boot {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The Android Emulator is already running, so it cannot boot cold. Stop it first, then start it with a cold boot.",
                )
                .detail("deviceId", device_id.as_str()));
            }
            return Ok(DeviceStartResult { device: initial, already_started: true });
        }
        if initial.observed_state != DeviceObservedState::Stopped
            && initial.observed_state != DeviceObservedState::Transitioning
        {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android Emulator cannot be started from its current state.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        let tools = &self.require_sdk()?.tools;

        let mut boot_mode = None;
        if initial.observed_state == DeviceObservedState::Stopped {
            boot_mode = Some(
                self.emulator_launcher
                    .launch(&tools.emulator.executable_path, device_id.native_identifier(), cold_boot)
                    .await?,
            );
        }

        let started = self.clock.now();
        let discovery_deadline = started.saturating_add(self.configuration.boot_timeout_nanoseconds);
        let mut deadline = discovery_deadline;
        let change_waiter = self.change_waiter();
        let _stop_waiter = OnDrop::new(|| {
            if let Some(waiter) = &change_waiter {
                waiter.stop();
            }
        });
        while self.clock.now() < deadline {
            let observed = self.discover().await?.into_iter().find(|device| device.device_id == *device_id);
            if let Some(observed) = &observed
                && observed.observed_state == DeviceObservedState::Started
                && observed.session_readiness == SessionReadiness::Ready
            {
                self.await_launcher_settled(device_id, deadline).await;
                if let Some(boot_mode) = boot_mode {
                    self.discard_refused_quickboot_snapshot(device_id, boot_mode).await;
                    // A restored guest can come back with Android hung: adb answers and nothing
                    // else does. The stop drops that state, and the boot goes cold.
                    if boot_mode == AndroidEmulatorBootMode::Snapshot && !self.guest_answers(device_id).await {
                        self.stop(device_id).await?;
                        return Box::pin(self.start(device_id, true)).await;
                    }
                    self.turn_off_stylus_handwriting(device_id).await;
                }
                return Ok(DeviceStartResult { device: observed.clone(), already_started: false });
            }
            if boot_mode.is_some()
                && !Self::boot_in_flight(observed.as_ref())
                && self.emulator_launcher.closed_early(device_id.native_identifier()).await
            {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android Emulator closed before Android started.",
                )
                .retryable(true)
                .detail("reason", "emulator_exited")
                .detail("deviceId", device_id.as_str()));
            }
            // Anchor both deadlines to the launch so a stuck guest cannot renew its wait.
            deadline = match (boot_mode, self.configuration.cold_boot_timeout_nanoseconds) {
                (Some(AndroidEmulatorBootMode::Cold), Some(timeout)) if Self::boot_in_flight(observed.as_ref()) => {
                    discovery_deadline.max(started.saturating_add(timeout))
                }
                _ => discovery_deadline,
            };
            self.await_boot_progress(observed.as_ref(), change_waiter.as_ref()).await;
        }

        Err(TrailError::new(
            TrailErrorCode::Timeout,
            "The Android Emulator did not become ready before the start deadline.",
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str()))
    }

    fn change_waiter(&self) -> Option<AndroidDeviceChangeWaiter> {
        self.device_changes.as_ref().map(|changes| AndroidDeviceChangeWaiter::new(changes(), self.clock.clone()))
    }

    /// A snapshot the Emulator refused (the AVD's hardware changed since the save) is dropped: the
    /// boot went cold, and the stop that ends this run saves a new one.
    async fn discard_refused_quickboot_snapshot(&self, device_id: &DeviceId, boot_mode: AndroidEmulatorBootMode) {
        if boot_mode != AndroidEmulatorBootMode::Snapshot {
            return;
        }
        let avd_name = device_id.native_identifier();
        if self.emulator_launcher.restored_snapshot(avd_name).await != Some(false) {
            return;
        }
        LOG.debug(
            "Emulator did not restore the quickboot snapshot; dropping it",
            &[("avd", LogValue::private(avd_name))],
        );
        AndroidEmulatorQuickbootSnapshot::discard(avd_name, &self.avd_directory);
    }

    /// False only when Android lets a harmless request run out of time: its activity manager is hung,
    /// so no app opens and no Session starts. Any other outcome is not this check's to judge.
    async fn guest_answers(&self, device_id: &DeviceId) -> bool {
        let Ok(EmulatorSdk { tools, instance_resolver, .. }) = self.resolve_sdk() else { return true };
        let Ok(serial) = instance_resolver.resolve_lifecycle_serial(device_id).await else { return true };
        let runner = AndroidRunnerLaunchRequest::RUNNER_APPLICATION_ID;
        let answered = self
            .command_runner
            .run(
                AndroidCommand::new(
                    &tools.adb.executable_path,
                    ["-s", serial.as_str(), "shell", "am", "force-stop", runner],
                ),
                Duration::from_nanos(self.configuration.guest_answer_timeout_nanoseconds),
            )
            .await;
        let hung = matches!(&answered, Err(error) if error.kind == CommandErrorKind::TimedOut);
        if hung {
            LOG.warning(
                "Android does not answer inside the Emulator; its state is not kept",
                &[("device", LogValue::public(device_id.clone()))],
            );
        }
        !hung
    }

    /// Touches the Emulator injects can make the keyboard take the screen for a stylus one: it then
    /// covers the app with its handwriting tutorial until the guest restarts. A choice already made
    /// on the device stays. Best effort: a failure is logged and the start goes on.
    async fn turn_off_stylus_handwriting(&self, device_id: &DeviceId) {
        let Ok(EmulatorSdk { tools, instance_resolver, .. }) = self.resolve_sdk() else { return };
        let written: TrailResult<()> = async {
            let serial = instance_resolver.resolve_lifecycle_serial(device_id).await?;
            let result = self
                .command_runner
                .run(
                    AndroidCommand::new(
                        &tools.adb.executable_path,
                        ["-s", serial.as_str(), "shell", Self::STYLUS_HANDWRITING_OFF_SCRIPT],
                    ),
                    Duration::from_nanos(Self::STYLUS_HANDWRITING_TIMEOUT_NANOSECONDS),
                )
                .await
                .map_err(|error| command_failure(&error, "android-stylus-handwriting"))?;
            if !result.termination.succeeded() {
                LOG.debug(
                    "Stylus handwriting was not turned off",
                    &[
                        ("device", LogValue::public(device_id.clone())),
                        ("adb.exit", LogValue::public(Self::exit_code(result.termination))),
                        ("stderr", LogValue::private(&result.standard_error)),
                    ],
                );
            }
            Ok(())
        }
        .await;
        if let Err(error) = written {
            LOG.debug(
                "Stylus handwriting was not turned off",
                &[("device", LogValue::public(device_id.clone())), ("error", LogValue::error(&error))],
            );
        }
    }

    /// `adb emu avd snapshot save`. True when the Emulator confirmed it. Best effort: a failure is
    /// logged, never returned, and what is on disk stays until the Emulator is off, since removing
    /// it here could cut a write still in flight.
    async fn save_quickboot_snapshot(&self, device_id: &DeviceId) -> bool {
        let Ok(EmulatorSdk { tools, instance_resolver, .. }) = self.resolve_sdk() else { return false };
        let avd_name = device_id.native_identifier();
        let saved: TrailResult<bool> = async {
            let serial = instance_resolver.resolve_lifecycle_serial(device_id).await?;
            // The guest and the console stop until the snapshot is on disk.
            let _silent = self.silent_emulators.silence(&serial, avd_name);
            let command = self
                .command_runner
                .run(
                    AndroidCommand::new(
                        &tools.adb.executable_path,
                        [
                            "-s",
                            serial.as_str(),
                            "emu",
                            "avd",
                            "snapshot",
                            "save",
                            AndroidEmulatorQuickbootSnapshot::NAME,
                        ],
                    ),
                    Duration::from_nanos(self.configuration.stop_timeout_nanoseconds),
                )
                .await
                .map_err(|error| command_failure(&error, "android-emulator-snapshot-save"))?;
            // The console answers `OK` on success and `KO: <reason>` otherwise, with exit status 0.
            let output = &command.standard_output;
            let output_lines: Vec<&str> = lines(output).map(trim_horizontal).collect();
            if !command.termination.succeeded()
                || !output_lines.contains(&"OK")
                || output_lines.iter().any(|line| line.starts_with("KO"))
            {
                LOG.debug(
                    "Quickboot snapshot save failed",
                    &[("avd", LogValue::private(avd_name)), ("output", LogValue::private(output))],
                );
                return Ok(false);
            }
            Ok(true)
        }
        .await;
        saved.unwrap_or_else(|error| {
            LOG.debug(
                "Quickboot snapshot save failed",
                &[("avd", LogValue::private(avd_name)), ("error", LogValue::error(&error))],
            );
            false
        })
    }

    /// The Emulator process this Session runs on: the discovery file's, else the one this daemon
    /// launched. `None` when neither is known (an Emulator started elsewhere that wrote no file).
    async fn emulator_launch_identity(&self, serial: &str, avd_name: &str) -> Option<String> {
        if let Some(endpoint) = emulator_control_endpoint(serial) {
            return Some(endpoint.process_id.to_string());
        }
        self.emulator_launcher.process_identifier(avd_name).await.map(|process_id| process_id.to_string())
    }

    /// The Emulator is off. Without a snapshot of this run (the Emulator refuses one while an app
    /// draws with Vulkan, for example) the one on disk is of an earlier run, and restoring it would
    /// undo everything done since: it goes, and the next boot is cold, with the disk as it is now.
    fn stopped(&self, device: DeviceDescriptor, saved: bool) -> DeviceStopResult {
        if !saved {
            let avd_name = device.device_id.native_identifier();
            LOG.notice(
                "Android Emulator stopped without saving its state; the next boot is cold",
                &[("avd", LogValue::private(avd_name))],
            );
            AndroidEmulatorQuickbootSnapshot::discard(avd_name, &self.avd_directory);
        }
        DeviceStopResult { device, already_stopped: false }
    }

    /// Turns the Emulator off, whatever state it is in: asked first, so it saves and closes by
    /// itself, and ended by force when it does not answer or does not go.
    async fn stop(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let avd_name = device_id.native_identifier();
        let error = match self.ask_to_stop(device_id).await {
            Ok(result) => {
                // adb loses a hung Emulator before its process ends, and then it reads as off.
                let hung = result.already_stopped
                    && self.emulator_launcher.end_process(avd_name, EXIT_AFTER_ADB_LOST_IT).await;
                return Ok(if hung { self.stopped(result.device, false) } else { result });
            }
            Err(error) => error,
        };
        LOG.warning(
            "Android Emulator did not turn off when asked",
            &[("device", LogValue::public(device_id.clone())), ("error", LogValue::private(&error))],
        );
        if !self.emulator_launcher.end_process(avd_name, Duration::ZERO).await {
            return Err(error);
        }
        // adb lists the Emulator for a moment after its process ends.
        let deadline = self.clock.now().saturating_add(self.configuration.stop_timeout_nanoseconds);
        loop {
            let observed = self.resolve(device_id).await?;
            if observed.observed_state == DeviceObservedState::Stopped {
                return Ok(self.stopped(observed, false));
            }
            if self.clock.now() >= deadline {
                return Err(error);
            }
            self.clock.sleep_for(Duration::from_nanos(self.configuration.stop_poll_interval_nanoseconds)).await;
        }
    }

    async fn ask_to_stop(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let initial = self.resolve(device_id).await?;
        if initial.observed_state == DeviceObservedState::Stopped {
            return Ok(DeviceStopResult { device: initial, already_stopped: true });
        }
        if initial.observed_state != DeviceObservedState::Started
            && initial.observed_state != DeviceObservedState::Transitioning
        {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android Emulator cannot be stopped from its current state.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        let EmulatorSdk { tools, instance_resolver, .. } = self.require_sdk()?;

        let serial = instance_resolver.resolve_lifecycle_serial(device_id).await?;
        // The next boot restores the snapshot, so it has to hold what the user did. Only a guest
        // that finished booting and still answers can be saved.
        let saved = initial.observed_state == DeviceObservedState::Started
            && initial.session_readiness == SessionReadiness::Ready
            && self.guest_answers(device_id).await
            && self.save_quickboot_snapshot(device_id).await;
        // A refused kill is not a failed stop when the Emulator is already off or on its way down
        // (a second quit, a guest that powered itself off): the wait below confirms it. Any other
        // refusal is retried once, then reported with adb's own status and output.
        let mut attempt = 0;
        // Told to go, it answers nothing until its process ends.
        let _silent = loop {
            attempt += 1;
            let silent = self.silent_emulators.silence(&serial, device_id.native_identifier());
            let command = self
                .command_runner
                .run(
                    AndroidCommand::new(&tools.adb.executable_path, ["-s", serial.as_str(), "emu", "kill"]),
                    Duration::from_nanos(self.configuration.stop_timeout_nanoseconds),
                )
                .await
                .map_err(|error| command_failure(&error, "android-emulator-kill"))?;
            if command.termination.succeeded() {
                break Some(silent);
            }
            drop(silent);
            let status = Self::describe(command.termination);
            LOG.warning(
                "Android Emulator shutdown command failed",
                &[
                    ("device", LogValue::public(device_id.clone())),
                    ("attempt", LogValue::public(attempt)),
                    ("adb.exit", LogValue::public(Self::exit_code(command.termination))),
                    ("adb.signal", LogValue::public(Self::signal(command.termination))),
                    ("stdout", LogValue::private(&command.standard_output)),
                    ("stderr", LogValue::private(&command.standard_error)),
                ],
            );
            let refreshed = self.resolve(device_id).await?;
            if refreshed.observed_state == DeviceObservedState::Stopped {
                return Ok(self.stopped(refreshed, saved));
            }
            // Still refused after a retry while the state is changing: the Emulator is on its way
            // down, and the wait below says whether it got there.
            if refreshed.observed_state == DeviceObservedState::Transitioning && attempt >= 2 {
                break None;
            }
            if attempt >= 2 {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android Emulator shutdown command failed.",
                )
                .retryable(true)
                .detail("deviceId", device_id.as_str())
                .detail("serial", &serial)
                .detail("adbStatus", status));
            }
            self.clock.sleep_for(Duration::from_nanos(self.configuration.stop_poll_interval_nanoseconds)).await;
        };

        let deadline = self.clock.now().saturating_add(self.configuration.stop_timeout_nanoseconds);
        // An Emulator this daemon launched has a known pid: wait for its exit instead of polling.
        // One started outside Trail has none and keeps the poll below, which also confirms the
        // stopped state once the process is gone.
        if let Some(process_id) = self.emulator_launcher.process_identifier(device_id.native_identifier()).await {
            // A timeout is not an error here: the confirmation loop below reads the real state and
            // raises the stop timeout with its details.
            let _exited = process_exit_waiter::wait_for_exit(
                process_id,
                Duration::from_nanos(self.configuration.stop_timeout_nanoseconds),
                self.clock.as_ref(),
            )
            .await;
        }
        while self.clock.now() < deadline {
            let observed = self.resolve(device_id).await?;
            if observed.observed_state == DeviceObservedState::Stopped {
                return Ok(self.stopped(observed, saved));
            }
            self.clock.sleep_for(Duration::from_nanos(self.configuration.stop_poll_interval_nanoseconds)).await;
        }

        Err(TrailError::new(TrailErrorCode::Timeout, "The Android Emulator did not stop before the shutdown deadline.")
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("serial", serial))
    }

    fn exit_code(termination: CommandTermination) -> i64 {
        match termination {
            CommandTermination::Exited(code) => i64::from(code),
            CommandTermination::Signaled(_) => -1,
        }
    }

    fn signal(termination: CommandTermination) -> i64 {
        match termination {
            CommandTermination::Signaled(signal) => i64::from(signal),
            CommandTermination::Exited(_) => 0,
        }
    }

    fn describe(termination: CommandTermination) -> String {
        match termination {
            CommandTermination::Exited(code) => format!("exited {code}"),
            CommandTermination::Signaled(signal) => format!("signaled {signal}"),
        }
    }

    /// Deletes the AVD: its folder and its `<name>.ini` pointer, under the AVD home the discovery
    /// reads (`AndroidAVDHome`), the way the setup writes them (no `avdmanager`, so no Java). The
    /// Emulator must be stopped (the Runtime stops it before calling here).
    async fn delete(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        // The Runtime stopped it just now and the emulator process may still be exiting: wait a
        // moment for the discovered state to say stopped before refusing.
        let mut initial = self.resolve(device_id).await?;
        for _ in 0..20 {
            if initial.observed_state == DeviceObservedState::Stopped {
                break;
            }
            self.clock.sleep_for(Duration::from_nanos(self.configuration.stop_poll_interval_nanoseconds)).await;
            initial = self.resolve(device_id).await?;
        }
        if initial.observed_state != DeviceObservedState::Stopped {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android Emulator must be stopped before it is deleted.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        let avd_name = device_id.native_identifier();
        let avd_home = &self.avd_directory;
        let folder = trail_android::emulator::avd::avd_folder(avd_name, avd_home);
        let pointer = avd_home.join(format!("{avd_name}.ini"));
        // The `.ini` declares the folder (`path=`): never remove a recursive tree it merely points
        // at. Only an AVD folder (`*.avd` holding its `config.ini`) goes; anything else is refused.
        let folder_exists = folder.exists();
        let is_avd_folder =
            folder.extension().is_some_and(|extension| extension == "avd") && folder.join("config.ini").exists();
        if folder_exists && !is_avd_folder {
            LOG.debug(
                "AVD delete refused: declared folder is not an AVD folder",
                &[("avd", LogValue::private(avd_name)), ("path", LogValue::private(folder.display()))],
            );
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android Emulator's `.ini` points at a folder that is not an AVD folder, so Trail will not delete it. Delete the emulator in Android Studio.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        // The folder first, the pointer last: a crash never leaves a pointer to a folder that is
        // half removed, and a retry finds nothing left to remove.
        if let Err(error) = Self::remove_if_present(&folder).and_then(|()| Self::remove_if_present(&pointer)) {
            LOG.debug(
                "AVD could not be deleted",
                &[
                    ("avd", LogValue::private(avd_name)),
                    ("path", LogValue::private(folder.display())),
                    ("error", LogValue::error(&error)),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator could not be deleted: its files could not be removed. Close what uses them and try again.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        if self.discover().await?.iter().any(|device| device.device_id == *device_id) {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator is still listed after it was deleted.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        Ok(DeviceDeleteResult { device_id: device_id.clone(), was_running: false })
    }

    /// Removes a file, a link or a whole folder; one that is already gone (a retry after a partial
    /// delete) is no failure.
    fn remove_if_present(path: &Path) -> std::io::Result<()> {
        let removed = match std::fs::symlink_metadata(path) {
            Ok(metadata) if metadata.is_dir() => std::fs::remove_dir_all(path),
            Ok(_) => std::fs::remove_file(path),
            Err(error) => Err(error),
        };
        match removed {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            other => other,
        }
    }

    /// Reboots the guest in place (`adb reboot`) instead of killing the emulator: the emulator
    /// process keeps its launch options (virtual-scene camera) and its gRPC token. Returns once a
    /// new boot (a `boot_id` different from the one rebooted) reports `sys.boot_completed`. The
    /// screen is never unlocked here: a device with a screen lock stays locked for its user. A
    /// stopped device is only started (`was_stopped`).
    async fn restart(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        let initial = self.resolve(device_id).await?;
        if initial.observed_state == DeviceObservedState::Stopped {
            let started = self.start(device_id, false).await?;
            return Ok(DeviceRestartResult { device: started.device, was_stopped: true });
        }
        if initial.observed_state != DeviceObservedState::Started {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The Android Emulator cannot be restarted while it is starting or stopping.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str()));
        }
        self.reboot_and_await_new_boot(device_id).await.map_err(|failure| match failure {
            RebootFailure::Trail(error) => error,
            RebootFailure::Command(error) => command_failure(&error, "android-emulator-reboot"),
        })
    }

    /// `adb reboot` and the wait for a different, completed boot: the restart's own work, shared
    /// by the cold restart and the one inside a Session (the Emulator process, its gRPC endpoint
    /// and the mirror stay up).
    async fn reboot_and_await_new_boot(&self, device_id: &DeviceId) -> Result<DeviceRestartResult, RebootFailure> {
        let EmulatorSdk { tools, instance_resolver, .. } = self.require_sdk()?;

        // The running instance proves the boot being replaced; without it a poll cannot tell the
        // old boot (still up for a moment after `reboot`) from the new one.
        let instance = instance_resolver.resolve(device_id, None).await?;
        let previous_boot = instance.boot_identity.to_lowercase();
        let command = self
            .command_runner
            .run(
                AndroidCommand::new(&tools.adb.executable_path, ["-s", instance.serial.as_str(), "reboot"]),
                Duration::from_nanos(self.configuration.stop_timeout_nanoseconds),
            )
            .await
            .map_err(RebootFailure::Command)?;
        if !command.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android Emulator reboot command failed.",
            )
            .retryable(true)
            .detail("deviceId", device_id.as_str())
            .detail("serial", &instance.serial)
            .into());
        }

        let deadline = self.clock.now().saturating_add(self.configuration.boot_timeout_nanoseconds);
        let change_waiter = self.change_waiter();
        let _stop_waiter = OnDrop::new(|| {
            if let Some(waiter) = &change_waiter {
                waiter.stop();
            }
        });
        while self.clock.now() < deadline {
            // While the guest reboots adb loses the device; discovery reports it as transitioning
            // or stopped, and only a different, completed boot ends the wait.
            let observed = self.discover().await?.into_iter().find(|device| device.device_id == *device_id);
            if let Some(observed) = &observed
                && observed.observed_state == DeviceObservedState::Started
                && observed.session_readiness == SessionReadiness::Ready
                && let Some(boot_identity) = &observed.boot_identity
                && boot_identity.to_lowercase() != previous_boot
            {
                self.await_launcher_settled(device_id, deadline).await;
                return Ok(DeviceRestartResult { device: observed.clone(), was_stopped: false });
            }
            self.await_boot_progress(observed.as_ref(), change_waiter.as_ref()).await;
        }

        Err(TrailError::new(
            TrailErrorCode::Timeout,
            "The Android Emulator did not finish rebooting before the boot deadline.",
        )
        .retryable(true)
        .detail("deviceId", device_id.as_str())
        .detail("serial", instance.serial)
        .into())
    }

    /// Waits before the next read of the device list during a start or restart.
    ///
    /// Event-driven while the device is absent from adb or still the old boot (it appears, goes
    /// offline or leaves: adb's tracker announces it), with
    /// `device_change_safety_interval_nanoseconds` as the net. Once adb sees the guest but boot is
    /// not complete (transitioning, or started and not ready), the wait is the poll interval:
    /// `sys.boot_completed` is a guest property and produces no adb event. Without a change source
    /// every wait is the poll interval.
    async fn await_boot_progress(
        &self,
        observed: Option<&DeviceDescriptor>,
        change_waiter: Option<&AndroidDeviceChangeWaiter>,
    ) {
        if let Some(change_waiter) = change_waiter
            && !Self::boot_in_flight(observed)
        {
            change_waiter
                .wait(Duration::from_nanos(self.configuration.device_change_safety_interval_nanoseconds))
                .await;
            return;
        }
        self.clock.sleep_for(Duration::from_nanos(self.configuration.boot_poll_interval_nanoseconds)).await;
    }

    fn boot_in_flight(observed: Option<&DeviceDescriptor>) -> bool {
        observed.is_some_and(|device| {
            device.observed_state == DeviceObservedState::Transitioning
                || (device.observed_state == DeviceObservedState::Started
                    && device.session_readiness != SessionReadiness::Ready)
        })
    }

    /// `sys.boot_completed` is not "usable": the launcher resumes a moment later, and an app
    /// launched in that gap ends up behind it. Start and restart wait for the Home package to be
    /// the resumed activity, bounded by the boot deadline and `launcher_settle_timeout_nanoseconds`.
    /// The probe reads the guest's activity stack, which adb does not announce, so this wait stays
    /// on the poll interval. Best effort by design: a guest the probe cannot read, or one that
    /// never shows its launcher (setup wizard), is returned as booted, with the reason in the debug
    /// log.
    async fn await_launcher_settled(&self, device_id: &DeviceId, deadline: u64) {
        let Ok(EmulatorSdk { tools, instance_resolver, .. }) = self.resolve_sdk() else { return };
        let settle_deadline =
            deadline.min(self.clock.now().saturating_add(self.configuration.launcher_settle_timeout_nanoseconds));
        let probe = match instance_resolver.resolve(device_id, None).await {
            Ok(instance) => AndroidLauncherSettleProbe::new(
                &tools.adb.executable_path,
                &instance.serial,
                self.command_runner.clone(),
                Duration::from_secs(10),
            ),
            Err(error) => {
                Self::settle_debug_log(
                    "android_launcher_settle_skipped",
                    device_id,
                    format!("resolve failed: {error}"),
                );
                return;
            }
        };
        loop {
            let last_resumed = match probe.observe().await {
                Ok(LauncherObservation::Settled) => return,
                Ok(LauncherObservation::Unobservable) => {
                    Self::settle_debug_log("android_launcher_settle_unobservable", device_id, String::new());
                    return;
                }
                Ok(LauncherObservation::NotSettled { resumed_package }) => resumed_package,
                Err(error) => {
                    Self::settle_debug_log(
                        "android_launcher_settle_skipped",
                        device_id,
                        format!("probe failed: {error}"),
                    );
                    return;
                }
            };
            if self.clock.now() >= settle_deadline {
                Self::settle_debug_log("android_launcher_settle_expired", device_id, format!("resumed={last_resumed}"));
                return;
            }
            self.clock.sleep_for(Duration::from_nanos(self.configuration.boot_poll_interval_nanoseconds)).await;
        }
    }

    fn settle_debug_log(event: &'static str, device_id: &DeviceId, detail: String) {
        LOG.debug(event, &[("device", LogValue::public(device_id.clone())), ("detail", LogValue::private(detail))]);
    }

    async fn create(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        if device.device_id != token.device_id || token.device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return Err(SessionSetupFailure {
                error: TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The Session token does not match the Android Emulator.",
                ),
                resource_absence_proven: true,
            });
        }
        if device.observed_state != DeviceObservedState::Started
            || device.session_readiness != SessionReadiness::Ready
            || device.boot_identity.as_deref() != Some(token.boot_identity.as_str())
        {
            return Err(SessionSetupFailure {
                error: TrailError::new(
                    TrailErrorCode::DeviceNotReady,
                    "The Android Emulator is not ready for a Session.",
                )
                .retryable(true)
                .detail("deviceId", device.device_id.as_str()),
                resource_absence_proven: true,
            });
        }

        let mut progress = SetupProgress::default();
        match self.set_up_session(device, token, policy, &mut progress).await {
            Ok(connection) => Ok(connection),
            Err(AndroidRunnerLaunchError::Setup(failure)) => {
                let report = self.rollback(progress.cleanup.as_deref(), token, progress.reserved).await;
                Err(SessionSetupFailure {
                    error: failure.error,
                    resource_absence_proven: failure.resource_absence_proven && report.resource_absence_proven,
                })
            }
            Err(error) => {
                let report = self.rollback(progress.cleanup.as_deref(), token, progress.reserved).await;
                Err(SessionSetupFailure {
                    error: AndroidRunnerLauncher::map_setup_error(&error),
                    resource_absence_proven: report.resource_absence_proven,
                })
            }
        }
    }

    async fn set_up_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        policy: &RuntimePolicy,
        progress: &mut SetupProgress,
    ) -> Result<Arc<dyn DeviceSessionConnection>, AndroidRunnerLaunchError> {
        let EmulatorSdk { tools, instance_resolver, .. } = self.require_sdk()?;
        let initial_instance = instance_resolver.resolve(&device.device_id, Some(token.boot_identity.as_str())).await?;
        self.state.reserve_recovering(token, Some(initial_instance.serial.clone())).await?;
        progress.reserved = true;

        let session_cleanup = Arc::new(AndroidRunnerSessionCleanup::new(
            &tools.adb.executable_path,
            &initial_instance.serial,
            token.clone(),
            self.process_supervisor.clone(),
            self.state.clone(),
            Duration::from_nanos(policy.resource_cleanup_deadline_nanoseconds),
        ));
        progress.cleanup = Some(session_cleanup.clone());
        let teardown: AndroidRunnerTeardown = {
            let cleanup = session_cleanup.clone();
            Arc::new(move || {
                let cleanup = cleanup.clone();
                Box::pin(async move { cleanup.run().await })
            })
        };
        let recovery: AndroidRunnerRecovery = {
            let cleanup = session_cleanup.clone();
            Arc::new(move |_| {
                let cleanup = cleanup.clone();
                Box::pin(async move { cleanup.recover(None).await })
            })
        };
        if !self.state.attach_teardown(teardown, recovery, token) {
            return Err(Self::stale_during_setup().into());
        }

        let adb_path = tools.adb.executable_path.clone();
        let serial = initial_instance.serial.clone();
        self.forget_install_if_returned(&device.device_id, &serial).await;
        // One gRPC connection to the Emulator for the whole generation; cleanup closes it.
        let emulator = Arc::new(AndroidEmulatorSessionEmulatorConnection::for_serial(&serial));
        if !session_cleanup.attach_emulator_connection(emulator.clone(), self.session_connections.clone(), token) {
            return Err(Self::stale_during_setup().into());
        }
        let runner_launch = AndroidRunnerLaunchContext {
            device_id: device.device_id.clone(),
            token: token.clone(),
            boot_identity: token.boot_identity.clone(),
            policy: *policy,
            adb_path: adb_path.clone(),
            initial_serial: serial.clone(),
            cleanup: session_cleanup.clone(),
            // A snapshot restore keeps the boot ID but not the installs made after the save: the
            // Emulator process is what differs between launches.
            launch_identity: self.emulator_launch_identity(&serial, device.device_id.native_identifier()).await,
        };
        // A locked device does not start the Runner until its user unlocks it. The Session comes
        // up without it so the mirror shows the lock screen and takes the unlock.
        let locked = self.user_storage_state(&adb_path, &serial).await == AndroidRunnerUserStorageState::Locked;
        let raw_connection = if locked { None } else { Some(self.runner_launcher()?.launch(&runner_launch).await?) };
        if locked {
            Self::session_debug_log(
                "android_session_locked",
                &[("serial", LogValue::private(&serial)), ("generation", LogValue::private(token.ordinal))],
            );
        }
        // No curated `adb reverse` set: the React Native app's own dev-server port is reversed when
        // Trail launches it, opens its dev client or looks for its inspector.

        // The stream asks the same fold authority for the geometry (lit display included) of each
        // epoch.
        let fold = self.make_fold_controller(&adb_path, &serial, policy, &emulator).await;
        let stream_hub = self.make_stream_hub(&adb_path, &serial, token.ordinal, policy, fold.as_ref(), &emulator);
        if !session_cleanup.attach_stream_hub(stream_hub.clone()) {
            if let Some(fold) = &fold {
                fold.close().await;
            }
            stream_hub.shutdown().await;
            return Err(TrailError::new(
                TrailErrorCode::SessionStale,
                "The Android screen stream became stale during Session setup.",
            )
            .into());
        }

        let mut parts = AndroidEmulatorSessionConnectionParts::new(
            raw_connection,
            session_cleanup.clone(),
            &adb_path,
            &serial,
            policy.connection_deadline_nanoseconds,
            self.command_runner.clone(),
            self.clock.clone(),
        );
        parts.screenshot_capturer = self.screenshot_capturer.clone();
        parts.device_frame_resolver = self.device_frame_resolver.clone();
        parts.avd_name = device.device_id.native_identifier().to_owned();
        parts.stream_hub = Some(stream_hub);
        parts.application_provider = Arc::new(
            AndroidApplicationProvider::new(
                &adb_path,
                &serial,
                Some(device.device_id.clone()),
                self.command_runner.clone(),
            )
            .reversing_application_dev_server(true),
        );
        parts.application_context_provider = AndroidApplicationContextProvider::with_sources(
            &serial,
            &adb_path,
            self.command_runner.clone(),
            Arc::new(AndroidSubprocessApplicationContextEventStreamOpener::default()),
            self.clock.clone(),
            token.ordinal,
        );
        parts.fold = fold;
        parts.sounds = self.sounds.clone();
        parts.emulator_input = Some({
            let emulator = emulator.clone();
            Arc::new(move || Ok(emulator.connection()? as Arc<dyn AndroidEmulatorInputting>))
        });
        parts.emulator_control = Some({
            let emulator = emulator.clone();
            Arc::new(move || Ok(emulator.connection()? as Arc<dyn AndroidEmulatorControlling>))
        });
        parts.host_frame = Some(Arc::new(SessionHostFrame(AndroidEmulatorSessionHostFrameCapture {
            connection: {
                let emulator = emulator.clone();
                Arc::new(move || emulator.connection())
            },
        })));
        let connection = AndroidEmulatorSessionConnection::new(parts);
        if !self.state.publish(connection.clone(), token) {
            let report = connection.shutdown().await;
            return Err(SessionSetupFailure {
                error: TrailError::new(
                    TrailErrorCode::SessionStale,
                    "The Android Runner generation became stale before publication.",
                ),
                resource_absence_proven: report.resource_absence_proven,
            }
            .into());
        }
        progress.reserved = false;
        let this = self.strong();
        connection.attach_restarter(AndroidSessionRestarter {
            reboot: {
                let (this, device_id) = (this.clone(), device.device_id.clone());
                Arc::new(move || {
                    let (this, device_id) = (this.clone(), device_id.clone());
                    Box::pin(async move {
                        this.reboot_and_await_new_boot(&device_id).await.map_err(|failure| match failure {
                            RebootFailure::Trail(error) => error,
                            // The Session names a reboot that could not even be asked for.
                            RebootFailure::Command(_) => TrailError::new(
                                TrailErrorCode::HostTransportUnavailable,
                                "The Android Emulator restart failed.",
                            )
                            .retryable(true),
                        })
                    })
                })
            },
            resume_runner: {
                let (this, runner_launch) = (this.clone(), runner_launch.clone());
                Arc::new(move |connection, boot_identity| {
                    let this = this.clone();
                    let mut launch = runner_launch.clone();
                    if let Some(boot_identity) = boot_identity {
                        launch.boot_identity = boot_identity;
                    }
                    Box::pin(async move { this.resume_runner(connection, launch).await })
                })
            },
        });
        // Over ADB, so it works locked too; before the first lease, so nothing reads the old state.
        connection
            .attach_talkback_restore(
                device.device_id.clone(),
                AndroidTalkBackRestoreFiles::new(&self.configuration.data_directory),
            )
            .await;
        if locked {
            this.start_unlock_watcher(connection.clone(), runner_launch);
        }
        Ok(connection as Arc<dyn DeviceSessionConnection>)
    }

    fn stale_during_setup() -> TrailError {
        TrailError::new(TrailErrorCode::SessionStale, "The Android Runner generation became stale during setup.")
    }

    /// A real two-panel foldable (one guest read at setup) gets the fold authority. It drives the
    /// Session's Emulator connection, opened on first use (an Emulator Trail started).
    async fn make_fold_controller(
        &self,
        adb_path: &Path,
        serial: &str,
        policy: &RuntimePolicy,
        emulator: &Arc<AndroidEmulatorSessionEmulatorConnection>,
    ) -> Option<Arc<AndroidHostFoldController>> {
        let guest = Arc::new(AndroidADBFoldGuestReader {
            adb_path: adb_path.to_path_buf(),
            serial: serial.to_owned(),
            command_executor: self.command_runner.clone(),
            timeout_nanoseconds: policy.connection_deadline_nanoseconds.min(5_000_000_000),
        });
        let layout = AndroidFoldLayoutProbe::probe(guest.as_ref(), serial).await?;
        let emulator = emulator.clone();
        Some(Arc::new(AndroidHostFoldController::new(
            layout,
            serial,
            guest,
            Arc::new(move || Ok(emulator.connection()? as Arc<dyn AndroidEmulatorFoldControlling>)),
            self.clock.clone(),
        )))
    }

    async fn recover(&self, device_id: &DeviceId) -> SessionTeardownReport {
        if device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return SessionTeardownReport::clean();
        }
        let Some(recovery) = self.state.recovery_action(device_id) else { return SessionTeardownReport::clean() };
        let report = recovery(None).await;
        if report.resource_absence_proven {
            self.state.clear(device_id);
        }
        report
    }

    async fn shut_down(&self) -> Vec<CleanupFailure> {
        self.restore_talkback_left_on().await;
        let actions = self.state.begin_shutdown();
        let reports = join_all(actions.iter().map(|action| action())).await;
        self.state.finish_shutdown();

        let mut failures: Vec<CleanupFailure> = reports.iter().flat_map(|report| report.failures.clone()).collect();
        for report in &reports {
            if !report.resource_absence_proven {
                failures.push(CleanupFailure::new(
                    Self::ADAPTER_ID,
                    TrailErrorCode::RunnerUnavailable,
                    "Adapter shutdown could not prove Android Runner absence.",
                ));
            }
        }
        failures
    }

    /// A Session that retired for idleness keeps TalkBack on (the CLI's `on` must outlive it), so
    /// a ready Session's own restore (`prepare_for_runtime_shutdown`) never sees it. The daemon
    /// stopping puts back what this process changed, over ADB, on every running emulator.
    async fn restore_talkback_left_on(&self) {
        let Ok(EmulatorSdk { tools, instance_resolver, .. }) = self.resolve_sdk() else { return };
        let files = AndroidTalkBackRestoreFiles::new(&self.configuration.data_directory);
        let devices = match self.discover().await {
            Ok(devices) => devices,
            Err(error) => {
                SCREEN_READER.debug(
                    "TalkBack restore at shutdown skipped: discovery failed",
                    &[("error", LogValue::error(&error))],
                );
                return;
            }
        };
        let restores =
            devices.iter().filter(|device| device.observed_state == DeviceObservedState::Started).map(|device| {
                let files = &files;
                async move {
                    let device_id = &device.device_id;
                    let restored: Result<(), RestoreFailure> = async {
                        let Some(record) = files.load(device_id)? else { return Ok(()) };
                        if !AndroidTalkBackRestoreMoment::RuntimeShutdown.applies_to(&record) {
                            return Ok(());
                        }
                        let serial = instance_resolver.resolve_lifecycle_serial(device_id).await?;
                        let script = record.settings.write_script();
                        let result = self
                            .command_runner
                            .run(
                                AndroidCommand::new(
                                    &tools.adb.executable_path,
                                    ["-s", serial.as_str(), "shell", script.as_str()],
                                ),
                                Duration::from_nanos(Self::TALKBACK_RESTORE_TIMEOUT_NANOSECONDS),
                            )
                            .await
                            .map_err(|error| command_failure(&error, "android-talkback-restore"))?;
                        if !result.termination.succeeded() {
                            SCREEN_READER.debug(
                                "TalkBack restore at shutdown failed",
                                &[
                                    ("device", LogValue::id(device_id.as_str())),
                                    ("termination", LogValue::private(format!("{:?}", result.termination))),
                                ],
                            );
                            return Ok(());
                        }
                        files.remove(device_id)?;
                        SCREEN_READER.debug(
                            "TalkBack restored at shutdown without a ready Session",
                            &[("device", LogValue::id(device_id.as_str()))],
                        );
                        Ok(())
                    }
                    .await;
                    if let Err(failure) = restored {
                        let error = match &failure {
                            RestoreFailure::Files(error) => LogValue::error(error),
                            RestoreFailure::Trail(error) => LogValue::error(error),
                        };
                        SCREEN_READER.debug(
                            "TalkBack restore at shutdown failed",
                            &[("device", LogValue::id(device_id.as_str())), ("error", error)],
                        );
                    }
                }
            });
        join_all(restores).await;
    }

    async fn rollback(
        &self,
        cleanup: Option<&AndroidRunnerSessionCleanup>,
        token: &GenerationToken,
        reserved: bool,
    ) -> SessionTeardownReport {
        if let Some(cleanup) = cleanup {
            return cleanup.run().await;
        }
        if reserved {
            self.state.release(token);
        }
        SessionTeardownReport::clean()
    }

    /// The generation's Runner launcher: the shared one, with the Emulator's own target check (the
    /// adb instance must still be the boot the Session was set up on).
    fn runner_launcher(&self) -> TrailResult<AndroidRunnerLauncher> {
        let instance_resolver = self.require_sdk()?.instance_resolver.clone();
        Ok(AndroidRunnerLauncher::new(AndroidRunnerLauncherParts {
            artifact_materializer: self.artifact_materializer.clone(),
            artifact_inputs: self.configuration.artifact_inputs(),
            installer: self.installer.clone(),
            process_supervisor: self.process_supervisor.clone(),
            session_opener: self.session_opener.clone(),
            command_runner: self.command_runner.clone(),
            guest_port: self.configuration.guest_port,
            confirm_target: Arc::new(move |context| {
                let instance_resolver = instance_resolver.clone();
                Box::pin(async move {
                    let launch_instance =
                        instance_resolver.resolve(&context.device_id, Some(context.boot_identity.as_str())).await?;
                    if launch_instance.serial != context.initial_serial {
                        return Err(TrailError::new(
                            TrailErrorCode::DeviceChanged,
                            "The Android Emulator ADB instance changed during Session setup.",
                        )
                        .retryable(true));
                    }
                    Ok(launch_instance.serial)
                })
            }),
        }))
    }

    async fn user_storage_state(&self, adb_path: &Path, serial: &str) -> AndroidRunnerUserStorageState {
        AndroidRunnerLauncher::user_storage_state(adb_path, serial, &self.command_runner).await
    }

    /// The new boot after a restart inside the Session, like a new Session's setup: a locked device
    /// waits for its user (unlock watcher); otherwise the Runner starts now. Returns whether the
    /// boot is locked.
    async fn resume_runner(
        self: Arc<Self>,
        connection: Arc<AndroidEmulatorSessionConnection>,
        launch: AndroidRunnerLaunchContext,
    ) -> bool {
        // A reboot drops the app's reverse rule with the adb transport; the next launch or React
        // Native look puts it back.
        let locked = self.user_storage_state(&launch.adb_path, &launch.initial_serial).await
            == AndroidRunnerUserStorageState::Locked;
        connection.finish_reboot(locked);
        let serial = launch.initial_serial.clone();
        if locked {
            Self::session_debug_log("android_session_locked_after_restart", &[("serial", LogValue::private(&serial))]);
            self.start_unlock_watcher(connection, launch);
            return true;
        }
        let cancelled = OnDrop::new(|| {
            Self::session_debug_log(
                "android_restart_runner_launch_cancelled",
                &[("serial", LogValue::private(&serial))],
            );
        });
        let launched = match self.runner_launcher() {
            Ok(launcher) => launcher.launch(&launch).await,
            Err(error) => Err(error.into()),
        };
        cancelled.disarm();
        match launched {
            Ok(runner) => {
                connection.activate_runner(runner);
                Self::session_debug_log(
                    "android_runner_ready_after_restart",
                    &[("serial", LogValue::private(&serial))],
                );
            }
            Err(error) => {
                let mapped = AndroidRunnerLauncher::map_setup_error(&error);
                Self::session_debug_log(
                    "android_restart_runner_launch_failed",
                    &[("serial", LogValue::private(&serial)), ("code", LogValue::public(mapped.code))],
                );
                connection.fail_runner(mapped);
            }
        }
        false
    }

    /// The task that starts the Runner once the user unlocks; the Session's cleanup owns it.
    fn start_unlock_watcher(
        self: &Arc<Self>,
        connection: Arc<AndroidEmulatorSessionConnection>,
        launch: AndroidRunnerLaunchContext,
    ) {
        let cleanup = launch.cleanup.clone();
        let serial = launch.initial_serial.clone();
        let this = self.clone();
        let watcher = OwnedTask::spawn(async move { this.watch_for_unlock(connection, launch).await });
        // A watcher the cleanup refuses is dropped with the call, which cancels it.
        if !cleanup.attach_unlock_watcher(watcher) {
            Self::session_debug_log("android_unlock_watcher_rejected", &[("serial", LogValue::private(&serial))]);
        }
    }

    /// Waits for the user to unlock the device (polling its user storage, bounded per read), then
    /// starts the Runner once and hands it to the Session. Trail never unlocks the device.
    /// Cancelled by the Session's cleanup.
    async fn watch_for_unlock(
        self: Arc<Self>,
        connection: Arc<AndroidEmulatorSessionConnection>,
        launch: AndroidRunnerLaunchContext,
    ) {
        let serial = launch.initial_serial.clone();
        loop {
            let stopped = OnDrop::new(|| {
                Self::session_debug_log("android_unlock_watch_stopped", &[("serial", LogValue::private(&serial))]);
            });
            self.clock
                .sleep_until(monotonic_deadline(
                    Duration::from_nanos(self.configuration.unlock_poll_interval_nanoseconds),
                    self.clock.now(),
                ))
                .await;
            stopped.disarm();
            if self.user_storage_state(&launch.adb_path, &serial).await != AndroidRunnerUserStorageState::Available {
                continue;
            }
            Self::session_debug_log(
                "android_unlock_observed",
                &[("serial", LogValue::private(&serial)), ("generation", LogValue::private(launch.token.ordinal))],
            );
            connection.begin_unlocking();
            let cancelled = OnDrop::new(|| {
                Self::session_debug_log(
                    "android_unlock_runner_launch_cancelled",
                    &[("serial", LogValue::private(&serial))],
                );
            });
            let launched = match self.runner_launcher() {
                Ok(launcher) => launcher.launch(&launch).await,
                Err(error) => Err(error.into()),
            };
            cancelled.disarm();
            match launched {
                Ok(runner) => {
                    connection.activate_runner(runner);
                    Self::session_debug_log(
                        "android_runner_ready_after_unlock",
                        &[("serial", LogValue::private(&serial))],
                    );
                }
                Err(error) => {
                    let mapped = AndroidRunnerLauncher::map_setup_error(&error);
                    Self::session_debug_log(
                        "android_unlock_runner_launch_failed",
                        &[("serial", LogValue::private(&serial)), ("code", LogValue::public(mapped.code))],
                    );
                    connection.fail_runner(mapped);
                }
            }
            return;
        }
    }

    /// The mirror: the Emulator's own host composition over the Session's gRPC connection,
    /// encoded on the host (a host without an encoder refuses the stream).
    fn make_stream_hub(
        &self,
        adb_path: &Path,
        serial: &str,
        generation: u64,
        policy: &RuntimePolicy,
        fold: Option<&Arc<AndroidHostFoldController>>,
        emulator: &Arc<AndroidEmulatorSessionEmulatorConnection>,
    ) -> Arc<AndroidScreenStreamHub> {
        let reader = Arc::new(AndroidDisplayGeometryReader::new(
            adb_path,
            serial,
            self.command_runner.clone(),
            Duration::from_nanos(policy.connection_deadline_nanoseconds.min(10_000_000_000)),
        ));
        let live_geometry: Option<AndroidGeometryResolver> = fold.map(|fold| {
            let (fold, reader) = (fold.clone(), reader.clone());
            let resolver: AndroidGeometryResolver = Arc::new(move || {
                let (fold, reader) = (fold.clone(), reader.clone());
                Box::pin(async move { fold.decorate(reader.read().await.map_err(display_read_error)?).await })
            });
            resolver
        });
        let connection: AndroidEmulatorScreenConnectionProvider = {
            let emulator = emulator.clone();
            Arc::new(move || Ok(emulator.connection()? as Arc<dyn AndroidEmulatorScreenCapturing>))
        };
        let read_rotation: AndroidInterfaceRotationReader = {
            let reader = reader.clone();
            Arc::new(move || {
                let reader = reader.clone();
                Box::pin(async move { reader.read_surface_rotation().await.map_err(display_read_error) })
            })
        };
        let source = AndroidEmulatorScreenStreamSource::new(AndroidEmulatorScreenStreamDependencies {
            serial: serial.to_owned(),
            connection,
            mapping_path: self.configuration.emulator_frames_directory().join(format!("{serial}-{generation}.frames")),
            rotation_signal: Arc::new(AndroidLogcatDisplayRotationSignal::new(adb_path, serial)),
            read_rotation,
            live_geometry,
            encoder_factory: self.encoder_factory.clone(),
            configuration: AndroidEmulatorScreenStreamConfiguration::default(),
            clock: self.clock.clone(),
        });
        AndroidScreenStreamHub::new(Arc::new(source), self.clock.clone())
    }

    fn session_debug_log(event: &'static str, fields: &[(&'static str, LogValue)]) {
        LOG.debug(event, fields);
    }

    fn missing_sdk_setup() -> HostPlatformSetup {
        HostPlatformSetup::new(Self::ADAPTER_ID, DevicePlatform::Android, HostPlatformSetupReason::AndroidSdkNotFound)
    }

    fn unavailable_host_tools(diagnostic: Option<&SafeDiagnostic>) -> TrailError {
        let message =
            diagnostic.map_or("Android host tooling is unavailable.", |diagnostic| diagnostic.message.as_str());
        let mut error = TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true);
        for field in diagnostic.map(|diagnostic| diagnostic.fields.as_slice()).unwrap_or_default() {
            error = error.detail(&field.key, &field.value);
        }
        error
    }
}

/// The Emulator's host frame for the screenshot capturer, over the Session's gRPC connection.
struct SessionHostFrame(AndroidEmulatorSessionHostFrameCapture);

#[async_trait]
impl AndroidHostFrameCapturing for SessionHostFrame {
    async fn png(&self, serial: &str, timeout: Duration) -> TrailResult<Option<Vec<u8>>> {
        Ok(self.0.png(serial, timeout).await?.map(|png| png.to_vec()))
    }
}

impl Capabilities for AndroidEmulatorAdapter {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DeviceShellFrameProvider>(|| self.clone())
            .offer::<dyn DeviceShellArtProviding>(|| self.clone())
            .offer::<dyn DeviceShellFrameRepairing>(|| self.clone());
    }
}

impl AndroidEmulatorAdapter {
    /// One diagnosis per AVD without its skin; reads only each `config.ini`. A diagnosis that fails
    /// is logged and left out: the Doctor's verdict never depends on it.
    fn shell_frame_advisories(&self, devices: &[DeviceDescriptor]) -> Vec<DeviceShellFrameDiagnosis> {
        devices
            .iter()
            .filter(|device| device.device_id.namespace() == DeviceNamespace::AndroidEmulator)
            .filter_map(|device| match self.skin_inspector.diagnose(&device.device_id) {
                Ok(diagnosis) => diagnosis.needs_attention().then_some(diagnosis),
                Err(error) => {
                    DEVICE_FRAME.debug(
                        "Shell frame advisory skipped",
                        &[
                            ("avd", LogValue::private(device.device_id.native_identifier())),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                    None
                }
            })
            .collect()
    }

    fn require_own_namespace(device_id: &DeviceId) -> TrailResult<()> {
        if device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "The device does not belong to the Android Emulator adapter.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        Ok(())
    }
}

#[async_trait]
impl DeviceShellFrameProvider for AndroidEmulatorAdapter {
    /// The AVD skin at its configured panel, for a device without a Session (stopped, booting, not
    /// ready). A foldable's shell takes the posture its AVD boots in (`hw.sensor.hinge.defaults`)
    /// while stopped or booting: Trail boots without saving a snapshot, so a booting fold is in
    /// that posture. A running one gets none: its posture is unknown without a Session.
    async fn resolve_shell_frame(&self, device_id: &DeviceId) -> TrailResult<Option<PlatformDeviceFrame>> {
        Self::require_own_namespace(device_id)?;
        let avd_name = device_id.native_identifier();
        let Some(geometry) = self.device_frame_resolver.natural_screen_geometry(avd_name).await else {
            return Ok(None);
        };
        if geometry.display.is_some_and(|display| display.is_foldable()) {
            // A running fold may be folded either way: a guessed shell would lie to the CLI, MCP
            // and the 2D mirror. Stopped and booting are in the boot posture.
            let state = match self.discover().await {
                Ok(devices) => devices
                    .into_iter()
                    .find(|device| device.device_id == *device_id)
                    .map(|device| device.observed_state),
                Err(error) => {
                    DEVICE_FRAME
                        .debug("Foldable shell: device state unreadable", &[("error", LogValue::error(&error))]);
                    None
                }
            };
            if !matches!(state, Some(DeviceObservedState::Stopped | DeviceObservedState::Transitioning)) {
                DEVICE_FRAME.debug(
                    "Foldable shell left out: the device runs in an unknown posture",
                    &[("state", LogValue::private(state.map_or("unknown", |state| state.as_str())))],
                );
                return Ok(None);
            }
        }
        Ok(self.device_frame_resolver.resolve_device_frame(avd_name, &geometry).await)
    }
}

#[async_trait]
impl DeviceShellArtProviding for AndroidEmulatorAdapter {
    async fn downloaded_shell_art(&self) -> Vec<String> {
        self.art_store.downloaded_models()
    }

    fn shell_art_changes(&self) -> EventStream<()> {
        self.art_store.changes()
    }
}

#[async_trait]
impl DeviceShellFrameRepairing for AndroidEmulatorAdapter {
    /// Why the AVD has, or lacks, its skin; reads only its `config.ini` and the SDK's skins.
    async fn diagnose_shell_frame(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis> {
        Self::require_own_namespace(device_id)?;
        self.skin_inspector.diagnose(device_id)
    }

    /// Writes the AVD's `skin.*` lines when confirmed, then drops the resolved frame so the next
    /// read shows the skin right away. The Emulator's own window picks it up on its next boot.
    async fn repair_shell_frame(
        &self,
        device_id: &DeviceId,
        confirmed: bool,
    ) -> TrailResult<DeviceShellFrameRepairResult> {
        Self::require_own_namespace(device_id)?;
        let result = self.skin_inspector.repair(device_id, confirmed).await?;
        if result.applied {
            self.device_frame_resolver.invalidate_device_frame(device_id.native_identifier()).await;
        }
        Ok(result)
    }
}

#[async_trait]
impl DeviceDiscoveryProvider for AndroidEmulatorAdapter {
    fn adapter_id(&self) -> String {
        Self::ADAPTER_ID.to_owned()
    }

    async fn host_platform_configuration(&self) -> HostPlatformConfiguration {
        match self.resolve_sdk() {
            Err(MissingTools { absent_sdk: true, .. }) => {
                HostPlatformConfiguration::NotConfigured(Self::missing_sdk_setup())
            }
            _ => HostPlatformConfiguration::Configured,
        }
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.discover().await
    }
}

#[async_trait]
impl SessionAdapter for AndroidEmulatorAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::AndroidEmulator
    }

    async fn probe_host_readiness(&self) -> TrailResult<HostReadinessProbe> {
        if let Err(missing) = self.resolve_sdk() {
            if missing.absent_sdk {
                return HostReadinessProbe::not_configured(&Self::missing_sdk_setup());
            }
            let Some(diagnostic) = missing.diagnostic else { return Err(Self::unavailable_host_tools(None)) };
            return HostReadinessProbe::unavailable(
                Self::ADAPTER_ID,
                DeviceNamespace::AndroidEmulator,
                diagnostic,
                None,
                Vec::new(),
            );
        }
        let devices = self.discover().await?;
        HostReadinessProbe::discovery(
            Self::ADAPTER_ID,
            DeviceNamespace::AndroidEmulator,
            &devices,
            HostReadinessEvidence {
                toolchain: self.resolved_toolchain_evidence(),
                shell_frame_advisories: self.shell_frame_advisories(&devices),
                ..HostReadinessEvidence::default()
            },
        )
    }

    async fn host_toolchain_evidence(&self) -> Option<HostToolchainEvidence> {
        self.resolved_toolchain_evidence()
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.resolve(device_id).await
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.start(device_id, false).await
    }

    async fn start_device_with_cold_boot(
        &self,
        device_id: &DeviceId,
        cold_boot: bool,
    ) -> TrailResult<DeviceStartResult> {
        self.start(device_id, cold_boot).await
    }

    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        self.stop(device_id).await
    }

    async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        self.delete(device_id).await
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

#[cfg(test)]
mod tests;
