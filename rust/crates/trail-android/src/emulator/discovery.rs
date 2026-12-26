//! Android Emulator discovery over injected host tooling.
//!
//! The two fleet-level commands are authoritative: either failing is a typed error rather than a
//! manufactured empty fleet. Per-device failures are isolated into safe descriptors so one
//! transitioning emulator cannot hide every other AVD.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DiagnosticField, SafeDiagnostic, SessionReadiness,
};

use super::avd;
use super::profiles::DeviceProfileCatalog;
use super::silent::SilentEmulators;
use crate::command::{AndroidCommand, CommandRunner};
use crate::tooling::HostToolResolution;

use crate::log::{DEVICE as LOG, error_field};

const COMMAND_TIMEOUT: Duration = Duration::from_secs(15);

/// One emulator serial in `adb devices -l`. Exact duplicate lines collapse into one record;
/// conflicting states stay explicit so the merge fails closed instead of picking whichever line
/// happened to appear last.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdbDeviceRecord {
    pub serial: String,
    pub states: Vec<String>,
}

impl AdbDeviceRecord {
    pub fn has_conflicting_states(&self) -> bool {
        self.states.len() > 1
    }

    pub fn sole_state(&self) -> Option<&str> {
        match self.states.as_slice() {
            [state] => Some(state),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BootCompletion {
    Complete,
    Incomplete,
    Unknown,
}

fn lines(output: &str) -> impl Iterator<Item = &str> {
    output.split(['\n', '\r']).map(str::trim)
}

fn first_non_empty_line(output: &str) -> Option<&str> {
    lines(output).find(|line| !line.is_empty())
}

/// The AVD names in `emulator -list-avds`, sorted and without duplicates.
pub fn parse_avd_list(output: &str) -> Vec<String> {
    let names: BTreeSet<&str> = lines(output).filter(|line| !line.is_empty() && !line.starts_with("INFO")).collect();
    names.into_iter().map(str::to_owned).collect()
}

/// The emulator rows of `adb devices -l`, sorted by serial.
pub fn parse_adb_devices(output: &str) -> Result<Vec<AdbDeviceRecord>, TrailError> {
    if !lines(output).any(|line| line.starts_with("List of devices attached")) {
        return Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "ADB returned an unrecognized device list.",
        )
        .retryable(true)
        .detail("source", "adb devices -l"));
    }
    let mut states: BTreeMap<&str, BTreeSet<&str>> = BTreeMap::new();
    for line in lines(output) {
        let mut columns = line.split_whitespace();
        let Some(serial) = columns.next().filter(|serial| serial.starts_with("emulator-")) else { continue };
        states.entry(serial).or_default().insert(columns.next().unwrap_or("<missing>"));
    }
    Ok(states
        .into_iter()
        .map(|(serial, states)| AdbDeviceRecord {
            serial: serial.to_owned(),
            states: states.into_iter().map(str::to_owned).collect(),
        })
        .collect())
}

/// The AVD name `adb emu avd name` answers, before its `OK`.
pub fn parse_avd_name(output: &str) -> Option<String> {
    lines(output)
        .find(|line| !line.is_empty() && *line != "OK" && !line.starts_with("KO:") && !line.starts_with("ERROR"))
        .map(str::to_owned)
}

pub fn boot_completion(output: &str) -> BootCompletion {
    match first_non_empty_line(output) {
        None => BootCompletion::Unknown,
        Some("1") => BootCompletion::Complete,
        Some(_) => BootCompletion::Incomplete,
    }
}

/// The kernel's boot id (a UUID), lower-cased.
pub fn parse_boot_identity(output: &str) -> Option<String> {
    let value = first_non_empty_line(output)?;
    let is_uuid = value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        });
    is_uuid.then(|| value.to_ascii_lowercase())
}

type AvdPredicate = Box<dyn Fn(&str, &Path) -> bool + Send + Sync>;

pub struct EmulatorDiscovery<R> {
    tools: HostToolResolution,
    runner: R,
    avd_directory: PathBuf,
    process_alive: AvdPredicate,
    is_installed: AvdPredicate,
    profiles: Arc<DeviceProfileCatalog>,
    silent: SilentEmulators,
}

struct Observation {
    avd_name: String,
    serial: String,
    descriptor: DeviceDescriptor,
}

/// What a descriptor says beyond the AVD's own files.
struct State {
    observed: DeviceObservedState,
    readiness: SessionReadiness,
    boot_identity: Option<String>,
    diagnostic: Option<SafeDiagnostic>,
}

