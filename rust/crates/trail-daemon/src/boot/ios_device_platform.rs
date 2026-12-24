//! The physical iPhones and iPads in this process: how they are found, their adapter and their
//! tools.

use std::path::Path;
use std::sync::Arc;

use trail_base::SharedClock;
#[cfg(target_os = "macos")]
use trail_daemon_services::{FileDeviceOwnershipRegistry, SharedIosDeviceList};
use trail_device::{LocalNetworkIntent, WirelessOnPlugPolicy};
use trail_ios_device::{IosDeviceAdapter, IosDeviceAdapterParts};
use trail_ios_device_idevice::{IdeviceGenerationOpener, IdeviceLockdownReader, TrailIdeviceLibrary};
use trail_ios_device_link::{IosDevicePresenceMonitor, IosLibraryAbi, UsbMuxdClient};
use trail_ios_device_tools::IosDeviceToolsProvider;

use super::daemon_composition::recording_sounds;

pub(super) struct IosDevicePlatform {
    pub(super) adapter: Arc<IosDeviceAdapter>,
    pub(super) tools: Arc<IosDeviceToolsProvider>,
}

pub(super) struct IosDevicePlatformParts<'a> {
    pub(super) data_directory: &'a Path,
    pub(super) clock: SharedClock,
    pub(super) wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    pub(super) local_network: Arc<LocalNetworkIntent>,
    #[cfg(target_os = "macos")]
    pub(super) ownership: Arc<FileDeviceOwnershipRegistry>,
    #[cfg(target_os = "macos")]
    pub(super) shared_devices: Arc<SharedIosDeviceList>,
}

impl IosDevicePlatform {
    pub(super) fn new(parts: IosDevicePlatformParts<'_>) -> Self {
        let data_directory = parts.data_directory;
        // usbmuxd is the presence signal of the cable; iPhones on Wi-Fi come from Bonjour, the pair
        // record and a heartbeat, on a Mac.
        #[cfg(target_os = "macos")]
        let network = Some(super::ios_device_network::discovery(data_directory, parts.shared_devices, parts.ownership));
        #[cfg(not(target_os = "macos"))]
        let network = None;
        let presence = IosDevicePresenceMonitor::new(
            UsbMuxdClient::default(),
            IosDevicePresenceMonitor::DEFAULT_RECONNECT_DELAY,
            IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
            network,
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
        #[cfg(target_os = "macos")]
        {
            adapter.host_installer = Some(super::ios_device_network::installer());
        }
        adapter.sounds = recording_sounds();
        Self {
            adapter: IosDeviceAdapter::new(adapter),
            tools: Arc::new(IosDeviceToolsProvider::new(data_directory.join("ios-device-crashes"))),
        }
    }
}
