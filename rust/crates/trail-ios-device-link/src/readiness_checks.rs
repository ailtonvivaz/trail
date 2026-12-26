//! The Doctor's checks of the physical iPhone: pure over injected readers, read-only (never writes
//! to a device, so any device may be checked whoever owns it) and never opens a Session.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use futures_util::future::{BoxFuture, join_all};
use trail_base::{DeviceId, DeviceNamespace, TrailResult};
use trail_device::{
    DeviceTransport, DiagnosticField, PhysicalDeviceDiagnostic, PhysicalDeviceReadiness, ReadinessCheck,
    ReadinessCheckStatus, SafeDiagnostic,
};
use trail_logging::{Area, LogValue, Logger};

use crate::descriptor_mapper::{IosDeviceDescriptorMapper, major_version};
use crate::device_registry::IosPresentDevice;
use crate::lockdown::{
    IosDdiStatus, IosDdiStatusReading, IosLockdownFailure, IosLockdownReading, IosLockdownValues, IosWirelessState,
    IosWirelessStateReading,
};
use crate::network_discovery::IosLocalNetworkAccess;
use crate::network_loss_explanation::IosNetworkLossExplanation;

static LOG: Logger = Logger::new(Area::Ios, "device.doctor");

const USB_SERVICE_MISSING: &str = "Apple's USB service is not installed; without it this computer sees no iPhone. Install Apple Devices from the Microsoft Store, or iTunes with its Apple Mobile Device Support, which a silent install leaves out.";
const USB_SERVICE_STOPPED: &str = "Apple Mobile Device Service is stopped; without it this computer sees no iPhone. Start it in the Services app, or restart the computer.";
const USB_SERVICE_SILENT: &str = "Apple Mobile Device Service is running but did not answer; without it this computer sees no iPhone. Restart it in the Services app, then unplug the iPhone and plug it in again.";
const USB_DRIVER_MISSING: &str = "An iPhone or iPad is plugged in, but Windows is not using Apple's driver for it, so Trail cannot see it. Install Apple Devices from the Microsoft Store, or iTunes, then unplug it and plug it in again.";
const DEVICE_UNTRUSTED: &str =
    "The device does not trust this computer yet. Unlock it, plug it in with a cable and tap Trust.";

/// Which ABI of the device library is linked and which one this build was written for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosLibraryAbi {
    pub linked: u32,
    pub expected: u32,
}

pub type IosUsbMuxdProbe = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<usize>> + Send + Sync>;
/// Apple's USB service on Windows, where a person installs it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosUsbService {
    Missing,
    Stopped,
    Running,
}

/// What Windows needs from Apple before `usbmuxd` answers and lists an iPhone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct IosWindowsUsbSupport {
    /// `None` when Windows did not say.
    pub service: Option<IosUsbService>,
    /// An iPhone or iPad is plugged in and Windows did not give it Apple's driver.
    pub device_without_driver: bool,
}

pub type IosWindowsUsbSupportReader = Arc<dyn Fn() -> IosWindowsUsbSupport + Send + Sync>;
pub type IosLibraryAbiReader = Arc<dyn Fn() -> IosLibraryAbi + Send + Sync>;
pub type IosLocalNetworkAccessReader = Arc<dyn Fn() -> Option<IosLocalNetworkAccess> + Send + Sync>;

/// What was read for one device. An optional reading that is `None` with its `has_…_reader` set
/// means the read was not made; a timeout is a failure of the reading.
#[derive(Debug, Clone)]
pub struct IosDeviceReadings {
    pub lockdown: Result<IosLockdownValues, IosLockdownFailure>,
    pub ddi: Option<Result<IosDdiStatus, IosLockdownFailure>>,
    pub has_ddi_reader: bool,
    pub wireless: Option<Result<IosWirelessState, IosLockdownFailure>>,
    pub has_wireless_reader: bool,
}