impl State {
    fn new(observed: DeviceObservedState, readiness: SessionReadiness) -> Self {
        Self { observed, readiness, boot_identity: None, diagnostic: None }
    }

    fn diagnosed(mut self, diagnostic: SafeDiagnostic) -> Self {
        self.diagnostic = Some(diagnostic);
        self
    }

    fn unavailable(diagnostic: SafeDiagnostic) -> Self {
        Self::new(DeviceObservedState::Unavailable, SessionReadiness::Failed).diagnosed(diagnostic)
    }
}

fn diagnostic(code: &str, message: &str, fields: &[(&str, &str)]) -> SafeDiagnostic {
    SafeDiagnostic {
        code: code.to_owned(),
        message: message.to_owned(),
        fields: fields.iter().map(|(key, value)| DiagnosticField::new(*key, *value)).collect(),
    }
}

/// A probe that did not run says the transport failed; one that ran says its output was unusable.
fn probe_diagnostic(
    code: &str,
    message: &str,
    source: &str,
    serial: &str,
    result: &Result<String, TrailErrorCode>,
) -> SafeDiagnostic {
    let cause = result.as_ref().map_or_else(|cause| cause.as_str(), |_| "invalid_output");
    diagnostic(code, message, &[("serial", serial), ("source", source), ("cause", cause)])
}

impl<R: CommandRunner> EmulatorDiscovery<R> {
    pub fn new(tools: HostToolResolution, runner: R, avd_directory: PathBuf) -> Self {
        Self {
            tools,
            runner,
            avd_directory,
            process_alive: Box::new(avd::is_running),
            is_installed: Box::new(avd::is_installed),
            profiles: Arc::default(),
            silent: SilentEmulators::default(),
        }
    }

    /// Replaces the check for a live emulator process of an AVD.
    pub fn with_process_alive(mut self, check: impl Fn(&str, &Path) -> bool + Send + Sync + 'static) -> Self {
        self.process_alive = Box::new(check);
        self
    }

    /// Replaces the check for an AVD's folder.
    pub fn with_installed_check(mut self, check: impl Fn(&str, &Path) -> bool + Send + Sync + 'static) -> Self {
        self.is_installed = Box::new(check);
        self
    }

    /// Shares the Emulators known to be silent: they are in transition, and nothing waits for them.
    pub fn with_silent(mut self, silent: SilentEmulators) -> Self {
        self.silent = silent;
        self
    }

    pub async fn discover(&self, observed_monotonic_nanoseconds: u64) -> Result<Vec<DeviceDescriptor>, TrailError> {
        let now = observed_monotonic_nanoseconds;
        let avd_output =
            self.required(&self.tools.emulator.executable_path, &["-list-avds"], "emulator -list-avds").await?;
        let adb_output = self.required(&self.tools.adb.executable_path, &["devices", "-l"], "adb devices -l").await?;

        // `emulator -list-avds` also lists an AVD whose `.avd` folder is gone (only its `.ini`
        // is left): it cannot boot, so it is not a device. A running instance is still real and
        // comes from adb, not from this list.
        let installed: Vec<String> = parse_avd_list(&avd_output)
            .into_iter()
            .filter(|name| {
                let installed = (self.is_installed)(name, &self.avd_directory);
                if !installed {
                    LOG.debug("orphan AVD dropped (no config.ini)", &[]);
                }
                installed
            })
            .collect();

        let mut correlated = Vec::new();
        let mut uncorrelated = Vec::new();
        for device in parse_adb_devices(&adb_output)? {
            let serial = device.serial.as_str();
            let (avd_name, descriptor) = match self.silent.ask(serial, self.observe(&device, now)).await {
                Ok(observed) => observed?,
                Err(avd_name) => {
                    let state = State::new(DeviceObservedState::Transitioning, SessionReadiness::Probing);
                    let descriptor = self.descriptor(&avd_name, self.display_name(&avd_name), state, now)?;
                    (Some(avd_name), descriptor)
                }
            };
            match avd_name {
                Some(avd_name) => correlated.push(Observation { avd_name, serial: device.serial, descriptor }),
                None => uncorrelated.push(descriptor),
            }
        }

        let mut devices = self.merge(correlated, &installed, now)?;
        devices.append(&mut uncorrelated);
        devices.sort_by(|a, b| (&a.name, &a.device_id).cmp(&(&b.name, &b.device_id)));
        if devices.iter().any(|device| device.hardware_model.is_some()) {
            self.name_models(&mut devices).await;
        }
        Ok(devices)
    }

