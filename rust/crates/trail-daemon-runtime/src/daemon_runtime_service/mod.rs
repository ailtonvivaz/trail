//! The bridge from the daemon to the one Runtime.

mod accessibility;
mod applications;
mod camera;
mod devices;
mod logs;
mod observe;
mod pairing;
mod posture;
mod screen;
mod sessions;
mod signals;
mod tools;

pub use accessibility::{ScreenReaderReadResult, ScreenReaderStateChange};
pub use applications::{DaemonApplicationContextObservation, DaemonApplicationOperation};
pub use camera::DaemonHostCameraCatalogResult;

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::PathBuf;
use std::sync::Arc;

use futures_util::FutureExt;
use trail_base::{
    ChangeSignal, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventStream, OwnedTask, SharedClock,
    SharedIdGenerator, TrailError, TrailErrorCode, TrailResult, UuidRuntimeIdGenerator, capability_of, merged_signals,
};
use trail_daemon_services::{DeviceCatalog, DiscoverDevices, ForeignDeviceInventory, KnownDeviceTracker};
use trail_device::{
    DeviceDescriptor, DeviceDiscovery, DeviceDiscoveryProvider, DeviceDiscoverySnapshot, DeviceObservedState,
    DeviceOwnershipRegistry, DeviceReferenceCatalog, DeviceRestoreLedger, HostPlatformConfiguration,
    InMemoryDeviceRestoreLedger, InMemoryKnownDeviceStore, KnownDeviceStore, LocalNetworkIntent,
    PhysicalDeviceDeferredPresenceReporting, PhysicalDeviceDisconnectionExplaining, UnsharedDeviceOwnershipRegistry,
};
use trail_location::{LocationAppliedStateStore, LocationPersistedStateStore, LocationStateTrackingLifecycleSink};
use trail_runtime::RuntimeShutdownReport;
use trail_session::{RuntimeCoordinator, RuntimeCoordinatorConfiguration, RuntimePolicy, SessionAdapter};
use trail_stream::{NoopRuntimeLifecycleEventSink, RuntimeLifecycleEventSink};
use trail_tools::{ToolProvider, TrailToolbox};
use trail_wire::{DaemonAdapterDescriptor, DaemonAdapterStatus};

use crate::{
    DaemonDeviceCatalogChanges, DaemonDeviceObservationSource, DaemonJavaScriptLogs, DaemonLeaseChangeFeed,
    DaemonReactNativeInspector, DaemonSessionObservationSignalSink, DaemonSessionObservationSource,
    DaemonSessionSignalRelays, StoppingDevices,
};

/// What a [`DaemonRuntimeService`] is made of. `new` fills in the defaults: every adapter ready, the
/// default policy, the continuous clock, no host signals, nothing remembered and nobody else on the
/// machine.
pub struct DaemonRuntimeServiceConfiguration {
    pub daemon_boot_id: String,
    pub adapters: Vec<Arc<dyn SessionAdapter>>,
    pub instances: Option<Arc<trail_instance::Instances>>,
    /// The devices Appium servers provide. Like app instances they are no part of host readiness.
    pub appium: Option<Arc<trail_appium::AppiumHost>>,
    /// The tools of each platform, one provider per device namespace.
    pub tool_providers: Vec<Arc<dyn ToolProvider>>,
    pub adapter_descriptors: Option<Vec<DaemonAdapterDescriptor>>,
    pub policy: RuntimePolicy,
    pub clock: SharedClock,
    pub id_generator: SharedIdGenerator,
    pub lifecycle_sink: Arc<dyn RuntimeLifecycleEventSink>,
    pub ownership: Arc<dyn DeviceOwnershipRegistry>,
    pub restore_ledger: Arc<dyn DeviceRestoreLedger>,
    pub device_catalog_changes: DaemonDeviceCatalogChanges,
    pub known_devices: Arc<dyn KnownDeviceStore>,
    /// The last location applied to an iOS device, which cannot be read back; `None` forgets it with
    /// the daemon.
    pub persisted_location_file: Option<PathBuf>,
    /// Granted by the user's Wi-Fi gestures (use over Wi-Fi, pair, connect): the Bonjour browse and
    /// the adb server's mDNS wait for it.
    pub local_network: Arc<LocalNetworkIntent>,
    /// The devices of a platform another process of this daemon drives: a selector can name them.
    pub foreign_devices: Option<Arc<dyn ForeignDeviceInventory>>,
}

