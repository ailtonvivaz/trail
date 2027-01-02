//! What this daemon is made of: the platforms it drives, the Runtime over them and the application
//! that serves both.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use trail_android::adb_device_tracker::AndroidAdbDeviceTracker;
use trail_android::command::{SubprocessRunner, bind_mdns_intent};
use trail_android::tooling::{HostEnvironment, HostToolOverrides, HostToolResolver, LocalHostToolFileSystem};
use trail_android_device::{
    AndroidDeviceAdapter, AndroidDeviceAdapterParts, AndroidDeviceRunnerSetup, AnotherTrailUsesAdb,
};
use trail_android_emulator::{
    AndroidEmulatorAdapter, AndroidEmulatorAdapterHost, AndroidEmulatorConfiguration, AndroidEmulatorLaunching,
    AndroidFoldArtSources,
};
use trail_android_setup::{AndroidPlatformSetupProvider, system_free_disk_bytes};
use trail_android_stream::H264EncoderFactory;
use trail_android_tools::{AndroidDevicePlatform, AndroidEmulatorMicrophoneProvider, AndroidEmulatorPlatform};
use trail_base::{Buffering, DeviceNamespace, EventStream, OwnedTask, SharedClock, TrailResult, event_stream};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration, PlatformSetupNetworkMonitoring};
use trail_daemon_operations::{OperationServices, OperationTable};
use trail_daemon_runtime::{
    DaemonDeviceCatalogChanges, DaemonRuntimeService, DaemonRuntimeServiceConfiguration, RuntimeLifecycleLogSink,
};
use trail_daemon_services::{
    DaemonCrashEvidenceProvider, FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration,
    FileKnownDeviceStore, FilePhysicalDevicePreferencesStore, PhysicalDevicePreferencesController, SharedIosDeviceList,
    SharedListRecordingKnownDeviceStore,
};
use trail_device::{
    DeviceDiscoveryProvider, DeviceObservedState, FileDeviceRestoreLedger, HostDiskSpace, LocalNetworkIntent,
    WirelessOnPlugPolicy,
};
use trail_host::paths::{
    TrailPaths, adb_server_record_file, current_executable, device_owners_directory, shared_ios_device_list_file,
    system_volume, user_home,
};
use trail_ios::{IosProvider, IosProviderConfiguration};
#[cfg(windows)]
use trail_ios_device_setup::{IosDevicePlatformSetupProvider, IosDeviceSetupParts};
use trail_logging::{Area, LogValue, Logger};
use trail_remote::{RemoteAccessService, RemoteAccessServiceOptions, RemoteListenerControlling};
use trail_screen_recording::ScreenVideoSoundFiles;
use trail_session::SessionAdapter;
use trail_stream::{SpawnLedger, SpawnLedgerReporter};
#[cfg(not(target_os = "macos"))]
use trail_tools::HostMicrophone;
use trail_tools::{MicrophoneProvider, MicrophoneProviders, MicrophoneRenderer, ToolProvider};

use super::android_fold_model_source::AndroidFoldModelSource;
#[cfg(any(target_os = "linux", windows))]
use super::emulator_sound;
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
use super::ios_device_platform::{IosDevicePlatform, IosDevicePlatformParts};
#[cfg(target_os = "macos")]
use super::ios_platform::{self, IosPlatform, MacMicrophoneRenderer};
#[cfg(target_os = "macos")]
use super::xcode_model_source::{HostDeviceModelSource, XcodeDeviceModelSource};
use super::{DaemonBootResources, TrailDaemonConfiguration};
use crate::ios::IosDevices;
use crate::observations::{
    DaemonObservationChannelContext, ObservationHub, ObservationPollExceptionEntry, ObservationPollExceptions,
    ObservationTopicRegistry,
};
use crate::transport::{DaemonOperations, RemoteHostTransport, RemoteHostTransportOptions, WebMirrorHostTransport};
use crate::wire::ForeignWatchStreamRelay;

