//! The physical iPhone and iPad platform (`ios-device:<UDID>`). Discovery is usbmuxd presence plus
//! one cached lockdown read per device; there is no poll, the catalog follows the presence
//! signals. A Session is one tunnel generation, opened over USB when the cable is there and over
//! the network otherwise. Physical devices are never started or stopped by Trail.

mod prepare;
pub use prepare::IosDevicePreparing;
mod restart;
mod session;
mod wireless;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::join_all;
use trail_base::{
    Buffering, Capabilities, CapabilityRequest, ContinuousRuntimeClock, DeviceId, DeviceNamespace, EventStream,
    OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult, event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDiscoveryProvider, DeviceObservedState, DeviceRestartResult, DeviceTransport,
    HostReadinessEvidence, HostReadinessProbe, PhysicalDeviceDeferredPresenceReporting,
    PhysicalDeviceDisconnectionExplaining, PhysicalDeviceWirelessUsing, ReadinessCheckStatus, SafeDiagnostic,
    WirelessOnPlugPolicy,
};
use trail_ios_device_contracts::{
    IosDeviceGeneration, IosDeviceGenerationOpening, IosDeviceHostInstalling, IosDeviceSlowLinkTracker,
};
use trail_ios_device_link::{
    IosDdiStatusReading, IosDeviceDescriptorMapper, IosDeviceFrameResolvers, IosDevicePresenceMonitor,
    IosDeviceReadinessChecks, IosDeviceRestarting, IosLibraryAbiReader, IosLockdownFailure, IosLockdownOutcome,
    IosLockdownReading, IosNetworkLossExplanation, IosPresentDevice, IosWindowsUsbSupportReader, IosWirelessEnabling,
    IosWirelessStateReading, UsbMuxdClient,
};
use trail_ios_shared::IosSignalBroadcast;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, DeviceShellFrameProvider, GenerationToken, PlatformDeviceFrame,
    SessionSetupFailure, SessionTeardownReport,
};
use trail_screen_recording::{ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};
use trail_session::{RuntimePolicy, SessionAdapter};

static LOG: Logger = Logger::new(Area::Ios, "device-discovery");
static SESSION_LOG: Logger = Logger::new(Area::Ios, "device-session");

const FAILURE_RETRY: Duration = Duration::from_secs(3);

/// The first iOS major version whose VoiceOver reads touches sent from the host.
pub struct PhysicalDeviceVoiceOver;

impl PhysicalDeviceVoiceOver {
    pub const FIRST_HOST_TOUCH_MAJOR_VERSION: i64 = 27;
}

/// What the adapter is made of. [`IosDeviceAdapterParts::new`] fills the defaults; the daemon
/// replaces what it has.
pub struct IosDeviceAdapterParts {
    pub lockdown: Arc<dyn IosLockdownReading>,
    pub generations: Arc<dyn IosDeviceGenerationOpening>,
    pub restarter: Option<Arc<dyn IosDeviceRestarting>>,
    pub wireless: Option<Arc<dyn IosWirelessEnabling>>,
    pub preparation: Option<Arc<dyn IosDevicePreparing>>,
    pub ddi_status: Option<Arc<dyn IosDdiStatusReading>>,
    pub wireless_state: Option<Arc<dyn IosWirelessStateReading>>,
    pub library_abi: Option<IosLibraryAbiReader>,
    /// What Windows needs from Apple; `None` on the other systems.
    pub windows_usb_support: Option<IosWindowsUsbSupportReader>,
    pub wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    pub presence: Arc<IosDevicePresenceMonitor>,
    pub clock: SharedClock,
    /// Where the markers of the media sessions left on a device are kept.
    pub media_marker_directory: Option<PathBuf>,
    pub slow_link_threshold: usize,
    pub host_installer: Option<Arc<dyn IosDeviceHostInstalling>>,
    /// Makes the sound file of a video asked to have sound.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
    /// Plays the sound that arrives with a USB screen stream.
    pub cmio_monitor: Option<trail_ios_device_stream::IosDeviceMonitorFactory>,
}