impl DaemonRuntimeServiceConfiguration {
    pub fn new(daemon_boot_id: impl Into<String>, adapters: Vec<Arc<dyn SessionAdapter>>) -> Self {
        Self {
            daemon_boot_id: daemon_boot_id.into(),
            adapters,
            instances: None,
            appium: None,
            tool_providers: Vec::new(),
            adapter_descriptors: None,
            policy: RuntimePolicy::DEFAULT,
            clock: ContinuousRuntimeClock::shared(),
            id_generator: Arc::new(UuidRuntimeIdGenerator),
            lifecycle_sink: Arc::new(NoopRuntimeLifecycleEventSink),
            ownership: Arc::new(UnsharedDeviceOwnershipRegistry::new()),
            restore_ledger: Arc::new(InMemoryDeviceRestoreLedger::new()),
            device_catalog_changes: DaemonDeviceCatalogChanges::no_host_signals(),
            known_devices: Arc::new(InMemoryKnownDeviceStore::default()),
            persisted_location_file: None,
            local_network: Arc::new(LocalNetworkIntent::default()),
            foreign_devices: None,
        }
    }
}

/// The transport-neutral bridge from the daemon application to the sole Trail Runtime.
pub struct DaemonRuntimeService {
    daemon_boot_id: String,
    adapter_descriptors: Vec<DaemonAdapterDescriptor>,
    adapters: Vec<Arc<dyn SessionAdapter>>,
    runtime: Arc<RuntimeCoordinator>,
    appium: Option<Arc<trail_appium::AppiumHost>>,
    instances: Arc<trail_instance::Instances>,
    clock: SharedClock,
    /// The host's catalog signals (CoreSimulator device set, adb device tracking), opened once for
    /// the daemon's life and shared by the power watch and the observations.
    host_catalog_signal: ChangeSignal<()>,
    /// The relays of `observe_session_signal`, each holding a Session lease while its signal lives.
    session_signals: DaemonSessionSignalRelays,
    session_observation_source: DaemonSessionObservationSource,
    device_observation_source: DaemonDeviceObservationSource,
    /// Every lease taken and let go, for who uses each device (`deviceDrivers`).
    lease_changes: Arc<DaemonLeaseChangeFeed>,
    device_catalog: Arc<DeviceCatalog>,
    known_device_tracker: Arc<KnownDeviceTracker>,
    known_device_changes: ChangeSignal<()>,
    stopping_devices: StoppingDevices,
    local_network: Arc<LocalNetworkIntent>,
    toolbox: TrailToolbox,
    react_native: DaemonReactNativeInspector,
    javascript_logs: DaemonJavaScriptLogs,
    /// Live as long as the service: the host signal relay and the reconnection nudge.
    _relays: [OwnedTask<()>; 2],
}

impl fmt::Debug for DaemonRuntimeService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DaemonRuntimeService").field("daemon_boot_id", &self.daemon_boot_id).finish_non_exhaustive()
    }
}

impl DaemonRuntimeService {
    pub fn new(configuration: DaemonRuntimeServiceConfiguration) -> TrailResult<Arc<Self>> {
        let DaemonRuntimeServiceConfiguration {
            daemon_boot_id,
            adapters,
            instances,
            appium,
            mut tool_providers,
            adapter_descriptors,
            policy,
            clock,
            id_generator,
            lifecycle_sink,
            ownership,
            restore_ledger,
            device_catalog_changes,
            known_devices,
            persisted_location_file,
            local_network,
            foreign_devices,
        } = configuration;
        if daemon_boot_id.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Daemon boot ID must not be empty."));
        }
        let mut descriptors = match adapter_descriptors {
            Some(descriptors) => descriptors,
            None => adapters
                .iter()
                .map(|adapter| {
                    DaemonAdapterDescriptor::new(
                        adapter.adapter_id(),
                        adapter.namespace(),
                        DaemonAdapterStatus::Ready,
                        None,
                    )
                })
                .collect::<TrailResult<_>>()?,
        };
        validate(&descriptors)?;
        descriptors.sort_by(|a, b| {
            (a.namespace.as_str(), a.adapter_id.as_str()).cmp(&(b.namespace.as_str(), b.adapter_id.as_str()))
        });