static DEVICE_CATALOG_LOG: Logger = Logger::new(Area::Daemon, "device-catalog");
static CAPTURE_LOG: Logger = Logger::new(Area::Daemon, "captures");
static STARTUP_LOG: Logger = Logger::new(Area::Daemon, "startup");

/// Where the time of a start goes: how long `step` took since `since`, which then names now.
fn startup_step(step: &'static str, since: &mut Instant) {
    let fields = [("step", LogValue::public(step)), ("milliseconds", LogValue::public(since.elapsed().as_millis()))];
    STARTUP_LOG.debug("Startup step", &fields);
    *since = Instant::now();
}

/// The daemon ready to serve, and what runs beside it for as long as it lives.
pub struct DaemonComposition {
    pub application: Arc<DaemonApplication>,
    pub operations: Arc<dyn DaemonOperations>,
    /// What one `/v0/observations` connection serves: the daemon's hub and its topics.
    pub observation_channel: DaemonObservationChannelContext,
    /// Remote access: off by default, a separate TLS listener with its own policy when the
    /// user turns it on. `None` for a daemon assembled without it.
    pub remote_access: Option<RemoteAccess>,
    _background: Vec<OwnedTask<()>>,
}

/// The remote listener and the service that turns it on.
#[derive(Clone)]
pub struct RemoteAccess {
    pub service: Arc<RemoteAccessService>,
    pub listener: Arc<RemoteHostTransport>,
}

impl RemoteAccess {
    /// Keeps its settings, identity and paired clients in `<data>/runtime/remote-access`.
    pub fn new(data_directory: &Path, options: RemoteHostTransportOptions) -> Self {
        let listener = RemoteHostTransport::new(options);
        let directory = TrailPaths::new(data_directory).runtime().join("remote-access");
        let controlling: Arc<dyn RemoteListenerControlling> = listener.clone();
        let service = Arc::new(RemoteAccessService::new(RemoteAccessServiceOptions::new(directory, Some(controlling))));
        Self { service, listener }
    }
}

/// What prepares files for a microphone, the host's own microphone, and the simulators.
#[cfg(not(target_os = "macos"))]
type MicrophoneParts = (
    Option<Arc<dyn MicrophoneRenderer>>,
    Option<Arc<dyn HostMicrophone>>,
    Option<(DeviceNamespace, Arc<dyn MicrophoneProvider>)>,
);

struct Platforms {
    adapters: Vec<Arc<dyn SessionAdapter>>,
    tool_providers: Vec<Arc<dyn ToolProvider>>,
    crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
    android_setup: Arc<AndroidPlatformSetupProvider>,
    /// The host's signals that a device appeared, left, or changed state.
    device_catalog_changes: DaemonDeviceCatalogChanges,
}