impl IosDeviceAdapterParts {
    /// USB presence only, no Wi-Fi switches and no sound.
    pub fn new(lockdown: Arc<dyn IosLockdownReading>, generations: Arc<dyn IosDeviceGenerationOpening>) -> Self {
        Self {
            lockdown,
            generations,
            restarter: None,
            wireless: None,
            preparation: None,
            ddi_status: None,
            wireless_state: None,
            library_abi: None,
            windows_usb_support: None,
            wireless_on_plug: Arc::new(WirelessOnPlugPolicy::new(false)),
            presence: Arc::new(IosDevicePresenceMonitor::new(
                UsbMuxdClient::new(UsbMuxdClient::DEFAULT_SOCKET_PATH),
                IosDevicePresenceMonitor::DEFAULT_RECONNECT_DELAY,
                IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
                None,
                Arc::default(),
            )),
            clock: ContinuousRuntimeClock::shared(),
            media_marker_directory: None,
            slow_link_threshold: IosDeviceSlowLinkTracker::DEFAULT_THRESHOLD,
            host_installer: None,
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
            cmio_monitor: None,
        }
    }
}

struct CacheEntry {
    attach_generation: u64,
    outcome: IosLockdownOutcome,
    is_failure: bool,
    read_at: u64,
}

struct LiveGeneration {
    session_id: String,
    generation: Arc<dyn IosDeviceGeneration>,
    slow_link: Arc<IosDeviceSlowLinkTracker>,
    /// The cable was there at open and failed: the network route is not a downgrade to leave.
    usb_failed_at_open: bool,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // What these guard is replaced whole, never left half written.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct IosDeviceAdapter {
    this: Weak<Self>,
    parts: IosDeviceAdapterParts,
    device_frames: IosDeviceFrameResolvers,
    cache: Mutex<HashMap<String, CacheEntry>>,
    live: Mutex<HashMap<DeviceId, LiveGeneration>>,
    /// Plugs (by attach generation) the Wi-Fi on plug policy has already applied to.
    wireless_handled: Mutex<HashMap<String, u64>>,
    /// Plugs whose Wi-Fi Trail turned on (or found on).
    wireless_turned_on: Mutex<HashMap<String, u64>>,
    /// What changes the catalog besides presence: Sessions, slow links, Wi-Fi switches.
    session_changes: Arc<IosSignalBroadcast>,
    watches: Mutex<Vec<OwnedTask<()>>>,
}

impl IosDeviceAdapter {
    pub const ADAPTER_ID: &'static str = "ios-device";

    pub fn new(parts: IosDeviceAdapterParts) -> Arc<Self> {
        // Subscribed before the tasks start, so a change right after this is not missed.
        let mut policy_changes = parts.wireless_on_plug.changes();
        let mut ownership_changes = parts.wireless_on_plug.ownership_changes();
        let adapter = Arc::new_cyclic(|this| Self {
            this: this.clone(),
            parts,
            device_frames: IosDeviceFrameResolvers::default(),
            cache: Mutex::default(),
            live: Mutex::default(),
            wireless_handled: Mutex::default(),
            wireless_turned_on: Mutex::default(),
            session_changes: Arc::new(IosSignalBroadcast::new()),
            watches: Mutex::default(),
        });
        let weak = adapter.this.clone();
        let policy_watch = OwnedTask::spawn(async move {
            while let Some(enabled) = policy_changes.next().await {
                let Some(adapter) = weak.upgrade() else { return };
                if enabled {
                    adapter.apply_wireless_to_plugged_devices(true);
                }
            }
        });
        // A device that became owned gets its plug applied once (unowned plugs are never marked
        // handled).
        let weak = adapter.this.clone();
        let ownership_watch = OwnedTask::spawn(async move {
            while ownership_changes.next().await.is_some() {
                let Some(adapter) = weak.upgrade() else { return };
                adapter.apply_wireless_to_plugged_devices(false);
            }
        });
        *locked(&adapter.watches) = vec![policy_watch, ownership_watch];
        adapter
    }

