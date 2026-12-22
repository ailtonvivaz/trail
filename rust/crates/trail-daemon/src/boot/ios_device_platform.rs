//! The physical iPhones and iPads in this process: how they are found, their adapter and their
//! tools.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::Arc;

use futures_util::FutureExt;
use trail_base::{DeviceId, DeviceNamespace, EventStream, SharedClock};
use trail_daemon_services::{FileDeviceOwnershipRegistry, FileKnownDeviceStore, SharedIosDeviceList};
use trail_device::{
    DeviceOwnership, DeviceOwnershipRegistry, KnownDeviceStore, LocalNetworkIntent, WirelessOnPlugPolicy,
};
use trail_ios_device::{IosDeviceAdapter, IosDeviceAdapterParts};
use trail_ios_device_idevice::{
    IdeviceDirectNetworkTransport, IdeviceGenerationOpener, IdeviceLockdownReader, TrailIdeviceLibrary,
};
use trail_ios_device_link::{
    IosDevicePresenceMonitor, IosHeartbeatReleaseHandler, IosLibraryAbi, IosNetworkDiscovery,
    IosNetworkDiscoveryDependencies, IosNetworkHeartbeatHold, IosNetworkHeartbeatLease, UsbMuxdClient,
};
use trail_ios_device_tools::IosDeviceToolsProvider;
use trail_ios_toolchain::{SharedCommandExecutor, SubprocessCommandExecutor};
use trail_logging::{Area, LogValue, Logger};

use super::daemon_composition::recording_sounds;
use super::devicectl::{IosDevicectlDeviceSource, XcrunDevicectlInstaller, XcrunDevicectlLister};

static LOG: Logger = Logger::new(Area::Daemon, "ios-devices");

pub(super) struct IosDevicePlatform {
    pub(super) adapter: Arc<IosDeviceAdapter>,
    pub(super) tools: Arc<IosDeviceToolsProvider>,
}

pub(super) struct IosDevicePlatformParts<'a> {
    pub(super) data_directory: &'a Path,
    pub(super) clock: SharedClock,
    pub(super) wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    pub(super) local_network: Arc<LocalNetworkIntent>,
    pub(super) ownership: Arc<FileDeviceOwnershipRegistry>,
    pub(super) shared_devices: Arc<SharedIosDeviceList>,
}

impl IosDevicePlatform {
    pub(super) fn new(parts: IosDevicePlatformParts<'_>) -> Self {
        let data_directory = parts.data_directory;
        let executor: SharedCommandExecutor = Arc::new(SubprocessCommandExecutor);
        // usbmuxd is the presence signal of the cable; iPhones on Wi-Fi come from Bonjour, the pair
        // record and a heartbeat.
        let presence = IosDevicePresenceMonitor::new(
            UsbMuxdClient::default(),
            IosDevicePresenceMonitor::DEFAULT_RECONNECT_DELAY,
            IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
            Some(IosNetworkDiscovery::new(discovery(
                data_directory,
                executor.clone(),
                parts.shared_devices,
                parts.ownership,
            ))),
            parts.local_network,
        );
        let lockdown = Arc::new(IdeviceLockdownReader);
        let mut adapter = IosDeviceAdapterParts::new(lockdown.clone(), Arc::new(IdeviceGenerationOpener));
        adapter.wireless = Some(lockdown.clone());
        adapter.ddi_status = Some(lockdown.clone());
        adapter.wireless_state = Some(lockdown);
        adapter.library_abi = Some(Arc::new(|| IosLibraryAbi {
            linked: TrailIdeviceLibrary::linked_abi_version(),
            expected: TrailIdeviceLibrary::EXPECTED_ABI_VERSION,
        }));
        adapter.wireless_on_plug = parts.wireless_on_plug;
        adapter.presence = Arc::new(presence);
        adapter.clock = parts.clock;
        adapter.media_marker_directory = Some(data_directory.join("ios-device-media"));
        adapter.host_installer = Some(Arc::new(XcrunDevicectlInstaller::new(executor)));
        adapter.sounds = recording_sounds();
        Self {
            adapter: IosDeviceAdapter::new(adapter),
            tools: Arc::new(IosDeviceToolsProvider::new(data_directory.join("ios-device-crashes"))),
        }
    }
}

/// An advert has no UDID, so more candidates are what finds an iPhone in a fresh data folder: this
/// folder's known devices, the list every Trail on the Mac shares and, only when an advertisement
/// matched nobody, CoreDevice's paired devices.
fn discovery(
    data_directory: &Path,
    executor: SharedCommandExecutor,
    shared: Arc<SharedIosDeviceList>,
    ownership: Arc<FileDeviceOwnershipRegistry>,
) -> IosNetworkDiscoveryDependencies {
    let known = Arc::new(FileKnownDeviceStore::new(data_directory));
    let devicectl = IosDevicectlDeviceSource::new(XcrunDevicectlLister::new(executor));
    let mut dependencies = IosNetworkDiscoveryDependencies::new(
        Arc::new(IdeviceDirectNetworkTransport),
        Arc::new(UsbMuxdClient::default()),
    );
    dependencies.known_udids = Arc::new(move || {
        let (known, shared) = (known.clone(), shared.clone());
        async move {
            let mut udids: BTreeSet<String> = known
                .load()
                .await
                .into_iter()
                .filter(|device| device.device_id.namespace() == DeviceNamespace::IosDevice)
                .map(|device| device.device_id.native_identifier().to_owned())
                .collect();
            udids.extend(shared.udids().await);
            udids.into_iter().collect()
        }
        .boxed()
    });
    dependencies.paired_udids = Arc::new(move || {
        let devicectl = devicectl.clone();
        async move { devicectl.paired_udids().await }.boxed()
    });
    dependencies.heartbeat_lease = Arc::new(FileIosNetworkHeartbeatLease(ownership));
    dependencies
}

/// The heartbeat lock of the ownership files, as the network discovery asks for it.
struct FileIosNetworkHeartbeatLease(Arc<FileDeviceOwnershipRegistry>);

impl IosNetworkHeartbeatLease for FileIosNetworkHeartbeatLease {
    fn acquire(&self, udid: &str) -> Option<Arc<dyn IosNetworkHeartbeatHold>> {
        let device_id = DeviceId::new(DeviceNamespace::IosDevice, udid)
            .inspect_err(|error| LOG.debug("Heartbeat refused for a UDID", &[("reason", LogValue::error(error))]))
            .ok()?;
        let ownership = self.0.acquire_heartbeat(&device_id)?;
        Some(Arc::new(HeartbeatHold(ownership)))
    }

    fn changes(&self) -> EventStream<()> {
        self.0.holder_changes()
    }

    fn watch_release_requests(&self, release: IosHeartbeatReleaseHandler) {
        self.0.watch_heartbeat_release_requests(Arc::new(move |device_id: DeviceId| {
            let release = release.clone();
            Box::pin(async move {
                if device_id.namespace() == DeviceNamespace::IosDevice {
                    release(device_id.native_identifier().to_owned()).await;
                }
            })
        }));
    }
}

struct HeartbeatHold(Box<dyn DeviceOwnership>);

impl IosNetworkHeartbeatHold for HeartbeatHold {
    fn release(&self) {
        self.0.release();
    }
}