impl DaemonComposition {
    pub async fn compose(resources: &DaemonBootResources, clock: SharedClock) -> TrailResult<Self> {
        let mut since = Instant::now();
        let configuration = &resources.configuration;
        let data_directory = &configuration.data_directory;
        // Plugging a device turns its Wi-Fi on only when the user asked (default off): one policy,
        // shared by the iOS and Android adapters, fed from `devices/preferences.json`.
        let wireless_on_plug = Arc::new(WirelessOnPlugPolicy::default());
        // Local Network is asked only after the user's Wi-Fi gesture (or the remote access they
        // turn on): the Bonjour browses and the adb server's mDNS wait for this intent, which a past
        // gesture restores. Linux has no such permission, so there is nothing to wait for.
        let local_network = Arc::new(LocalNetworkIntent::new(cfg!(target_os = "linux")));
        let asked_for_wireless = local_network.clone();
        bind_mdns_intent(move || asked_for_wireless.is_granted());
        let physical_device_preferences = Arc::new(PhysicalDevicePreferencesController::new(
            Arc::new(FilePhysicalDevicePreferencesStore::new(data_directory)),
            wireless_on_plug.clone(),
            local_network.clone(),
        ));
        physical_device_preferences.load().await;
        startup_step("preferences", &mut since);
        // Every Trail on this host sees the same devices; one drives a device at a time.
        let owners = device_owners_directory(&|key| std::env::var(key).ok(), &user_home().unwrap_or_default());
        let ownership = Arc::new(FileDeviceOwnershipRegistry::new(FileDeviceOwnershipRegistryConfiguration::new(
            owners,
            data_directory.clone(),
        )));

        let adb_owners = ownership.clone();
        let adb_in_use_by_another_trail: AnotherTrailUsesAdb = Arc::new(move || {
            let holds = adb_owners
                .another_trail_holds_device(&[DeviceNamespace::AndroidDevice, DeviceNamespace::AndroidEmulator]);
            Box::pin(std::future::ready(holds))
        });
        let environment = |key: &str| std::env::var(key).ok();
        // A provider process named in the environment answers for the iOS devices instead of this
        // process; without one, this process drives them.
        let provider = IosProviderConfiguration::resolve(data_directory, &environment, current_executable().as_deref())
            .map(|provider| IosDevices::new(IosProvider::new(provider)));
        #[cfg(target_os = "macos")]
        let ios = provider.is_none().then(|| IosPlatform::new(configuration));
        #[cfg(target_os = "macos")]
        if let Some(ios) = &ios {
            ios.recover_pending_work().await;
        }
        startup_step("ios-simulators", &mut since);
        let shared_ios_devices = Arc::new(SharedIosDeviceList::new(shared_ios_device_list_file(
            &environment,
            &user_home().unwrap_or_default(),
        )));
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        let ios_device = provider.is_none().then(|| {
            IosDevicePlatform::new(IosDevicePlatformParts {
                data_directory,
                clock: clock.clone(),
                wireless_on_plug: wireless_on_plug.clone(),
                local_network: local_network.clone(),
                ownership: ownership.clone(),
                shared_devices: shared_ios_devices.clone(),
            })
        });
        // Only a host that drives iOS devices adds to them.
        #[cfg_attr(not(any(target_os = "macos", target_os = "linux", windows)), allow(unused_mut))]
        let mut platforms = platforms(
            configuration,
            &clock,
            wireless_on_plug.clone(),
            local_network.clone(),
            adb_in_use_by_another_trail,
        )?;
        #[cfg(target_os = "macos")]
        if let Some(ios) = &ios {
            platforms.adapters.insert(0, ios.adapter.clone());
            platforms.tool_providers.insert(0, ios.tools.clone());
            platforms.crash_evidence_providers.insert(0, Arc::new(ios.tools.diagnostics.clone()));
            // CoreSimulator's device set files: no `simctl list` poll.
            platforms.device_catalog_changes = DaemonDeviceCatalogChanges::merging(vec![
                DaemonDeviceCatalogChanges::new(trail_ios_toolchain::ios_simulator_device_set_changes),
                platforms.device_catalog_changes,
            ]);
        }
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        if let Some(device) = &ios_device {
            platforms.adapters.push(device.adapter.clone());
            // Right after the simulators' tools, which only the Mac has.
            let position = usize::from(cfg!(target_os = "macos"));
            platforms.tool_providers.insert(position, device.tools.clone());
            platforms.crash_evidence_providers.insert(position, Arc::new(device.tools.diagnostics.clone()));
            let adapter = device.adapter.clone();
            platforms.device_catalog_changes = DaemonDeviceCatalogChanges::merging(vec![
                platforms.device_catalog_changes,
                DaemonDeviceCatalogChanges::new(move || adapter.catalog_changes()),
            ]);
        }
        startup_step("platforms", &mut since);
        let mut runtime = DaemonRuntimeServiceConfiguration::new(resources.daemon_boot_id.clone(), platforms.adapters);
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        let android_engine = Arc::new(
            trail_android_instance::AndroidInstanceEngine::new(
                TrailPaths::new(data_directory).runtime().join("app-instances/android"),
                clock.clone(),
            )
            .with_install_directory(data_directory.join("app-instance-engines")),
        );
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        let ios_engine = Arc::new(
            trail_ios_instance::IosInstanceEngine::new(
                TrailPaths::new(data_directory).runtime().join("app-instances/ios"),
                clock.clone(),
            )
            .with_install_directory(data_directory.join("app-instance-engines")),
        );
        let engines: Vec<Arc<dyn trail_instance::InstanceEngine>> = vec![
            #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
            android_engine.clone(),
            #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
            ios_engine.clone(),
        ];
        let instances = trail_instance::Instances::with_sounds(engines, clock.clone(), recording_sounds());
        // Left-over apps may take long to close, and no device waits for them: only an open does.
        let recovering = instances.clone();
        drop(tokio::spawn(async move { recovering.recover().await }));
        platforms.tool_providers.extend(instances.tool_providers());
        runtime.instances = Some(instances.clone());
        runtime.tool_providers = platforms.tool_providers;
        runtime.clock = clock.clone();
        runtime.lifecycle_sink = Arc::new(RuntimeLifecycleLogSink);
        runtime.ownership = ownership;
        // What Trail changed on a device and must put back, one file per device. It outlives the
        // daemon: the next Session on the device undoes what a dead daemon left.
        runtime.restore_ledger =
            Arc::new(FileDeviceRestoreLedger::new(TrailPaths::new(data_directory).runtime().join("device-restore")));
        runtime.device_catalog_changes = platforms.device_catalog_changes;
        // The physical devices the user plugged in once stay listed while unplugged.
        // The iPhones among them also go to the list every Trail of this user shares.
        runtime.known_devices = Arc::new(SharedListRecordingKnownDeviceStore::new(
            Arc::new(FileKnownDeviceStore::new(data_directory)),
            shared_ios_devices.clone(),
        ));
        // Next to the location library: the last location applied to an iOS device, which cannot be
        // read back.
        runtime.persisted_location_file = Some(data_directory.join("location").join("applied-v1.json"));
        runtime.local_network = local_network;
        runtime.foreign_devices = provider.as_ref().map(IosDevices::selectable);
        let runtime = DaemonRuntimeService::new(runtime)?;
        startup_step("runtime", &mut since);

        let usage_follow = follow_usage(runtime.clone(), wireless_on_plug);
        let mut application = DaemonApplicationConfiguration::new(
            runtime,
            data_directory.clone(),
            TrailPaths::new(data_directory).cache().join("device-frames"),
        );
        let android_models = AndroidFoldModelSource {
            sources: AndroidFoldArtSources::process(data_directory),
            cache_directory: TrailPaths::new(data_directory).cache().join("device-models"),
        };
        #[cfg(target_os = "macos")]
        {
            application.device_model_source =
                Arc::new(HostDeviceModelSource(vec![Box::new(XcodeDeviceModelSource), Box::new(android_models)]));
        }
        #[cfg(not(target_os = "macos"))]
        {
            application.device_model_source = Arc::new(android_models);
        }
        application.poll_exceptions =
            ObservationPollExceptions::ALL.iter().map(ObservationPollExceptionEntry::report).collect();
        application.crash_evidence_providers = platforms.crash_evidence_providers;
        application.platform_setup_providers = vec![platforms.android_setup];
        #[cfg(windows)]
        {
            let folder = TrailPaths::new(data_directory).cache().join("apple-usb-service");
            let setup = IosDevicePlatformSetupProvider::new(IosDeviceSetupParts::new(folder));
            application.platform_setup_providers.insert(0, Arc::new(setup));
        }
        #[cfg(target_os = "macos")]
        {
            application.system_audio = ios_platform::system_audio();
            application.sound_outputs = ios_platform::sound_outputs(
                &sound_owner(data_directory),
                ios.is_some(),
                ios_device.as_ref(),
                clock.clone(),
                instances.clone(),
            );
            application.capture_media_codec = Some(ios_platform::capture_media_codec(data_directory));
        }
        #[cfg(not(target_os = "macos"))]
        {
            application.capture_media_codec = Some(Arc::new(trail_media_video::HostCaptureCodec::default()));
        }
        #[cfg(any(target_os = "linux", windows))]
        if emulator_sound::plays_emulators() {
            application.sound_outputs = emulator_sound::sound_outputs(&sound_owner(data_directory), clock.clone());
        }
        #[cfg(target_os = "macos")]
        if let Some(ios) = &ios {
            ios.configure(&mut application);
        }
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        if let Some(device) = &ios_device {
            application.session_generation_companions.push(Arc::new(device.tools.diagnostics.clone()));
            application.session_generation_companions.push(device.tools.clone());
        }
        #[cfg(target_os = "macos")]
        let (renderer, host_microphone, simulators): (Option<Arc<dyn MicrophoneRenderer>>, _, _) = match &ios {
            Some(ios) => {
                (Some(Arc::new(MacMicrophoneRenderer)), Some(ios.host_microphone.clone()), Some(ios.microphone()))
            }
            None => (None, None, None),
        };
        #[cfg(not(target_os = "macos"))]
        let (renderer, host_microphone, simulators): MicrophoneParts =
            (Some(Arc::new(trail_sound_files::MicrophoneFiles)), emulator_sound::host_microphone(), None);
        let instance_microphone: Arc<dyn MicrophoneProvider> =
            Arc::new(trail_instance::microphone::InstanceMicrophoneProvider::new(instances, renderer.clone()));
        let emulator_microphone: Arc<dyn MicrophoneProvider> =
            Arc::new(AndroidEmulatorMicrophoneProvider::new(renderer, host_microphone, clock.clone()));
        // Who can open the host's microphone answers for it.
        #[cfg(target_os = "macos")]
        let host = simulators.as_ref().map(|(_, provider)| provider.clone());
        #[cfg(not(target_os = "macos"))]
        let host = Some(emulator_microphone.clone());
        let providers = simulators.into_iter().chain([
            (DeviceNamespace::AndroidEmulator, emulator_microphone),
            (DeviceNamespace::IosInstance, instance_microphone.clone()),
            (DeviceNamespace::AndroidInstance, instance_microphone),
        ]);
        application.microphone_provider = Some(Arc::new(MicrophoneProviders::new(providers, host)));
        #[cfg(target_os = "macos")]
        {
            application.location_geo = Arc::new(trail_location_maps::MapKitLocationGeoService::new());
        }
        #[cfg(not(target_os = "macos"))]
        {
            // Without a client the daemon keeps saying that places are unavailable.
            let agent = concat!("Trail/", env!("CARGO_PKG_VERSION"));
            if let Ok(maps) = trail_location_maps::OpenStreetMapLocationGeoService::live(agent) {
                application.location_geo = Arc::new(maps);
            }
        }
        #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
        {
            use super::instance_setup::InstanceSetup;
            use trail_base::DevicePlatform;
            let engines: [(DevicePlatform, Arc<dyn trail_instance::packages::PackagedEngine>); 2] =
                [(DevicePlatform::Ios, ios_engine), (DevicePlatform::Android, android_engine)];
            for (platform, engine) in engines {
                let setup = InstanceSetup { platform, engine, clock: clock.clone() };
                application.platform_setup_providers.push(Arc::new(setup));
            }
        }
        application.platform_setup_network = Some(Arc::new(SystemNetworkMonitor));
        application.platform_setup_disk_space = Arc::new(|| {
            let volume = system_volume();
            system_free_disk_bytes(&volume)
                .map(|free_bytes| HostDiskSpace { free_bytes, volume: volume.display().to_string() })
        });
        application.stream_clock = clock.clone();
        application.physical_device_preferences = physical_device_preferences;
        application.watch_stream_relay = Arc::new(ForeignWatchStreamRelay);
        let mut remote_options = RemoteHostTransportOptions::new(clock);
        #[cfg(any(target_os = "macos", target_os = "linux", windows))]
        if let Some(device) = ios_device {
            remote_options.mobile_device = Some(device.mobile_device);
        }
        let remote_access = RemoteAccess::new(data_directory, remote_options);
        startup_step("services", &mut since);
        let mut composition =
            Self::assemble_with_remote(application, provider, Some(remote_access), vec![usage_follow]).await;
        startup_step("application", &mut since);
        // Each preview is admitted separately. Shutdown leaves the rest for the next daemon.
        let drawing = composition.application.clone();
        composition._background.push(OwnedTask::spawn(async move {
            if let Err(error) = drawing.refresh_stale_previews().await {
                CAPTURE_LOG.debug("Capture preview refresh stopped", &[("error.code", LogValue::public(error.code))]);
            }
        }));
        // Off unless `TRAIL_SPAWN_LEDGER=1`: then one window of host spawns per minute goes to the
        // data directory.
        let spawn_ledger = SpawnLedgerReporter::new(
            SpawnLedger::shared().clone(),
            data_directory,
            SpawnLedgerReporter::DEFAULT_WINDOW_SECONDS,
        );
        composition._background.push(OwnedTask::spawn(async move { spawn_ledger.run().await }));
        Ok(composition)
    }