        let persistence = persisted_location_file.map(|file| Arc::new(LocationPersistedStateStore::new(file)));
        let location_state_store = Arc::new(LocationAppliedStateStore::new(persistence));
        let observation_sink = Arc::new(DaemonSessionObservationSignalSink::new(Arc::new(
            LocationStateTrackingLifecycleSink::new(location_state_store.clone(), lifecycle_sink),
        )));
        let lease_changes = Arc::new(DaemonLeaseChangeFeed::new());
        // Instance adapters serve explicitly named Sessions only. They do not participate
        // in host readiness, catalog discovery or the list of system device providers.
        let instances = instances.unwrap_or_else(|| trail_instance::Instances::new(Vec::new(), clock.clone()));
        let mut session_adapters = adapters.clone();
        session_adapters.extend(instances.adapters());
        let mut device_catalog_changes = device_catalog_changes;
        if let Some(appium) = &appium {
            session_adapters.extend(appium.adapters());
            tool_providers.extend(trail_appium::tool_providers());
            let host = appium.clone();
            device_catalog_changes = DaemonDeviceCatalogChanges::merging(vec![
                device_catalog_changes,
                DaemonDeviceCatalogChanges::new(move || host.changes()),
            ]);
            // A server may be slow to answer, and nothing waits for this.
            let host = appium.clone();
            tokio::spawn(async move {
                for failure in host.end_leftover_sessions().await {
                    devices::OWNERSHIP_LOG.notice(
                        "A leftover Appium session could not be ended yet",
                        &[("code", trail_logging::LogValue::public(failure.code.as_str()))],
                    );
                }
            });
        }
        let runtime = RuntimeCoordinator::new(RuntimeCoordinatorConfiguration {
            policy,
            clock: clock.clone(),
            id_generator,
            lifecycle_sink: observation_sink.clone(),
            lease_change_sink: lease_changes.clone(),
            ownership,
            restore_ledger,
            ..RuntimeCoordinatorConfiguration::new(daemon_boot_id.clone(), session_adapters)
        })?;
        instances.bind(&runtime);

        // A device stopped outside Trail ends its Session at once (`RuntimeCoordinator`): the watch
        // owns its own host signals (CoreSimulator device set, adb device tracking) for the
        // daemon's life, so it reacts whether or not a client observes the catalog; a long interval
        // is the safety net.
        let host_catalog_signal = ChangeSignal::new();
        let mut host_changes = device_catalog_changes.open();
        let host_signal = host_catalog_signal.clone();
        let host_relay = OwnedTask::spawn(async move {
            while host_changes.next().await.is_some() {
                host_signal.notify_all();
            }
        });
        runtime.start_power_watch(host_catalog_signal.changes(None));
        // Another Trail on this computer may ask for a device this one drives (the user's take over).
        runtime.start_ownership_watch();
        // A reconnecting device tries at once when the host catalog or a holder changed, instead of
        // waiting for its next interval.
        let mut availability = merged_signals(vec![runtime.holder_changes(), host_catalog_signal.changes(None)]);
        let weak_runtime = Arc::downgrade(&runtime);
        let availability_relay = OwnedTask::spawn(async move {
            while availability.next().await.is_some() {
                let Some(runtime) = weak_runtime.upgrade() else { break };
                runtime.note_device_availability();
            }
        });

