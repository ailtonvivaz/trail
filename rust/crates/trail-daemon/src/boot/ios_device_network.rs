//! Finding the physical iPhones on the network, and Xcode's installer on a Mac.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::Arc;

use futures_util::FutureExt;
use trail_base::{DeviceId, DeviceNamespace, EventStream};
use trail_daemon_services::{FileDeviceOwnershipRegistry, FileKnownDeviceStore, SharedIosDeviceList};
use trail_device::{DeviceOwnership, DeviceOwnershipRegistry, KnownDeviceStore};
use trail_ios_device_idevice::IdeviceDirectNetworkTransport;
use trail_ios_device_link::{
    IosHeartbeatReleaseHandler, IosNetworkDiscovery, IosNetworkDiscoveryDependencies, IosNetworkHeartbeatHold,
    IosNetworkHeartbeatLease, IosUdidList, UsbMuxdClient,
};
#[cfg(target_os = "macos")]
use trail_ios_toolchain::{SharedCommandExecutor, SubprocessCommandExecutor};
use trail_logging::{Area, LogValue, Logger};

#[cfg(target_os = "macos")]
use super::devicectl::{IosDevicectlDeviceSource, XcrunDevicectlInstaller, XcrunDevicectlLister};

static LOG: Logger = Logger::new(Area::Daemon, "ios-devices");

#[cfg(target_os = "macos")]
fn executor() -> SharedCommandExecutor {
    Arc::new(SubprocessCommandExecutor)
}

#[cfg(target_os = "macos")]
pub(super) fn installer() -> Arc<XcrunDevicectlInstaller> {
    Arc::new(XcrunDevicectlInstaller::new(executor()))
}

/// An advert has no UDID, so more candidates are what finds an iPhone in a fresh data folder: this
/// folder's known devices, the list every Trail on this computer shares and, only when an
/// advertisement matched nobody, the devices paired with this computer.
pub(super) fn discovery(
    data_directory: &Path,
    shared: Arc<SharedIosDeviceList>,
    ownership: Arc<FileDeviceOwnershipRegistry>,
) -> IosNetworkDiscovery {
    let known = Arc::new(FileKnownDeviceStore::new(data_directory));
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
    dependencies.paired_udids = paired_udids();
    dependencies.heartbeat_lease = Arc::new(FileIosNetworkHeartbeatLease(ownership));
    IosNetworkDiscovery::new(dependencies)
}

/// CoreDevice's paired devices.
#[cfg(target_os = "macos")]
fn paired_udids() -> IosUdidList {
    let devicectl = IosDevicectlDeviceSource::new(XcrunDevicectlLister::new(executor()));
    Arc::new(move || {
        let devicectl = devicectl.clone();
        async move { devicectl.paired_udids().await }.boxed()
    })
}

/// The devices usbmuxd keeps a pair record of.
#[cfg(not(target_os = "macos"))]
fn paired_udids() -> IosUdidList {
    Arc::new(|| async { UsbMuxdClient::default().paired_udids() }.boxed())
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