    /// [`Self::assemble_with_ios`] for a daemon without iOS devices.
    pub async fn assemble(configuration: DaemonApplicationConfiguration, background: Vec<OwnedTask<()>>) -> Self {
        Self::assemble_with_ios(configuration, None, background).await
    }

    /// The application of `configuration` with what serves it: the operations and the observation
    /// hub, which stops with the daemon's connections. `ios` answers for the iOS devices, when there
    /// is a provider for them. `background` runs as long as the value lives.
    pub async fn assemble_with_ios(
        configuration: DaemonApplicationConfiguration,
        ios: Option<IosDevices>,
        background: Vec<OwnedTask<()>>,
    ) -> Self {
        Self::assemble_with_remote(configuration, ios, None, background).await
    }

    /// [`Self::assemble_with_ios`] with remote access, whose listener serves the same
    /// operations and observations.
    pub async fn assemble_with_remote(
        mut configuration: DaemonApplicationConfiguration,
        ios: Option<IosDevices>,
        remote_access: Option<RemoteAccess>,
        background: Vec<OwnedTask<()>>,
    ) -> Self {
        let daemon_boot_id = configuration.runtime.daemon_boot_id().to_owned();
        let hub = ObservationHub::new(daemon_boot_id.clone(), configuration.stream_clock.clone());
        configuration.features.push(Arc::new(hub.clone()));
        configuration.features.extend(ios.as_ref().map(IosDevices::feature));
        let web_mirror = WebMirrorHostTransport::new(configuration.stream_clock.clone());
        configuration.web_mirror_listener = web_mirror.clone();
        let application = DaemonApplication::new(configuration);
        let mut since = Instant::now();
        application.start_device_follow().await;
        startup_step("device-follow", &mut since);
        let mut operations: Arc<dyn DaemonOperations> = Arc::new(OperationTable::new(OperationServices {
            application: application.clone(),
            remote_access: remote_access.as_ref().map(|remote| remote.service.clone()),
        }));
        let mut registry = ObservationTopicRegistry::standard(&application);
        if let Some(remote) = &remote_access {
            registry = registry.with_remote_access(&remote.service);
        }
        if let Some(ios) = &ios {
            operations = ios.operations(operations, application.clone());
            registry = ios.topics(&registry);
        }
        let observation_channel = DaemonObservationChannelContext { hub, registry, daemon_boot_id };
        web_mirror.attach(&application, &operations, observation_channel.clone());
        if let Some(remote) = &remote_access {
            remote.listener.attach(&application, &operations, &remote.service, observation_channel.clone());
        }
        Self { application, operations, observation_channel, remote_access, _background: background }
    }
}

