//! The physical iPhones and iPads in this process: how they are found, their adapter and their
//! tools.

use std::path::Path;
use std::sync::Arc;

use trail_base::SharedClock;
use trail_daemon_services::{FileDeviceOwnershipRegistry, SharedIosDeviceList};
use trail_device::{LocalNetworkIntent, WirelessOnPlugPolicy};
use trail_ios_device::{IosDeviceAdapter, IosDeviceAdapterParts};
use trail_ios_device_idevice::{IdeviceGenerationOpener, IdeviceLockdownReader, TrailIdeviceLibrary};
use trail_ios_device_link::{IosDevicePresenceMonitor, IosLibraryAbi, UsbMuxdClient};
use trail_ios_device_tools::IosDeviceToolsProvider;

use super::daemon_composition::recording_sounds;
use crate::transport::{MobileDeviceEvidence, MobileDeviceLookup};

pub(super) struct IosDevicePlatform {
    pub(super) adapter: Arc<IosDeviceAdapter>,
    #[cfg(target_os = "macos")]
    pub(super) sound: Arc<super::ios_device_sound::IosDeviceSound>,
    pub(super) tools: Arc<IosDeviceToolsProvider>,
    pub(super) mobile_device: MobileDeviceLookup,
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
        // usbmuxd is the presence signal of the cable; iPhones on Wi-Fi come from Bonjour, the pair
        // record and a heartbeat.
        let network = super::ios_device_network::discovery(data_directory, parts.shared_devices, parts.ownership);
        let presence = IosDevicePresenceMonitor::new(
            UsbMuxdClient::default(),
            IosDevicePresenceMonitor::DEFAULT_RECONNECT_DELAY,
            IosDevicePresenceMonitor::DEFAULT_USB_REENUMERATION_GRACE,
            Some(network),
            parts.local_network,
        );
        let lockdown = Arc::new(IdeviceLockdownReader);
        let mut adapter = IosDeviceAdapterParts::new(lockdown.clone(), Arc::new(IdeviceGenerationOpener));
        adapter.restarter = Some(lockdown.clone());
        adapter.wireless = Some(lockdown.clone());
        adapter.ddi_status = Some(lockdown.clone());
        adapter.wireless_state = Some(lockdown);
        #[cfg(windows)]
        {
            adapter.windows_usb_support = Some(Arc::new(trail_ios_device_link::IosWindowsUsbSupport::read));
        }
        adapter.library_abi = Some(Arc::new(|| IosLibraryAbi {
            linked: TrailIdeviceLibrary::linked_abi_version(),
            expected: TrailIdeviceLibrary::EXPECTED_ABI_VERSION,
        }));
        adapter.wireless_on_plug = parts.wireless_on_plug;
        let presence = Arc::new(presence);
        adapter.presence = presence.clone();
        adapter.clock = parts.clock;
        adapter.media_marker_directory = Some(data_directory.join("ios-device-media"));
        #[cfg(target_os = "macos")]
        {
            let host = super::ios_device_network::installer();
            adapter.preparation = Some(host.clone());
            adapter.host_installer = Some(host);
        }
        #[cfg(target_os = "macos")]
        let sound = {
            let sound = Arc::new(super::ios_device_sound::IosDeviceSound::new(
                adapter.clock.clone(),
                Box::new(super::ios_platform::mac_sound_player),
            ));
            let output = sound.clone();
            adapter.cmio_monitor = Some(Arc::new(move |device| output.monitor(device)));
            sound
        };
        adapter.sounds = recording_sounds();
        Self {
            #[cfg(target_os = "macos")]
            sound,
            adapter: IosDeviceAdapter::new(adapter),
            mobile_device: Arc::new(move |udid| {
                let presence = presence.clone();
                Box::pin(async move {
                    if let Some(reply) = presence.mobile_usb_identity(&udid).await {
                        return Some(MobileDeviceEvidence::Usb(reply));
                    }
                    presence.advertised_address(&udid).await.map(MobileDeviceEvidence::Bonjour)
                })
            }),
            tools: Arc::new(
                IosDeviceToolsProvider::new(data_directory.join("ios-device-crashes"))
                    .with_http_cleanup(data_directory.join("ios-http-cleanup")),
            ),
        }
    }
}