        let session_observation_source =
            DaemonSessionObservationSource::new(daemon_boot_id.clone(), runtime.clone(), observation_sink.clone());
        // The catalog lists what discovery sees plus the physical devices Trail remembers.
        let known_device_tracker = Arc::new(
            KnownDeviceTracker::new(discover_with(&runtime), known_devices)
                .explaining_disconnection({
                    let adapters = adapters.clone();
                    Arc::new(move |device_id| {
                        adapters.iter().find_map(|adapter| {
                            capability_of::<dyn PhysicalDeviceDisconnectionExplaining, _>(adapter)?
                                .disconnection_explanation(device_id)
                        })
                    })
                })
                .deferring_network_devices({
                    let (adapters, runtime) = (adapters.clone(), runtime.clone());
                    Arc::new(move || deferred_network_devices(&adapters, &runtime))
                }),
        );
        // Forgetting a device changes the catalog with no host signal behind it.
        let known_device_changes: ChangeSignal<()> = ChangeSignal::new();
        let tracker = known_device_tracker.clone();
        let discover = Arc::new(move || {
            let tracker = tracker.clone();
            async move { tracker.snapshot().await }.boxed()
        });
        let device_catalog = Arc::new(DeviceCatalog::new(discover).choosing_among(foreign_devices).knowing_use({
            let runtime = runtime.clone();
            Arc::new(move || runtime.devices_in_use())
        }));
        let (catalog, forgotten) = (device_catalog.clone(), known_device_changes.clone());
        let device_observation_source = DaemonDeviceObservationSource::new(
            Arc::new(move || {
                let catalog = catalog.clone();
                async move { catalog.snapshot(true).await }.boxed()
            }),
            DaemonDeviceCatalogChanges::merging(vec![
                device_catalog_changes,
                DaemonDeviceCatalogChanges::new(move || forgotten.changes(None)),
            ]),
            observation_sink,
        );
        let toolbox = TrailToolbox::new(tool_providers, location_state_store)?;
        let react_native = DaemonReactNativeInspector::new(toolbox.clone(), device_catalog.clone());
        Ok(Arc::new(Self {
            daemon_boot_id,
            instances,
            appium,
            adapter_descriptors: descriptors,
            adapters,
            runtime,
            clock,
            host_catalog_signal,
            session_signals: DaemonSessionSignalRelays::new(),
            session_observation_source,
            device_observation_source,
            lease_changes,
            device_catalog,
            known_device_tracker,
            known_device_changes,
            stopping_devices: StoppingDevices::new(),
            local_network,
            toolbox,
            javascript_logs: DaemonJavaScriptLogs::new(react_native.connecting()),
            react_native,
            _relays: [host_relay, availability_relay],
        }))
    }

    pub fn daemon_boot_id(&self) -> &str {
        &self.daemon_boot_id
    }

    pub fn adapter_descriptors(&self) -> &[DaemonAdapterDescriptor] {
        &self.adapter_descriptors
    }

    pub fn lease_changes(&self) -> &Arc<DaemonLeaseChangeFeed> {
        &self.lease_changes
    }

    /// Static descriptors, with an adapter whose host toolchain is absent projected as
    /// `not_configured` from the adapter's own evidence.
    /// The person's gesture that allows the local network, shared with the adapters.
    pub fn local_network(&self) -> &Arc<LocalNetworkIntent> {
        &self.local_network
    }

    pub async fn adapter_health(&self) -> Vec<DaemonAdapterDescriptor> {
        let mut health = Vec::with_capacity(self.adapter_descriptors.len());
        for descriptor in &self.adapter_descriptors {
            let adapter = self.adapters.iter().find(|adapter| adapter.adapter_id() == descriptor.adapter_id);
            let configuration = match adapter {
                Some(adapter) => adapter.host_platform_configuration().await,
                None => HostPlatformConfiguration::Configured,
            };
            health.push(match configuration {
                HostPlatformConfiguration::NotConfigured(setup) => {
                    descriptor.projecting(DaemonAdapterStatus::NotConfigured, Some(setup.diagnostic()))
                }
                HostPlatformConfiguration::Configured => descriptor.clone(),
            });
        }
        health
    }

    pub async fn discover_devices(&self) -> DeviceDiscoverySnapshot {
        self.device_catalog.snapshot(true).await
    }

    /// A host audio change only affects booted iOS simulators. Discovery of physical devices and
    /// Android emulators can wait on unrelated transports while the host's audio restarts.
    pub async fn open_simulators(&self) -> Vec<DeviceDescriptor> {
        let is_open_simulator = |device: &DeviceDescriptor| {
            device.device_id.namespace() == DeviceNamespace::IosSimulator
                && device.observed_state == DeviceObservedState::Started
        };
        let simulators = self
            .adapters
            .iter()
            .filter(|adapter| adapter.namespace() == DeviceNamespace::IosSimulator)
            .map(|adapter| adapter.clone() as Arc<dyn DeviceDiscoveryProvider>)
            .collect();
        DeviceDiscovery::new(simulators).discover().await.devices.into_iter().filter(is_open_simulator).collect()
    }

    /// The saved devices changed, with no host signal behind it.
    pub fn invalidate_device_catalog(&self) {
        self.device_catalog.invalidate();
    }

    pub fn appium(&self) -> Option<&Arc<trail_appium::AppiumHost>> {
        self.appium.as_ref()
    }

    pub fn instances(&self) -> &Arc<trail_instance::Instances> {
        &self.instances
    }

    /// The device as last discovered, without discovering again.
    pub async fn known_device(&self, device_id: &DeviceId) -> Option<DeviceDescriptor> {
        if device_id.is_instance() {
            return self.instances.device(device_id);
        }
        self.device_catalog.snapshot(false).await.devices.into_iter().find(|device| device.device_id == *device_id)
    }

    pub async fn shutdown(&self) -> RuntimeShutdownReport {
        let cleanup = self.instances.shutdown().await;
        let mut report = self.runtime.shutdown().await;
        // A Session ending leaves the server's session open: that one is the device's power.
        if let Some(appium) = &self.appium {
            report.cleanup_failures.extend(appium.end_all_sessions().await);
        }
        if let Err(error) = cleanup {
            report.cleanup_failures.push(trail_runtime::CleanupFailure::new("appInstance", error.code, error.message));
        }
        report
    }

    /// The device and its short reference in a list discovered just now, after an operation that
    /// changed its state; `omitted` names the failure when the list does not have it.
    async fn refreshed_device(&self, device_id: &DeviceId, omitted: &str) -> TrailResult<(DeviceDescriptor, String)> {
        self.device_catalog.invalidate();
        let snapshot = self.device_catalog.snapshot(true).await;
        let missing = || TrailError::new(TrailErrorCode::Internal, omitted).detail("deviceId", device_id.as_str());
        let device =
            snapshot.devices.iter().find(|device| device.device_id == *device_id).cloned().ok_or_else(missing)?;
        let mut references = DeviceReferenceCatalog::default().references(&snapshot.devices)?;
        let reference = references.remove(device_id).ok_or_else(missing)?;
        Ok((device, reference))
    }

    /// The other Trail holding each device of `snapshot`, for the ones another Trail holds.
    pub fn device_holders(&self, snapshot: &DeviceDiscoverySnapshot) -> HashMap<DeviceId, trail_device::DeviceHolder> {
        let held = |device: &DeviceDescriptor| {
            self.runtime.foreign_holder(&device.device_id).map(|holder| (device.device_id.clone(), holder))
        };
        snapshot.devices.iter().filter_map(held).collect()
    }

    /// The other Trail on this computer that holds `device_id`, if any.
    pub fn foreign_holder(&self, device_id: &DeviceId) -> Option<trail_device::DeviceHolder> {
        self.runtime.foreign_holder(device_id)
    }

    /// A signal each time another Trail may have taken or let go of a device.
    pub fn holder_changes(&self) -> EventStream<()> {
        self.runtime.holder_changes()
    }

    /// The devices this daemon is stopping now (the catalog's `stopping` display state).
    pub fn stopping_device_ids(&self) -> HashSet<DeviceId> {
        self.stopping_devices.ids()
    }

    /// A signal each time the set of devices being stopped changes.
    pub fn stopping_changes(&self) -> EventStream<()> {
        self.stopping_devices.changes()
    }

    /// A signal each time a device may have become reachable to this daemon: another Trail took or
    /// let go of it, or the host reported a catalog change (a boot, a shutdown, an adb transport).
    pub fn device_availability_changes(&self) -> EventStream<()> {
        merged_signals(vec![self.runtime.holder_changes(), self.host_catalog_signal.changes(None)])
    }

    /// `device_availability_changes`, or a physical device someone began to use: the readings that
    /// open nothing by themselves may answer now.
    pub fn device_reading_recoveries(&self) -> EventStream<()> {
        merged_signals(vec![self.device_availability_changes(), self.runtime.session_openings()])
    }
}

fn discover_with(runtime: &Arc<RuntimeCoordinator>) -> DiscoverDevices {
    let runtime = runtime.clone();
    Arc::new(move || {
        let runtime = runtime.clone();
        async move { runtime.discover_devices().await }.boxed()
    })
}

fn deferred_network_devices(adapters: &[Arc<dyn SessionAdapter>], runtime: &RuntimeCoordinator) -> HashSet<DeviceId> {
    adapters
        .iter()
        .filter_map(capability_of::<dyn PhysicalDeviceDeferredPresenceReporting, _>)
        .flat_map(|reporter| reporter.deferred_network_device_ids())
        .filter(|device_id| runtime.foreign_holder(device_id).is_some())
        .collect()
}

fn validate(descriptors: &[DaemonAdapterDescriptor]) -> TrailResult<()> {
    let mut adapter_ids = HashSet::new();
    for descriptor in descriptors {
        if !adapter_ids.insert(&descriptor.adapter_id) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Daemon adapter descriptors must have unique IDs.",
            )
            .detail("adapterId", &descriptor.adapter_id));
        }
    }
    Ok(())
}