/// A daemon changes only a device it uses: the Wi-Fi-on-plug policy follows the devices with a use
/// request here, never a short command's ownership, so a plug of a device in use elsewhere, or not
/// in use, is left alone.
fn follow_usage(runtime: Arc<DaemonRuntimeService>, wireless_on_plug: Arc<WirelessOnPlugPolicy>) -> OwnedTask<()> {
    let mut changes = runtime.usage_changes();
    OwnedTask::spawn(async move {
        loop {
            wireless_on_plug.set_owned(runtime.devices_in_use());
            if changes.next().await.is_none() {
                return;
            }
        }
    })
}

/// Android tools, system image and AVD without Android Studio; an update of the emulator waits while
/// one runs.
fn android_platform_setup(
    data_directory: &Path,
    emulator: Arc<AndroidEmulatorAdapter>,
) -> Arc<AndroidPlatformSetupProvider> {
    let cache_directory = TrailPaths::new(data_directory).cache().join("android-repository");
    let running_emulator = Arc::new(move || {
        let emulator = emulator.clone();
        Box::pin(async move {
            let devices = emulator
                .discover_devices()
                .await
                .inspect_err(|error| {
                    DEVICE_CATALOG_LOG.debug(
                        "Platform setup could not read the running emulators",
                        &[("error", LogValue::error(error))],
                    );
                })
                .ok()?;
            devices
                .into_iter()
                .find(|device| {
                    matches!(device.observed_state, DeviceObservedState::Started | DeviceObservedState::Transitioning)
                })
                .map(|device| device.device_id.as_str().to_owned())
        }) as futures_util::future::BoxFuture<'static, Option<String>>
    });
    Arc::new(AndroidPlatformSetupProvider::production(cache_directory, running_emulator))
}

