//! What this daemon is made of: the platforms it drives, the Runtime over them and the application
//! that serves both.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use trail_android::adb_device_tracker::AndroidAdbDeviceTracker;
use trail_android::command::{SubprocessRunner, bind_mdns_intent};
use trail_android::tooling::{HostEnvironment, HostToolOverrides, HostToolResolver, LocalHostToolFileSystem};
use trail_android_device::{
    AndroidDeviceAdapter, AndroidDeviceAdapterParts, AndroidDeviceRunnerSetup, AnotherTrailUsesAdb,
};
use trail_android_emulator::{
    AndroidEmulatorAdapter, AndroidEmulatorAdapterHost, AndroidEmulatorConfiguration, AndroidFoldArtSources,
};
use trail_android_setup::{AndroidPlatformSetupProvider, system_free_disk_bytes};
use trail_android_tools::{AndroidDevicePlatform, AndroidEmulatorMicrophoneProvider, AndroidEmulatorPlatform};
use trail_base::{DeviceNamespace, OwnedTask, SharedClock, TrailResult};
use trail_daemon_application::{DaemonApplication, DaemonApplicationConfiguration};
use trail_daemon_operations::{OperationServices, OperationTable};
use trail_daemon_runtime::{
    DaemonDeviceCatalogChanges, DaemonRuntimeService, DaemonRuntimeServiceConfiguration, RuntimeLifecycleLogSink,
};
use trail_daemon_services::{
    DaemonCrashEvidenceProvider, FileDeviceOwnershipRegistry, FileDeviceOwnershipRegistryConfiguration,
    FileKnownDeviceStore, FilePhysicalDevicePreferencesStore, PhysicalDevicePreferencesController,
};
use trail_device::{
    DeviceDiscoveryProvider, DeviceObservedState, FileDeviceRestoreLedger, HostDiskSpace, LocalNetworkIntent,
    WirelessOnPlugPolicy,
};
use trail_host::paths::{TrailPaths, adb_server_record_file, current_executable, device_owners_directory, user_home};
use trail_ios::{IosProvider, IosProviderConfiguration};
use trail_logging::{Area, LogValue, Logger};
use trail_remote::{RemoteAccessService, RemoteAccessServiceOptions, RemoteListenerControlling};
use trail_session::SessionAdapter;
use trail_stream::{SpawnLedger, SpawnLedgerReporter};
use trail_tools::{MicrophoneProvider, MicrophoneProviders, ToolProvider};
use trail_videotoolbox::VideoToolboxH264EncoderFactory;

use super::android_fold_model_source::AndroidFoldModelSource;
use super::{DaemonBootResources, TrailDaemonConfiguration};
use crate::ios::IosDevices;
use crate::observations::{DaemonObservationChannelContext, ObservationHub, ObservationTopicRegistry};
use crate::transport::{DaemonOperations, RemoteHostTransport, RemoteHostTransportOptions};
use crate::wire::ForeignWatchStreamRelay;

static DEVICE_CATALOG_LOG: Logger = Logger::new(Area::Daemon, "device-catalog");

/// The daemon ready to serve, and what runs beside it for as long as it lives.
pub struct DaemonComposition {
    pub application: Arc<DaemonApplication>,
    pub operations: Arc<dyn DaemonOperations>,
    /// What one `/v0/observations` connection serves: the daemon's hub and its topics.
    pub observation_channel: DaemonObservationChannelContext,
    /// Trail Remote's access: off by default, a separate TLS listener with its own policy when the
    /// user turns it on. `None` for a daemon assembled without it.
    pub remote_access: Option<RemoteAccess>,
    _background: Vec<OwnedTask<()>>,
}

/// Trail Remote's listener and the service that turns it on.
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

struct Platforms {
    adapters: Vec<Arc<dyn SessionAdapter>>,
    tool_providers: Vec<Arc<dyn ToolProvider>>,
    crash_evidence_providers: Vec<DaemonCrashEvidenceProvider>,
    emulator: Arc<AndroidEmulatorAdapter>,
    /// The host's signals that a device appeared, left, or changed state.
    device_catalog_changes: DaemonDeviceCatalogChanges,
}