    /// A signal each time the device catalog may have changed. It ends with `shutdown_adapter`.
    pub fn catalog_changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let mut presence = self.parts.presence.changes();
        let mut sessions = self.session_changes.subscribe();
        let relayed = sender.clone();
        let relay = OwnedTask::spawn(async move {
            let from_presence = async {
                while presence.next().await.is_some() {
                    relayed.send(());
                }
            };
            let from_sessions = async {
                while sessions.next().await.is_some() {
                    relayed.send(());
                }
            };
            tokio::join!(from_presence, from_sessions);
            relayed.finish();
        });
        sender.on_termination(move |_| drop(relay));
        stream
    }

    fn not_found(device_id: &DeviceId) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotFound, "The physical device was not found.")
            .detail("deviceId", device_id.as_str())
    }

    fn readiness_checks(&self) -> IosDeviceReadinessChecks {
        let presence = self.parts.presence.clone();
        let access = self.parts.presence.clone();
        let mut checks = IosDeviceReadinessChecks::new(
            Arc::new(move || {
                let presence = presence.clone();
                Box::pin(async move { presence.probe_usb_muxd().await })
            }),
            self.parts.lockdown.clone(),
        )
        .local_network_access(Arc::new(move || access.local_network_access()));
        if let Some(windows_usb_support) = &self.parts.windows_usb_support {
            checks = checks.windows_usb_support(windows_usb_support.clone());
        }
        if let Some(library_abi) = &self.parts.library_abi {
            checks = checks.library_abi(library_abi.clone());
        }
        if let Some(ddi_status) = &self.parts.ddi_status {
            checks = checks.ddi_status(ddi_status.clone());
        }
        if let Some(wireless_state) = &self.parts.wireless_state {
            checks = checks.wireless_state(wireless_state.clone());
        }
        checks
    }

    /// The lockdown answer of a plug, read once while it is usable; a failure is asked again
    /// after `FAILURE_RETRY`.
    async fn outcome(&self, device: &IosPresentDevice) -> IosLockdownOutcome {
        let now = self.parts.clock.now();
        if let Some(cached) = locked(&self.cache).get(&device.udid)
            && cached.attach_generation == device.attach_generation
            && (!cached.is_failure || u128::from(now.wrapping_sub(cached.read_at)) < FAILURE_RETRY.as_nanos())
        {
            return cached.outcome.clone();
        }

        let (outcome, is_failure) = match self.parts.lockdown.read_values(&device.udid, device.active_transport()).await
        {
            Ok(values) => {
                // Developer Mode turned on (restart + "Turn On") raises no usbmuxd event
                // either: an answer that still needs the user is asked again like a failure,
                // or the device would stay unavailable until replugged.
                let needs_user = values.developer_mode_enabled == Some(false);
                self.enable_wireless_once(device);
                (IosLockdownOutcome::Values(values), needs_user)
            }
            Err(failure) => {
                LOG.debug(
                    "lockdown read failed",
                    &[("device", LogValue::id(&device.udid)), ("failure", LogValue::private(&failure))],
                );
                let outcome = match failure {
                    IosLockdownFailure::Untrusted(_) => IosLockdownOutcome::Untrusted,
                    IosLockdownFailure::Locked(_) => IosLockdownOutcome::Locked,
                    IosLockdownFailure::NotFound(message) | IosLockdownFailure::Other(message) => {
                        IosLockdownOutcome::Unreadable(message)
                    }
                };
                (outcome, true)
            }
        };
        locked(&self.cache).insert(
            device.udid.clone(),
            CacheEntry {
                attach_generation: device.attach_generation,
                outcome: outcome.clone(),
                is_failure,
                read_at: now,
            },
        );
        outcome
    }

    /// The device refused a Session: an answer that called it usable is read again.
    fn forget_usable_answer(&self, udid: &str) {
        let dropped = {
            let mut cache = locked(&self.cache);
            let usable = cache.get(udid).is_some_and(|entry| !entry.is_failure);
            if usable {
                cache.remove(udid);
            }
            usable
        };
        if dropped {
            self.session_changes.signal();
        }
    }
}