/// `None` when no adb executable is found: physical devices are still listed, without Sessions.
fn android_device_runner_setup(configuration: &AndroidEmulatorConfiguration) -> Option<AndroidDeviceRunnerSetup> {
    let tools = HostToolResolver::new(LocalHostToolFileSystem)
        .resolve(&HostToolOverrides::default(), &HostEnvironment::process())
        .inspect_err(|error| {
            DEVICE_CATALOG_LOG
                .debug("android device Sessions unavailable: adb not resolved", &[("error", LogValue::error(error))]);
        })
        .ok()?;
    let data_directory = &configuration.data_directory;
    let mut setup = AndroidDeviceRunnerSetup::new(
        tools.adb.executable_path,
        configuration.artifact_inputs(),
        configuration.guest_port,
    );
    setup.unlock_poll_interval = Duration::from_nanos(configuration.unlock_poll_interval_nanoseconds);
    setup.scrcpy_cache_directory = Some(TrailPaths::new(data_directory).cache().join("scrcpy"));
    setup.rotation_journal_directory = Some(data_directory.join("android-rotation"));
    setup.data_directory = Some(data_directory.clone());
    Some(setup)
}

fn platforms(
    configuration: &TrailDaemonConfiguration,
    clock: &SharedClock,
    wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    local_network: Arc<LocalNetworkIntent>,
    adb_in_use_by_another_trail: AnotherTrailUsesAdb,
) -> TrailResult<Platforms> {
    // adb's own device tracking (`host:track-devices-l`): no `adb devices` poll. The same signal
    // feeds the device catalog and the waits of a start or a restart.
    let tracker = AndroidAdbDeviceTracker::new(
        &std::env::vars().collect(),
        Arc::new(|message| DEVICE_CATALOG_LOG.debug("adb device tracking", &[("message", LogValue::private(message))])),
    );
    let of_adapter = tracker.clone();
    let emulator_configuration = AndroidEmulatorConfiguration::new(
        &configuration.data_directory,
        &configuration.runner_android_development_artifact_directory,
        configuration.runner_android_source_directory.join("Artifacts"),
    );
    let emulator = AndroidEmulatorAdapter::new(AndroidEmulatorAdapterHost {
        configuration: emulator_configuration.clone(),
        device_changes: Some(Arc::new(move || of_adapter.changes())),
        clock: clock.clone(),
        encoder_factory: h264_encoder_factory(),
        sounds: recording_sounds(),
        emulator_launcher: emulator_launcher(&configuration.data_directory),
        ..AndroidEmulatorAdapterHost::default()
    });
    let emulator_tools = AndroidEmulatorPlatform::provider(emulator.clone());
    #[cfg(target_os = "macos")]
    let host_cameras = ios_platform::host_cameras();
    #[cfg(not(target_os = "macos"))]
    let host_cameras = None;
    let emulator_tools =
        emulator_tools.with_camera_host(host_cameras, Arc::new(trail_media_video::AndroidCameraVideoComposer))?;
    let emulator_tools = Arc::new(emulator_tools);
    // Physical Android devices: presence pushed by the adb server, never polled; Sessions install
    // the emulator's Runner APK with the same adb.
    let mut parts =
        AndroidDeviceAdapterParts::host(android_device_runner_setup(&emulator_configuration), clock.clone());
    let home = user_home().unwrap_or_default();
    parts.adb_server_record = Some(adb_server_record_file(&|key| std::env::var(key).ok(), &home));
    parts.wireless_on_plug = wireless_on_plug;
    parts.local_network = local_network;
    parts.adb_in_use_by_another_trail = adb_in_use_by_another_trail;
    parts.sounds = recording_sounds();
    let device = AndroidDeviceAdapter::new(parts);
    let of_device_tools = tracker.clone();
    let device_tools = Arc::new(AndroidDevicePlatform::provider(
        &device,
        &configuration.data_directory,
        Arc::new(SubprocessRunner),
        Arc::new(move || of_device_tools.changes()),
    ));
    let android_setup = android_platform_setup(&configuration.data_directory, emulator.clone());
    let setup_changes = android_setup.clone();
    Ok(Platforms {
        adapters: vec![emulator, device.clone()],
        // Every provider that can watch its platform for crashes does.
        crash_evidence_providers: vec![emulator_tools.clone(), device_tools.clone()],
        tool_providers: vec![emulator_tools, device_tools],
        android_setup,
        device_catalog_changes: DaemonDeviceCatalogChanges::merging(vec![
            DaemonDeviceCatalogChanges::new(move || tracker.changes()),
            DaemonDeviceCatalogChanges::new(move || setup_changes.catalog_changes()),
            DaemonDeviceCatalogChanges::new(move || device.catalog_changes()),
        ]),
    })
}