    /// The AVD one running Emulator says it is, `None` when it does not, and its state.
    async fn observe(&self, device: &AdbDeviceRecord, now: u64) -> TrailResult<(Option<String>, DeviceDescriptor)> {
        let serial = device.serial.as_str();
        let name_result = self.probe(&["-s", serial, "emu", "avd", "name"]).await;
        let Some(avd_name) = name_result.as_ref().ok().and_then(|output| parse_avd_name(output)) else {
            let diagnostic = probe_diagnostic(
                "android_avd_name_unavailable",
                "The Android Emulator instance could not be correlated to an AVD.",
                "adb emu avd name",
                serial,
                &name_result,
            );
            return Ok((None, self.descriptor(serial, serial.to_owned(), State::unavailable(diagnostic), now)?));
        };

        let descriptor = if device.has_conflicting_states() {
            let diagnostic = diagnostic(
                "android_adb_state_conflict",
                "ADB reported conflicting states for the same Android Emulator.",
                &[("serial", serial), ("states", &device.states.join(","))],
            );
            self.descriptor(&avd_name, self.display_name(&avd_name), State::unavailable(diagnostic), now)?
        } else if device.sole_state() != Some("device") {
            // `offline` while the emulator process runs is a boot or a reboot in progress
            // (adb sees the transport before adbd answers): transitioning, not unavailable.
            let booting =
                device.sole_state() == Some("offline") && (self.process_alive)(&avd_name, &self.avd_directory);
            let diagnostic = diagnostic(
                "android_adb_device_unavailable",
                "The Android Emulator is visible to ADB but unavailable.",
                &[("serial", serial), ("state", device.sole_state().unwrap_or("unknown"))],
            );
            let state = if booting {
                State::new(DeviceObservedState::Transitioning, SessionReadiness::Probing).diagnosed(diagnostic)
            } else {
                State::unavailable(diagnostic)
            };
            self.descriptor(&avd_name, avd_name.clone(), state, now)?
        } else {
            let state = self.probe_started(serial).await;
            self.descriptor(&avd_name, self.display_name(&avd_name), state, now)?
        };
        Ok((Some(avd_name), descriptor))
    }

    /// The AVD's hardware profile named as the SDK (or the user's own profile) names it.
    async fn name_models(&self, devices: &mut [DeviceDescriptor]) {
        let profiles = Arc::clone(&self.profiles);
        let sdk_root = self.tools.sdk_root_path();
        let user_profiles = self.avd_directory.parent().unwrap_or(&self.avd_directory).join("devices.xml");
        match tokio::task::spawn_blocking(move || profiles.names(&sdk_root, &user_profiles)).await {
            Ok(names) => {
                for device in devices {
                    let name = device.hardware_model.as_ref().and_then(|model| names.get(model).cloned());
                    match device.with_model_name(name) {
                        Ok(named) => *device = named,
                        Err(error) => LOG.debug("device model name not applied", &[error_field(&error)]),
                    }
                }
            }
            Err(error) => LOG.debug("device profile names not read", &[error_field(&error)]),
        }
    }

    async fn probe_started(&self, serial: &str) -> State {
        let unobserved = |source: &str, result: &Result<String, TrailErrorCode>| {
            State::new(DeviceObservedState::Transitioning, SessionReadiness::Failed).diagnosed(probe_diagnostic(
                "android_boot_readiness_unavailable",
                "Android boot readiness could not be observed.",
                source,
                serial,
                result,
            ))
        };
        let readiness = self.probe(&["-s", serial, "shell", "getprop", "sys.boot_completed"]).await;
        let Ok(output) = &readiness else {
            return unobserved("adb shell getprop sys.boot_completed", &readiness);
        };
        let mut completion = boot_completion(output);
        if completion == BootCompletion::Unknown {
            let legacy = self.probe(&["-s", serial, "shell", "getprop", "dev.bootcomplete"]).await;
            let Ok(output) = &legacy else {
                return unobserved("adb shell getprop dev.bootcomplete", &legacy);
            };
            completion = boot_completion(output);
        }
        if completion != BootCompletion::Complete {
            return State::new(DeviceObservedState::Transitioning, SessionReadiness::Probing);
        }
        let identity = self.probe(&["-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id"]).await;
        match identity.as_ref().ok().and_then(|output| parse_boot_identity(output)) {
            Some(boot_identity) => State {
                boot_identity: Some(boot_identity),
                ..State::new(DeviceObservedState::Started, SessionReadiness::Ready)
            },
            None => State::new(DeviceObservedState::Started, SessionReadiness::Failed).diagnosed(probe_diagnostic(
                "android_boot_identity_unavailable",
                "The Android Emulator boot instance could not be identified.",
                "adb shell cat /proc/sys/kernel/random/boot_id",
                serial,
                &identity,
            )),
        }
    }