impl Capabilities for IosDeviceAdapter {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request
            .offer::<dyn DeviceShellFrameProvider>(|| self.clone())
            .offer::<dyn PhysicalDeviceDeferredPresenceReporting>(|| self.clone())
            .offer::<dyn PhysicalDeviceDisconnectionExplaining>(|| self.clone())
            .offer::<dyn PhysicalDeviceWirelessUsing>(|| self.clone());
    }
}

#[async_trait]
impl DeviceDiscoveryProvider for IosDeviceAdapter {
    fn adapter_id(&self) -> String {
        Self::ADAPTER_ID.to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        let present = self.parts.presence.current_devices().await?;
        let udids: HashSet<&str> = present.iter().map(|device| device.udid.as_str()).collect();
        locked(&self.cache).retain(|udid, _| udids.contains(udid.as_str()));

        let outcomes = join_all(present.iter().map(|device| self.outcome(device))).await;

        let observed_at = self.parts.clock.now();
        let (session_transports, slow) = {
            let live = locked(&self.live);
            let transports: HashMap<String, DeviceTransport> = live
                .iter()
                .map(|(id, live)| (id.native_identifier().to_owned(), live.generation.info().transport))
                .collect();
            let slow: HashSet<String> = live
                .iter()
                .filter(|(_, live)| live.slow_link.is_slow())
                .map(|(id, _)| id.native_identifier().to_owned())
                .collect();
            (transports, slow)
        };
        let turned_on = locked(&self.wireless_turned_on).clone();
        let mut descriptors = Vec::new();
        for (device, outcome) in present.iter().zip(&outcomes) {
            match IosDeviceDescriptorMapper::descriptor(
                device,
                outcome,
                session_transports.get(&device.udid).copied(),
                slow.contains(&device.udid),
                turned_on.get(&device.udid) == Some(&device.attach_generation),
                observed_at,
            ) {
                Ok(descriptor) => descriptors.push(descriptor),
                Err(error) => LOG.debug(
                    "physical device skipped: its descriptor is invalid",
                    &[
                        ("device", LogValue::id(&device.udid)),
                        ("error.type", LogValue::error_type(&error)),
                        ("error", LogValue::error(&error)),
                    ],
                ),
            }
        }
        descriptors.sort_by(|a, b| a.device_id.as_str().cmp(b.device_id.as_str()));
        Ok(descriptors)
    }
}

