use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceObservedState};
use trail_logging::LogValue;

use crate::{LOG, native};

pub trait IosSimulatorBootIdentityResolving: Send + Sync {
    fn resolve_boot_identity(&self, device: &DeviceDescriptor) -> TrailResult<String>;
}

pub trait IosSimulatorLaunchdProcessLocating: Send + Sync {
    /// Host process ids of every `launchd_sim` whose bootstrap path belongs to `udid`.
    fn launchd_sim_pids(&self, udid: &str) -> TrailResult<Vec<i32>>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct HostProcessIdentity {
    pub pid: i32,
    pub start_seconds: u64,
    pub start_microseconds: u64,
}

pub trait HostProcessIdentityProviding: Send + Sync {
    fn identity(&self, pid: i32) -> Option<HostProcessIdentity>;
}

/// Identifies one boot instance of an iOS Simulator by the generation of its host `launchd_sim`.
///
/// Every boot starts exactly one `launchd_sim` on the host whose bootstrap argument lives under the
/// device's own `<UDID>/data` directory; its process id plus kernel start time cannot survive a
/// reboot or a reuse of the id. The read is in process, so readiness never pays the `simctl spawn`
/// floor (~1 s, and it times out under load right after power-on).
#[derive(Clone)]
pub struct IosSimulatorBootIdentityResolver {
    pub process_locator: Arc<dyn IosSimulatorLaunchdProcessLocating>,
    pub process_identity_provider: Arc<dyn HostProcessIdentityProviding>,
}

impl Default for IosSimulatorBootIdentityResolver {
    fn default() -> Self {
        Self {
            process_locator: Arc::new(DarwinLaunchdSimProcessLocator),
            process_identity_provider: Arc::new(DarwinProcessIdentityProvider),
        }
    }
}

impl IosSimulatorBootIdentityResolving for IosSimulatorBootIdentityResolver {
    fn resolve_boot_identity(&self, device: &DeviceDescriptor) -> TrailResult<String> {
        if device.observed_state != DeviceObservedState::Started {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "A boot identity requires an already booted iOS Simulator.",
            )
            .retryable(true)
            .detail("deviceId", device.device_id.as_str()));
        }
        let launchd = self.unique_launchd_pid(&device.device_id)?;
        let identity = self
            .process_identity_provider
            .identity(launchd)
            .ok_or_else(|| unavailable_identity(&device.device_id, "process_not_found"))?;
        // A reboot between enumeration and the start-time read would pair the new process id with
        // the old generation; the second read proves both belong to the same process.
        let confirmed = self.unique_launchd_pid(&device.device_id)?;
        if confirmed != launchd || self.process_identity_provider.identity(confirmed) != Some(identity) {
            return Err(unavailable_identity(&device.device_id, "launchd_sim_changed"));
        }
        Ok(compose_boot_identity(&device.device_id, &device.runtime, identity))
    }
}

impl IosSimulatorBootIdentityResolver {
    fn unique_launchd_pid(&self, device_id: &DeviceId) -> TrailResult<i32> {
        match self.process_locator.launchd_sim_pids(device_id.native_identifier())?.as_slice() {
            [] => Err(unavailable_identity(device_id, "launchd_sim_not_found")),
            [pid] => Ok(*pid),
            _ => Err(unavailable_identity(device_id, "launchd_sim_ambiguous")),
        }
    }

    /// Seconds since the guest's `launchd_sim` started, which is its boot; `None` when the
    /// Simulator is not running or the process cannot be read.
    pub fn seconds_since_boot(&self, udid: &str, now: SystemTime) -> Option<u64> {
        let pids = match self.process_locator.launchd_sim_pids(udid) {
            Ok(pids) => pids,
            Err(error) => {
                LOG.debug(
                    "Could not read the Simulator boot time",
                    &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                );
                return None;
            }
        };
        let [pid] = pids.as_slice() else { return None };
        let identity = self.process_identity_provider.identity(*pid)?;
        let started = identity.start_seconds as f64 + identity.start_microseconds as f64 / 1_000_000.0;
        let now = now.duration_since(UNIX_EPOCH).map_or(0.0, |elapsed| elapsed.as_secs_f64());
        // A clock set back reads as just booted: the conversion saturates at zero.
        Some((now - started) as u64)
    }
}

pub fn compose_boot_identity(device_id: &DeviceId, runtime: &str, identity: HostProcessIdentity) -> String {
    let process = format!("{}:{}:{}", identity.pid, identity.start_seconds, identity.start_microseconds);
    let device = device_id.as_str();
    format!("launchd-sim:{}:{device}:{}:{runtime}:{}:{process}", device.len(), runtime.len(), process.len())
}

fn unavailable_identity(device_id: &DeviceId, cause: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "Could not establish the iOS Simulator boot identity.")
        .retryable(true)
        .detail("deviceId", device_id.as_str())
        .detail("cause", cause)
}

/// Finds `launchd_sim` in the host's process table.
#[derive(Debug, Clone, Copy, Default)]
pub struct DarwinLaunchdSimProcessLocator;

impl IosSimulatorLaunchdProcessLocating for DarwinLaunchdSimProcessLocator {
    fn launchd_sim_pids(&self, udid: &str) -> TrailResult<Vec<i32>> {
        // The process name is not readable for launchd_sim (CoreSimulatorService starts it), so it
        // comes from argv[0], in the same read that carries the bootstrap path. Processes whose
        // arguments are unreadable (other users, system daemons) cannot be a launchd_sim of this
        // user's device set and are skipped.
        let pids = native::all_process_ids().map_err(|error| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The host process table could not be read.")
                .retryable(true)
                .detail("errno", error.raw_os_error().unwrap_or(0).to_string())
        })?;
        Ok(pids
            .into_iter()
            .filter(|pid| {
                native::process_arguments(*pid)
                    .is_some_and(|arguments| is_launchd_sim(&arguments) && bootstrap_arguments_belong(&arguments, udid))
            })
            .collect())
    }
}

pub fn is_launchd_sim(arguments: &[String]) -> bool {
    arguments.first().and_then(|executable| executable.rsplit('/').find(|part| !part.is_empty())) == Some("launchd_sim")
}

/// `launchd_sim <device set>/<UDID>/data/var/run/launchd_bootstrap.plist`: the UDID must be a whole
/// path component directly above the device's `data` directory.
pub fn bootstrap_arguments_belong(arguments: &[String], udid: &str) -> bool {
    let marker = format!("/{udid}/data/");
    arguments.iter().skip(1).any(|argument| argument.contains(&marker))
}

#[derive(Debug, Clone, Copy, Default)]
pub struct DarwinProcessIdentityProvider;

impl HostProcessIdentityProviding for DarwinProcessIdentityProvider {
    fn identity(&self, pid: i32) -> Option<HostProcessIdentity> {
        native::process_identity(pid)
    }
}
