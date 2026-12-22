//! UDIDs of the iPhones and iPads this Mac is paired with, from CoreDevice.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use serde::Deserialize;
use trail_base::TrailResult;
use trail_ios_toolchain::SharedCommandExecutor;
use trail_logging::{Area, LogValue, Logger};

use super::XcrunDevicectl;

static LOG: Logger = Logger::new(Area::Daemon, "devicectl-devices");

/// Runs `devicectl list devices` and hands back its JSON, or `None` when `devicectl` is not there.
#[async_trait]
pub(super) trait DevicectlDeviceListing: Send + Sync {
    async fn list_devices_json(&self) -> TrailResult<Option<Vec<u8>>>;
}

pub(super) type DevicectlClock = Box<dyn Fn() -> Instant + Send + Sync>;

/// A Bonjour advert carries no UDID, so discovery needs candidates, and CoreDevice knows every
/// paired device of the user even in a fresh data folder.
///
/// The call costs about a second, so it is throttled to one per `minimum_interval` whatever the
/// outcome, and the last answer is served in between. A failure is logged at debug and becomes the
/// cached (empty) answer, never an error for discovery.
pub(in crate::boot) struct IosDevicectlDeviceSource {
    lister: Box<dyn DevicectlDeviceListing>,
    minimum_interval: Duration,
    now: DevicectlClock,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    last_attempt: Option<Instant>,
    cached: Vec<String>,
}

impl IosDevicectlDeviceSource {
    pub(super) const DEFAULT_MINIMUM_INTERVAL: Duration = Duration::from_secs(60);

    pub(in crate::boot) fn new(lister: XcrunDevicectlLister) -> Arc<Self> {
        Arc::new(Self::with(Box::new(lister), Self::DEFAULT_MINIMUM_INTERVAL, Box::new(Instant::now)))
    }

    pub(super) fn with(
        lister: Box<dyn DevicectlDeviceListing>,
        minimum_interval: Duration,
        now: DevicectlClock,
    ) -> Self {
        Self { lister, minimum_interval, now, state: Mutex::default() }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        // Both fields are replaced whole, never left half written.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(in crate::boot) async fn paired_udids(&self) -> Vec<String> {
        {
            let mut state = self.state();
            let current = (self.now)();
            if state.last_attempt.is_some_and(|last| current.duration_since(last) < self.minimum_interval) {
                return state.cached.clone();
            }
            // Stamped before the listing: a second caller while this one runs gets the cache, not a
            // second process.
            state.last_attempt = Some(current);
        }
        let udids = self.list().await;
        self.state().cached.clone_from(&udids);
        udids
    }

    async fn list(&self) -> Vec<String> {
        let json = match self.lister.list_devices_json().await {
            Ok(Some(json)) => json,
            Ok(None) => {
                LOG.debug("devicectl gave no device list; no CoreDevice candidates", &[]);
                return Vec::new();
            }
            Err(error) => {
                LOG.debug(
                    "devicectl device list failed; no CoreDevice candidates",
                    &[("reason", LogValue::error(&error))],
                );
                return Vec::new();
            }
        };
        match Self::paired_ios_udids(&json) {
            Ok(udids) => {
                LOG.debug("devicectl listed paired iOS devices", &[("count", LogValue::public(udids.len()))]);
                udids
            }
            Err(error) => {
                LOG.debug(
                    "devicectl device list failed; no CoreDevice candidates",
                    &[("reason", LogValue::error(&error))],
                );
                Vec::new()
            }
        }
    }

    /// `result.devices[]`: the UDID of the entries whose platform is `iOS` (iPadOS reports `iOS`)
    /// and whose pairing state is `paired`. The `properties` object is the current spelling; it is
    /// read first and the deprecated keys are the fallback.
    pub(super) fn paired_ios_udids(json: &[u8]) -> serde_json::Result<Vec<String>> {
        let document: Document = serde_json::from_slice(json)?;
        let mut seen = HashSet::new();
        let mut result = Vec::new();
        for device in document.result.devices {
            let (hardware, connection) =
                device.properties.map_or((None, None), |properties| (properties.hardware, properties.connection));
            let Some(hardware) = hardware.or(device.hardware_properties) else { continue };
            let Some(connection) = connection.or(device.connection_properties) else { continue };
            if hardware.platform.as_deref() != Some("iOS") || connection.pairing_state.as_deref() != Some("paired") {
                continue;
            }
            if let Some(udid) = hardware.udid.filter(|udid| !udid.is_empty())
                && seen.insert(udid.clone())
            {
                result.push(udid);
            }
        }
        Ok(result)
    }
}

#[derive(Deserialize)]
struct Document {
    result: DeviceList,
}

#[derive(Deserialize)]
struct DeviceList {
    devices: Vec<Device>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Device {
    hardware_properties: Option<Hardware>,
    connection_properties: Option<Connection>,
    properties: Option<Properties>,
}

#[derive(Deserialize)]
struct Properties {
    hardware: Option<Hardware>,
    connection: Option<Connection>,
}

#[derive(Deserialize)]
struct Hardware {
    platform: Option<String>,
    udid: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Connection {
    pairing_state: Option<String>,
}

/// `devicectl list devices`, bounded by a timeout.
pub(in crate::boot) struct XcrunDevicectlLister {
    devicectl: XcrunDevicectl,
}

impl XcrunDevicectlLister {
    /// devicectl refuses a `--timeout` under 5 s (exit 64), so its own discovery wait is 5 s and
    /// the hard bound of each process a little more.
    const DEVICECTL_TIMEOUT_SECONDS: u64 = 5;
    const PROCESS_TIMEOUT: Duration = Duration::from_secs(8);

    pub(in crate::boot) fn new(executor: SharedCommandExecutor) -> Self {
        Self { devicectl: XcrunDevicectl { executor } }
    }
}

#[async_trait]
impl DevicectlDeviceListing for XcrunDevicectlLister {
    async fn list_devices_json(&self) -> TrailResult<Option<Vec<u8>>> {
        if !self.devicectl.is_available(Self::PROCESS_TIMEOUT).await? {
            return Ok(None);
        }
        let wait = Self::DEVICECTL_TIMEOUT_SECONDS.to_string();
        let arguments = ["list", "devices", "-q", "--timeout", &wait].map(str::to_owned).to_vec();
        let run = self.devicectl.run(arguments, Self::PROCESS_TIMEOUT).await?;
        if !run.termination.succeeded() {
            LOG.debug(
                "devicectl list devices exited with an error",
                &[
                    ("termination", LogValue::private(run.termination)),
                    ("stderr", LogValue::private(&run.standard_error)),
                ],
            );
            return Ok(None);
        }
        if run.json.is_none() {
            LOG.debug("devicectl list devices wrote no output file", &[]);
        }
        Ok(run.json)
    }
}