impl DaemonComposition {
    pub async fn compose(resources: &DaemonBootResources, clock: SharedClock) -> TrailResult<Self> {
        let configuration = &resources.configuration;
        let data_directory = &configuration.data_directory;
        // Plugging a device turns its Wi-Fi on only when the user asked (default off): one policy,
        // shared by the iOS and Android adapters, fed from `devices/preferences.json`.
        let wireless_on_plug = Arc::new(WirelessOnPlugPolicy::default());
        // Local Network is asked only after the user's Wi-Fi gesture (or the remote access they
        // turn on): the Bonjour browses and the adb server's mDNS wait for this intent, which a past
        // gesture restores.
        let local_network = Arc::new(LocalNetworkIntent::default());
        let asked_for_wireless = local_network.clone();
        bind_mdns_intent(move || asked_for_wireless.is_granted());
        let physical_device_preferences = Arc::new(PhysicalDevicePreferencesController::new(
            Arc::new(FilePhysicalDevicePreferencesStore::new(data_directory)),
            wireless_on_plug.clone(),
            local_network.clone(),
        ));
        physical_device_preferences.load().await;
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
        let platforms = platforms(
            configuration,
            &clock,
            wireless_on_plug.clone(),
            local_network.clone(),
            adb_in_use_by_another_trail,
        );
        let mut runtime = DaemonRuntimeServiceConfiguration::new(resources.daemon_boot_id.clone(), platforms.adapters);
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
        runtime.known_devices = Arc::new(FileKnownDeviceStore::new(data_directory));
        // Next to the location library: the last location applied to an iOS device, which cannot be
        // read back.
        runtime.persisted_location_file = Some(data_directory.join("location").join("applied-v1.json"));
        runtime.local_network = local_network;
        let environment = |key: &str| std::env::var(key).ok();
        let ios = IosProviderConfiguration::resolve(data_directory, &environment, current_executable().as_deref())
            .map(|provider| IosDevices::new(IosProvider::new(provider)));
        runtime.foreign_devices = ios.as_ref().map(IosDevices::selectable);
        let runtime = DaemonRuntimeService::new(runtime)?;

        let usage_follow = follow_usage(runtime.clone(), wireless_on_plug);
        let mut application = DaemonApplicationConfiguration::new(
            runtime,
            data_directory.clone(),
            TrailPaths::new(data_directory).cache().join("device-frames"),
        );
        application.device_model_source = Arc::new(AndroidFoldModelSource {
            sources: AndroidFoldArtSources::process(data_directory),
            cache_directory: TrailPaths::new(data_directory).cache().join("device-models"),
        });
        application.crash_evidence_providers = platforms.crash_evidence_providers;
        let microphone = AndroidEmulatorMicrophoneProvider::new(None, None, clock.clone());
        application.microphone_provider = Some(Arc::new(MicrophoneProviders::new(
            [(DeviceNamespace::AndroidEmulator, Arc::new(microphone) as Arc<dyn MicrophoneProvider>)],
            None,
        )));
        application.platform_setup_providers = vec![android_platform_setup(data_directory, platforms.emulator)];
        application.platform_setup_disk_space = Arc::new(|| {
            let volume = Path::new("/");
            system_free_disk_bytes(volume)
                .map(|free_bytes| HostDiskSpace { free_bytes, volume: volume.display().to_string() })
        });
        application.stream_clock = clock.clone();
        application.physical_device_preferences = physical_device_preferences;
        application.watch_stream_relay = Arc::new(ForeignWatchStreamRelay);
        let remote_access = RemoteAccess::new(data_directory, RemoteHostTransportOptions::new(clock));
        let mut composition =
            Self::assemble_with_remote(application, ios, Some(remote_access), vec![usage_follow]).await;
        // Previews drawn by an older daemon are drawn again, in the background.
        let drawing = composition.application.clone();
        composition._background.push(OwnedTask::spawn(async move { drawing.refresh_stale_previews().await }));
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

    /// [`Self::assemble_with_ios`] with Trail Remote's access, whose listener serves the same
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
        let application = DaemonApplication::new(configuration);
        application.start_device_follow().await;
        let mut operations: Arc<dyn DaemonOperations> = Arc::new(OperationTable::new(OperationServices {
            application: application.clone(),
            remote_access: remote_access.as_ref().map(|remote| remote.service.clone()),
        }));
        let mut registry = ObservationTopicRegistry::standard(&application);
        if let Some(ios) = &ios {
            operations = ios.operations(operations, application.clone());
            registry = ios.topics(&registry);
        }
        let observation_channel = DaemonObservationChannelContext { hub, registry, daemon_boot_id };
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
            let usage = runtime.device_usage().into_iter();
            let used: HashSet<_> = usage.filter(|(_, usage)| usage.requested).map(|(device_id, _)| device_id).collect();
            wireless_on_plug.set_owned(used);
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
) -> Platforms {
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
    let emulator_tools = Arc::new(AndroidEmulatorPlatform::provider(
        emulator_configuration.clone(),
        &HostToolOverrides::default(),
        &HostEnvironment::process(),
    ));
    // Physical Android devices: presence pushed by the adb server, never polled; Sessions install
    // the emulator's Runner APK with the same adb.
    let mut parts =
        AndroidDeviceAdapterParts::host(android_device_runner_setup(&emulator_configuration), clock.clone());
    let home = user_home().unwrap_or_default();
    parts.adb_server_record = Some(adb_server_record_file(&|key| std::env::var(key).ok(), &home));
    parts.wireless_on_plug = wireless_on_plug;
    parts.local_network = local_network;
    parts.adb_in_use_by_another_trail = adb_in_use_by_another_trail;
    let device = AndroidDeviceAdapter::new(parts);
    let of_device_tools = tracker.clone();
    let device_tools = Arc::new(AndroidDevicePlatform::provider(
        &device,
        &configuration.data_directory,
        Arc::new(SubprocessRunner),
        Arc::new(move || of_device_tools.changes()),
    ));
    let emulator = AndroidEmulatorAdapter::new(AndroidEmulatorAdapterHost {
        configuration: emulator_configuration,
        device_changes: Some(Arc::new(move || of_adapter.changes())),
        clock: clock.clone(),
        encoder_factory: Arc::new(VideoToolboxH264EncoderFactory),
        ..AndroidEmulatorAdapterHost::default()
    });
    Platforms {
        adapters: vec![emulator.clone(), device.clone()],
        // Every provider that can watch its platform for crashes does.
        crash_evidence_providers: vec![emulator_tools.clone(), device_tools.clone()],
        tool_providers: vec![emulator_tools, device_tools],
        emulator,
        device_catalog_changes: DaemonDeviceCatalogChanges::merging(vec![
            DaemonDeviceCatalogChanges::new(move || tracker.changes()),
            DaemonDeviceCatalogChanges::new(move || device.catalog_changes()),
        ]),
    }
}