#[async_trait]
impl SessionAdapter for IosDeviceAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn check_preparation(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.check_image_preparation(device_id).await
    }

    async fn prepare_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.prepare_image(device_id).await
    }

    fn check_restart(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.restarter(device_id).map(|_| ())
    }

    async fn restart_device(&self, device_id: &DeviceId) -> TrailResult<DeviceRestartResult> {
        self.restart(device_id).await
    }

    async fn probe_host_readiness(&self) -> TrailResult<HostReadinessProbe> {
        let checks = self.readiness_checks();
        let host_checks = checks.host_checks().await?;
        // A silent usbmuxd, or a library of another ABI (every lockdown read would fail), leaves
        // no iPhone usable: the platform is unavailable, not ready with unknown devices.
        let blocking = [IosDeviceReadinessChecks::USBMUXD_CODE, IosDeviceReadinessChecks::LIBRARY_CODE];
        if let Some(blocked) = host_checks
            .iter()
            .find(|check| blocking.contains(&check.code.as_str()) && check.status == ReadinessCheckStatus::Blocked)
        {
            let diagnostic = blocked.diagnostic.clone().unwrap_or_else(|| {
                SafeDiagnostic::new(
                    format!("{}_unavailable", blocked.code),
                    format!("The iPhone host check {} is blocked.", blocked.code),
                    Vec::new(),
                )
            });
            return HostReadinessProbe::unavailable(Self::ADAPTER_ID, self.namespace(), diagnostic, None, host_checks);
        }
        let devices = self.discover_devices().await?;
        let present = self.parts.presence.current_devices().await?;
        let physical_devices = checks.run(&present).await?;
        HostReadinessProbe::discovery(
            Self::ADAPTER_ID,
            self.namespace(),
            &devices,
            HostReadinessEvidence { host_checks, physical_devices, ..HostReadinessEvidence::default() },
        )
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        if device_id.namespace() != self.namespace() {
            return Err(Self::not_found(device_id));
        }
        self.parts
            .presence
            .wait_for_network_handoff(device_id.native_identifier())
            .await
            .map_err(|error| error.detail("deviceId", device_id.as_str()))?;
        self.discover_devices()
            .await?
            .into_iter()
            .find(|device| device.device_id == *device_id)
            .ok_or_else(|| Self::not_found(device_id))
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        self.open_session(device, token).await
    }

    /// Presence alone: the power watch asks often and must not read lockdown.
    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        if device_id.namespace() != self.namespace() {
            return None;
        }
        let known = self.parts.presence.known_devices()?;
        let transports = known
            .iter()
            .find(|device| device.udid == device_id.native_identifier())
            .map_or(&[][..], |device| device.transports.as_slice());
        let started = match locked(&self.live).get(device_id) {
            Some(live) => live.generation.is_alive() && transports.contains(&live.generation.info().transport),
            None => !transports.is_empty(),
        };
        Some(if started { DeviceObservedState::Started } else { DeviceObservedState::Unavailable })
    }

    async fn live_preferred_route_available(&self, device_id: &DeviceId) -> bool {
        if device_id.namespace() != self.namespace() {
            return false;
        }
        let Some(known) = self.parts.presence.known_devices() else { return false };
        let downgraded = locked(&self.live).get(device_id).is_some_and(|live| {
            live.generation.is_alive()
                && live.generation.info().transport == DeviceTransport::Network
                && !live.usb_failed_at_open
        });
        downgraded
            && known
                .iter()
                .find(|device| device.udid == device_id.native_identifier())
                .is_some_and(|device| device.transports.contains(&DeviceTransport::Usb))
    }

    async fn expects_transient_reconnect(&self, device_id: &DeviceId) -> bool {
        device_id.namespace() == self.namespace()
            && self.parts.presence.is_expecting_usb_reenumeration(device_id.native_identifier())
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        // The Runtime shut every Session down before this; finishing the signal ends the
        // forwarders of `catalog_changes()`.
        self.parts.presence.stop();
        self.session_changes.finish();
        Vec::new()
    }
}

#[async_trait]
impl DeviceShellFrameProvider for IosDeviceAdapter {
    /// The portrait DeviceKit shell of the iPhone's hardware model, without a Session. A model
    /// Xcode has no device type for answers `None`.
    async fn resolve_shell_frame(&self, device_id: &DeviceId) -> TrailResult<Option<PlatformDeviceFrame>> {
        let device = self.resolve_device(device_id).await?;
        match self.device_frames.frame(&device) {
            Some(frame) => frame.resolve_shell().await,
            None => Ok(None),
        }
    }
}

impl PhysicalDeviceDisconnectionExplaining for IosDeviceAdapter {
    fn disconnection_explanation(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        if device_id.namespace() != DeviceNamespace::IosDevice {
            return None;
        }
        IosNetworkLossExplanation::diagnostic(
            self.parts.presence.network_loss_reason(device_id.native_identifier()).as_deref(),
            self.parts.presence.local_network_access(),
        )
    }
}

impl PhysicalDeviceDeferredPresenceReporting for IosDeviceAdapter {
    fn deferred_network_device_ids(&self) -> HashSet<DeviceId> {
        self.parts
            .presence
            .deferred_network_udids()
            .into_iter()
            // A value that makes no device id names no device.
            .filter_map(|udid| DeviceId::new(DeviceNamespace::IosDevice, udid).ok())
            .collect()
    }
}