pub struct IosDeviceReadinessChecks {
    /// Asks usbmuxd for its device list (the presence monitor's client); fails when it does not
    /// answer.
    usbmuxd_probe: IosUsbMuxdProbe,
    /// `None` where the system or a package brings `usbmuxd`: only Windows has parts to tell apart.
    windows_usb_support: Option<IosWindowsUsbSupportReader>,
    /// `None` leaves the `idevice_library` check out (no device library in this build).
    library_abi: Option<IosLibraryAbiReader>,
    lockdown: Arc<dyn IosLockdownReading>,
    /// `None` makes the `developer_disk_image` check `Unknown`.
    ddi_status: Option<Arc<dyn IosDdiStatusReading>>,
    /// A dedicated Wi-Fi switch reader; `None` reads the switch from the lockdown values (one
    /// session).
    wireless_state: Option<Arc<dyn IosWirelessStateReading>>,
    /// What the direct Wi-Fi discovery knows about the Local Network permission; `None` (no direct
    /// path) leaves the `local_network` check out.
    local_network_access: Option<IosLocalNetworkAccessReader>,
    timeout: Duration,
}

impl IosDeviceReadinessChecks {
    pub const USBMUXD_CODE: &'static str = "usbmuxd";
    #[cfg(target_os = "macos")]
    const USBMUXD_UNAVAILABLE: &'static str = "usbmuxd did not answer; without it the Mac sees no iPhone.";
    #[cfg(windows)]
    const USBMUXD_UNAVAILABLE: &'static str =
        "Apple's USB service did not answer; without it this computer sees no iPhone.";
    #[cfg(not(any(target_os = "macos", windows)))]
    const USBMUXD_UNAVAILABLE: &'static str =
        "usbmuxd did not answer; without it this computer sees no iPhone. Install the usbmuxd package.";
    #[cfg(target_os = "macos")]
    const DISK_IMAGE_MISSING: &'static str = "The developer disk image is not mounted. Open Xcode with the iPhone connected so it mounts it; Trail does not mount it.";
    #[cfg(not(target_os = "macos"))]
    const DISK_IMAGE_MISSING: &'static str = "The developer disk image is not mounted, and Trail does not mount it. Xcode on a Mac does, and it stays until the iPhone restarts.";
    pub const USB_DRIVER_CODE: &'static str = "usb_driver";
    pub const LIBRARY_CODE: &'static str = "idevice_library";
    pub const PAIRING_CODE: &'static str = "pairing";
    pub const OS_VERSION_CODE: &'static str = "os_version";
    pub const DEVELOPER_MODE_CODE: &'static str = "developer_mode";
    pub const DEVELOPER_DISK_IMAGE_CODE: &'static str = "developer_disk_image";
    pub const LOCK_CODE: &'static str = "lock";
    pub const WIFI_CONNECTIONS_CODE: &'static str = "wifi_connections";
    pub const TRANSPORT_CODE: &'static str = "transport";
    pub const LOCAL_NETWORK_CODE: &'static str = "local_network";

    /// Each read has this long per device; devices run in parallel, so the whole probe stays near it.
    pub const READ_TIMEOUT: Duration = Duration::from_secs(3);

    pub fn new(usbmuxd_probe: IosUsbMuxdProbe, lockdown: Arc<dyn IosLockdownReading>) -> Self {
        Self {
            usbmuxd_probe,
            windows_usb_support: None,
            library_abi: None,
            lockdown,
            ddi_status: None,
            wireless_state: None,
            local_network_access: None,
            timeout: Self::READ_TIMEOUT,
        }
    }

    #[must_use]
    pub fn windows_usb_support(mut self, reader: IosWindowsUsbSupportReader) -> Self {
        self.windows_usb_support = Some(reader);
        self
    }

    #[must_use]
    pub fn library_abi(mut self, reader: IosLibraryAbiReader) -> Self {
        self.library_abi = Some(reader);
        self
    }

    #[must_use]
    pub fn ddi_status(mut self, reader: Arc<dyn IosDdiStatusReading>) -> Self {
        self.ddi_status = Some(reader);
        self
    }