/// Whether the computer is online; where the system does not tell, a stream that ends without an answer.
struct SystemNetworkMonitor;

impl PlatformSetupNetworkMonitoring for SystemNetworkMonitor {
    fn reachability(&self) -> EventStream<bool> {
        trail_network_path::reachability().unwrap_or_else(|| event_stream(Buffering::Newest(1)).1)
    }
}

/// The encoder of the Emulator's mirror and recordings.
fn h264_encoder_factory() -> Arc<dyn H264EncoderFactory> {
    #[cfg(any(target_os = "linux", windows))]
    return Arc::new(trail_h264::SystemH264EncoderFactory::default());
    #[cfg(not(any(target_os = "linux", windows)))]
    return Arc::new(trail_videotoolbox::VideoToolboxH264EncoderFactory);
}

/// Trail plays the sound of the Emulators it starts, where the person chose; only this daemon's own.
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
fn sound_owner(data_directory: &Path) -> String {
    data_directory.to_string_lossy().into_owned()
}

/// `None` leaves each Emulator to play its own sound.
#[cfg(any(target_os = "macos", target_os = "linux", windows))]
fn emulator_launcher(data_directory: &Path) -> Option<Arc<dyn AndroidEmulatorLaunching>> {
    #[cfg(any(target_os = "linux", windows))]
    if !emulator_sound::plays_emulators() {
        return None;
    }
    let launcher = trail_android_emulator::LocalAndroidEmulatorLauncher::default();
    Some(Arc::new(launcher.with_sound_owner(sound_owner(data_directory))))
}

/// Nothing else plays an Emulator's sound on this host.
#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
fn emulator_launcher(_data_directory: &Path) -> Option<Arc<dyn AndroidEmulatorLaunching>> {
    None
}

/// Writes the sound of recordings, with the encoder the system has.
pub(super) fn recording_sounds() -> Arc<dyn ScreenVideoSoundFiles> {
    Arc::new(trail_media_sound::ScreenAudioWriters)
}