    fn merge(
        &self,
        observations: Vec<Observation>,
        installed: &[String],
        now: u64,
    ) -> Result<Vec<DeviceDescriptor>, TrailError> {
        let mut grouped: BTreeMap<String, Vec<Observation>> = BTreeMap::new();
        for observation in observations {
            grouped.entry(observation.avd_name.clone()).or_default().push(observation);
        }
        let mut descriptors = Vec::new();
        for avd_name in installed.iter().filter(|name| !grouped.contains_key(*name)) {
            // Not in adb's list, but its emulator process lives: adb is between two transports (a
            // reboot sends an empty list before the new one) or has not seen a starting emulator
            // yet. Calling that `stopped` makes the catalog flicker through "stopped" on a reboot.
            let state = if (self.process_alive)(avd_name, &self.avd_directory) {
                State::new(DeviceObservedState::Transitioning, SessionReadiness::Probing)
            } else {
                State::new(DeviceObservedState::Stopped, SessionReadiness::NotProbed)
            };
            descriptors.push(self.descriptor(avd_name, self.display_name(avd_name), state, now)?);
        }
        for (avd_name, mut group) in grouped {
            group.sort_by(|a, b| a.serial.cmp(&b.serial));
            if group.len() == 1 {
                descriptors.extend(group.into_iter().map(|only| only.descriptor));
                continue;
            }
            let serials: Vec<&str> = group.iter().map(|observation| observation.serial.as_str()).collect();
            let diagnostic = diagnostic(
                "android_avd_identity_conflict",
                "Multiple Android Emulator instances reported the same AVD identity.",
                &[("avd", &avd_name), ("serials", &serials.join(","))],
            );
            let name = self.display_name(&avd_name);
            descriptors.push(self.descriptor(&avd_name, name, State::unavailable(diagnostic), now)?);
        }
        Ok(descriptors)
    }

    fn display_name(&self, avd_name: &str) -> String {
        avd::display_name(avd_name, &self.avd_directory)
    }

    fn descriptor(
        &self,
        native_identifier: &str,
        name: String,
        state: State,
        now: u64,
    ) -> TrailResult<DeviceDescriptor> {
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, native_identifier)?;
        let runtime = avd::runtime_label(native_identifier, &self.avd_directory);
        DeviceDescriptor::new(DeviceDescriptorInit {
            hardware_model: avd::hardware_model(native_identifier, &self.avd_directory),
            boot_identity: state.boot_identity,
            session_readiness: state.readiness,
            diagnostic: state.diagnostic,
            ..DeviceDescriptorInit::new(device_id, name, runtime, state.observed, now)
        })
    }

    async fn required(&self, executable: &Path, arguments: &[&str], source: &str) -> Result<String, TrailError> {
        let command = AndroidCommand::new(executable, arguments.iter().copied());
        match self.runner.run(command, COMMAND_TIMEOUT).await {
            Ok(result) if result.termination.succeeded() => return Ok(result.standard_output),
            Ok(_) => {}
            Err(error) => LOG.debug("Android SDK discovery command not run", &[error_field(&error)]),
        }
        Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "Android SDK discovery command failed.")
            .retryable(true)
            .detail("source", source))
    }

    /// One adb command about one device; a failure is data for that device's diagnostic.
    async fn probe(&self, arguments: &[&str]) -> Result<String, TrailErrorCode> {
        let command = AndroidCommand::new(&self.tools.adb.executable_path, arguments.iter().copied());
        match self.runner.run(command, COMMAND_TIMEOUT).await {
            Ok(result) if result.termination.succeeded() => Ok(result.standard_output),
            Ok(_) => Err(TrailErrorCode::HostTransportUnavailable),
            Err(error) => {
                LOG.debug("Android Emulator probe not run", &[error_field(&error)]);
                Err(TrailErrorCode::HostTransportUnavailable)
            }
        }
    }
}