    #[must_use]
    pub fn wireless_state(mut self, reader: Arc<dyn IosWirelessStateReading>) -> Self {
        self.wireless_state = Some(reader);
        self
    }

    #[must_use]
    pub fn local_network_access(mut self, reader: IosLocalNetworkAccessReader) -> Self {
        self.local_network_access = Some(reader);
        self
    }

    #[must_use]
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    // Host

    /// `usbmuxd`, `usb_driver` (only when a device lacks it), `idevice_library`, then `local_network` (the iPhone's Wi-Fi path).
    pub async fn host_checks(&self) -> TrailResult<Vec<ReadinessCheck>> {
        let support = match &self.windows_usb_support {
            Some(read) => {
                let read = read.clone();
                timed(self.timeout, async move { read() }).await
            }
            None => None,
        };
        let usbmuxd = self.usbmuxd_check(support.and_then(|support| support.service)).await?;
        let service_missing = usbmuxd.status == ReadinessCheckStatus::Blocked
            && support.is_some_and(|support| support.service == Some(IosUsbService::Missing));
        let mut checks = vec![usbmuxd];
        // What installs the service brings the driver too: one thing to do, said once.
        if support.is_some_and(|support| support.device_without_driver) && !service_missing {
            checks.push(ReadinessCheck::new(
                Self::USB_DRIVER_CODE,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new("apple_usb_driver_missing", USB_DRIVER_MISSING, Vec::new())),
            )?);
        }
        if let Some(library_abi) = &self.library_abi {
            checks.push(Self::library_check(library_abi())?);
        }
        if let Some(access) = self.local_network_access.as_ref().and_then(|read| read())
            && let Some(check) = IosNetworkLossExplanation::local_network_check(Some(access))?
        {
            checks.push(check);
        }
        Ok(checks)
    }

    async fn usbmuxd_check(&self, service: Option<IosUsbService>) -> TrailResult<ReadinessCheck> {
        let cause = match timed(self.timeout, (self.usbmuxd_probe)()).await {
            Some(Ok(_)) => return ReadinessCheck::passed(Self::USBMUXD_CODE, None),
            Some(Err(error)) => error.message,
            None => "timed out".to_owned(),
        };
        LOG.debug("usbmuxd did not answer the Doctor", &[("error", LogValue::private(cause))]);
        ReadinessCheck::new(Self::USBMUXD_CODE, ReadinessCheckStatus::Blocked, Some(Self::usbmuxd_diagnostic(service)))
    }

    fn usbmuxd_diagnostic(service: Option<IosUsbService>) -> SafeDiagnostic {
        let (code, message) = match service {
            Some(IosUsbService::Missing) => ("apple_usb_service_missing", USB_SERVICE_MISSING),
            Some(IosUsbService::Stopped) => ("apple_usb_service_stopped", USB_SERVICE_STOPPED),
            Some(IosUsbService::Running) => ("usbmuxd_unavailable", USB_SERVICE_SILENT),
            None => ("usbmuxd_unavailable", Self::USBMUXD_UNAVAILABLE),
        };
        SafeDiagnostic::new(code, message, Vec::new())
    }

    pub fn library_check(abi: IosLibraryAbi) -> TrailResult<ReadinessCheck> {
        if abi.linked == abi.expected {
            return ReadinessCheck::passed(Self::LIBRARY_CODE, None);
        }
        ReadinessCheck::new(
            Self::LIBRARY_CODE,
            ReadinessCheckStatus::Blocked,
            Some(SafeDiagnostic::new(
                "idevice_library_abi_mismatch",
                "The physical device library does not match this Trail build; rebuild it.",
                vec![
                    DiagnosticField::new("linkedABI", abi.linked.to_string()),
                    DiagnosticField::new("expectedABI", abi.expected.to_string()),
                ],
            )),
        )
    }

    // Devices

    /// One entry per present device, in the given order, devices read in parallel.
    pub async fn run(&self, devices: &[IosPresentDevice]) -> TrailResult<Vec<PhysicalDeviceReadiness>> {
        let results = join_all(devices.iter().map(|device| async move {
            match self.readiness(device).await {
                Ok(readiness) => Some(readiness),
                Err(error) => {
                    LOG.debug(
                        "device checks could not be built",
                        &[("device", LogValue::id(&device.udid)), ("error", LogValue::error(&error))],
                    );
                    None
                }
            }
        }))
        .await;
        Ok(results.into_iter().flatten().collect())
    }

    async fn readiness(&self, device: &IosPresentDevice) -> TrailResult<PhysicalDeviceReadiness> {
        let transport = device.active_transport();
        let lockdown_read = {
            let (reader, udid) = (self.lockdown.clone(), device.udid.clone());
            self.read(device, async move { reader.read_values(&udid, transport).await })
        };
        let (lockdown, ddi) = futures_util::future::join(lockdown_read, self.read_ddi(device, transport)).await;
        // The lockdown values already carry the Wi-Fi switch: one lockdown session per device, not
        // two racing for the same budget. A dedicated reader still wins when given.
        let wireless = match &self.wireless_state {
            Some(reader) => {
                let (reader, udid) = (reader.clone(), device.udid.clone());
                Some(self.read(device, async move { reader.read_wireless_state(&udid, transport).await }).await)
            }
            None => Some(
                lockdown
                    .clone()
                    .map(|values| IosWirelessState { connections_enabled: values.wifi_connections_enabled }),
            ),
        };
        let readings = IosDeviceReadings {
            lockdown,
            ddi,
            has_ddi_reader: self.ddi_status.is_some(),
            wireless,
            has_wireless_reader: true,
        };
        let name = readings
            .lockdown
            .as_ref()
            .ok()
            .and_then(|values| values.device_name.clone())
            .filter(|name| !name.is_empty())
            .unwrap_or_else(|| device.udid.clone());
        Ok(PhysicalDeviceReadiness::new(
            DeviceId::new(DeviceNamespace::IosDevice, device.udid.clone())?,
            name,
            Self::checks(device, &readings)?,
        ))
    }

    async fn read_ddi(
        &self,
        device: &IosPresentDevice,
        transport: DeviceTransport,
    ) -> Option<Result<IosDdiStatus, IosLockdownFailure>> {
        let (reader, udid) = (self.ddi_status.clone()?, device.udid.clone());
        Some(self.read(device, async move { reader.read_status(&udid, transport).await }).await)
    }

    async fn read<T: Send + 'static>(
        &self,
        device: &IosPresentDevice,
        operation: impl Future<Output = Result<T, IosLockdownFailure>> + Send + 'static,
    ) -> Result<T, IosLockdownFailure> {
        let result = timed(self.timeout, operation)
            .await
            .unwrap_or_else(|| Err(IosLockdownFailure::Other("timed out".to_owned())));
        if let Err(error) = &result {
            LOG.debug(
                "device read failed for the Doctor",
                &[("device", LogValue::id(&device.udid)), ("error", LogValue::error(error))],
            );
        }
        result
    }

    /// Pure: the checks of one device from what was read.
    pub fn checks(device: &IosPresentDevice, readings: &IosDeviceReadings) -> TrailResult<Vec<ReadinessCheck>> {
        let mut checks = Vec::new();
        match &readings.lockdown {
            Ok(values) => {
                checks.push(ReadinessCheck::passed(Self::PAIRING_CODE, None)?);
                checks.push(Self::os_version_check(values.product_version.as_deref())?);
                let developer_mode = Self::developer_mode_check(
                    values.developer_mode_enabled,
                    match &readings.ddi {
                        Some(Ok(status)) => status.developer_mode_enabled,
                        _ => None,
                    },
                )?;
                let blocked = developer_mode.status == ReadinessCheckStatus::Blocked;
                checks.push(developer_mode);
                if blocked {
                    // Developer Mode off keeps the developer disk image from mounting: the one cause
                    // to fix is the setting, so the image line must not send the person to Xcode.
                    checks.push(unknown(
                        Self::DEVELOPER_DISK_IMAGE_CODE,
                        "developer_mode_disabled",
                        "The developer disk image mounts only after Developer Mode is turned on.",
                    )?);
                } else if readings.has_ddi_reader {
                    checks.push(Self::ddi_check(readings.ddi.as_ref())?);
                } else {
                    checks.push(unknown(
                        Self::DEVELOPER_DISK_IMAGE_CODE,
                        "ddi_reader_unavailable",
                        "The developer disk image status cannot be read in this build.",
                    )?);
                }
                // A trusted device answers lockdown while its screen is locked, so an answer says
                // nothing about the lock: no `lock` line unless lockdown refused for it (below).
            }
            Err(IosLockdownFailure::Untrusted(_)) => checks.push(ReadinessCheck::new(
                Self::PAIRING_CODE,
                ReadinessCheckStatus::Blocked,
                Some(PhysicalDeviceDiagnostic::DeviceUntrusted.diagnostic_with_message(DEVICE_UNTRUSTED, Vec::new())),
            )?),
            Err(IosLockdownFailure::Locked(_)) => {
                checks.push(unknown(
                    Self::PAIRING_CODE,
                    "device_locked",
                    "Pairing cannot be read while the device is locked.",
                )?);
                checks.push(ReadinessCheck::new(
                    Self::LOCK_CODE,
                    ReadinessCheckStatus::Attention,
                    Some(PhysicalDeviceDiagnostic::RequiresUnlock.diagnostic_with_fields(vec![DiagnosticField::new(
                        "hint",
                        "Unlock the iPhone; Trail never unlocks it.",
                    )])),
                )?);
            }
            Err(IosLockdownFailure::NotFound(_) | IosLockdownFailure::Other(_)) => checks.push(unknown(
                Self::PAIRING_CODE,
                "lockdown_unreadable",
                "The device did not answer the check in time.",
            )?),
        }
        if readings.has_wireless_reader {
            checks.push(Self::wifi_connections_check(readings.wireless.as_ref())?);
        }
        checks.push(Self::transport_check(&device.transports)?);
        Ok(checks)
    }

    pub fn os_version_check(product_version: Option<&str>) -> TrailResult<ReadinessCheck> {
        let Some((version, major)) =
            product_version.and_then(|version| major_version(version).map(|major| (version, major)))
        else {
            return unknown(Self::OS_VERSION_CODE, "os_version_unreadable", "The iOS version was not reported.");
        };
        let fields = vec![
            DiagnosticField::new("productVersion", version),
            DiagnosticField::new("minimumMajorVersion", IosDeviceDescriptorMapper::MINIMUM_MAJOR_VERSION.to_string()),
        ];
        if major >= IosDeviceDescriptorMapper::MINIMUM_MAJOR_VERSION {
            return ReadinessCheck::passed(
                Self::OS_VERSION_CODE,
                Some(SafeDiagnostic::new("os_version_supported", "The iOS version is supported.", fields)),
            );
        }
        ReadinessCheck::new(
            Self::OS_VERSION_CODE,
            ReadinessCheckStatus::Blocked,
            Some(PhysicalDeviceDiagnostic::OsVersionUnsupported.diagnostic_with_fields(fields)),
        )
    }

    pub fn developer_mode_check(lockdown_value: Option<bool>, ddi_value: Option<bool>) -> TrailResult<ReadinessCheck> {
        match lockdown_value.or(ddi_value) {
            Some(true) => ReadinessCheck::passed(Self::DEVELOPER_MODE_CODE, None),
            Some(false) => ReadinessCheck::new(
                Self::DEVELOPER_MODE_CODE,
                ReadinessCheckStatus::Blocked,
                Some(IosDeviceDescriptorMapper::developer_mode_disabled_diagnostic()),
            ),
            None => unknown(
                Self::DEVELOPER_MODE_CODE,
                "developer_mode_unreadable",
                "The device did not report Developer Mode.",
            ),
        }
    }

    pub fn ddi_check(reading: Option<&Result<IosDdiStatus, IosLockdownFailure>>) -> TrailResult<ReadinessCheck> {
        match reading {
            Some(Ok(status)) if status.mounted => ReadinessCheck::passed(Self::DEVELOPER_DISK_IMAGE_CODE, None),
            Some(Ok(_)) => ReadinessCheck::new(
                Self::DEVELOPER_DISK_IMAGE_CODE,
                ReadinessCheckStatus::Blocked,
                Some(SafeDiagnostic::new(
                    PhysicalDeviceDiagnostic::DeveloperDiskImageMissing.as_str(),
                    Self::DISK_IMAGE_MISSING,
                    Vec::new(),
                )),
            ),
            _ => unknown(
                Self::DEVELOPER_DISK_IMAGE_CODE,
                "ddi_status_unreadable",
                "The developer disk image status could not be read.",
            ),
        }
    }

    pub fn wifi_connections_check(
        reading: Option<&Result<IosWirelessState, IosLockdownFailure>>,
    ) -> TrailResult<ReadinessCheck> {
        let code = Self::WIFI_CONNECTIONS_CODE;
        let Some(Ok(state)) = reading else {
            return unknown(code, "wifi_state_unreadable", "The Wi-Fi switch could not be read.");
        };
        match state.connections_enabled {
            Some(true) => ReadinessCheck::passed(code, None),
            Some(false) => ReadinessCheck::new(
                code,
                ReadinessCheckStatus::Attention,
                Some(SafeDiagnostic::new(
                    "wifi_connections_off",
                    // Trail turns it on itself when asked: no trip to Finder.
                    "The iPhone is reachable by cable only. To use it without the cable, turn its Wi-Fi connection on: `trail devices wifi <device>`, or Turn On in Trail Desktop.",
                    Vec::new(),
                )),
            ),
            None => unknown(code, "wifi_state_unreadable", "The device did not report its Wi-Fi switch."),
        }
    }

    pub fn transport_check(transports: &[DeviceTransport]) -> TrailResult<ReadinessCheck> {
        let fields = vec![
            DiagnosticField::new("usb", transports.contains(&DeviceTransport::Usb).to_string()),
            DiagnosticField::new("network", transports.contains(&DeviceTransport::Network).to_string()),
        ];
        if transports.is_empty() {
            return ReadinessCheck::new(
                Self::TRANSPORT_CODE,
                ReadinessCheckStatus::Blocked,
                Some(PhysicalDeviceDiagnostic::DeviceDisconnected.diagnostic_with_fields(fields)),
            );
        }
        ReadinessCheck::passed(
            Self::TRANSPORT_CODE,
            Some(SafeDiagnostic::new("transport_available", "The device is reachable.", fields)),
        )
    }
}

fn unknown(code: &str, reason: &str, message: &str) -> TrailResult<ReadinessCheck> {
    ReadinessCheck::new(code, ReadinessCheckStatus::Unknown, Some(SafeDiagnostic::new(reason, message, Vec::new())))
}

/// Runs `operation` in a task of its own and gives up after `timeout` (`None`): the blocking library
/// calls underneath do not honour cancellation, so waiting on them would wait them out.
async fn timed<T: Send + 'static>(timeout: Duration, operation: impl Future<Output = T> + Send + 'static) -> Option<T> {
    let mut work = tokio::spawn(operation);
    match tokio::time::timeout(timeout, &mut work).await {
        Ok(Ok(value)) => Some(value),
        Ok(Err(error)) => {
            LOG.debug("device read ended early", &[("error", LogValue::error(&error))]);
            None
        }
        Err(_) => {
            work.abort();
            None
        }
    }
}
