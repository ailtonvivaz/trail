//! Where a running Emulator listens for gRPC, read from the discovery file the Emulator writes for
//! itself (`pid_<pid>.ini`): it carries the port, the token minted for this process (with
//! `-grpc-use-token`), the AVD directory and the command line it was started with.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use crate::log::{DEVICE as LOG, error_field};

#[derive(Clone, PartialEq, Eq)]
pub struct ControlEndpoint {
    pub process_id: u32,
    pub avd_name: String,
    pub port: u16,
    /// Present only when the Emulator was started with `-grpc-use-token`. Without it the endpoint
    /// expects a signed JWT (Android Studio's default), which Trail does not mint.
    pub token: Option<String>,
    pub avd_directory: Option<PathBuf>,
    pub arguments: Vec<String>,
    /// The console port (`port.serial`); adb names this Emulator `emulator-<console port>`.
    pub console_port: Option<u16>,
}

/// The token is a secret, so it never reaches a log through `Debug`.
impl std::fmt::Debug for ControlEndpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ControlEndpoint")
            .field("process_id", &self.process_id)
            .field("avd_name", &self.avd_name)
            .field("port", &self.port)
            .field("token", &self.token.as_ref().map(|_| "<redacted>"))
            .field("console_port", &self.console_port)
            .finish_non_exhaustive()
    }
}

impl ControlEndpoint {
    /// The value of `-camera-back`, if the command line has one.
    pub fn camera_back(&self) -> Option<&str> {
        let index = self.arguments.iter().position(|argument| argument == "-camera-back")?;
        self.arguments.get(index + 1).map(String::as_str)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscoveryHost {
    MacOs,
    Linux,
    Windows,
}

impl DiscoveryHost {
    pub fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::MacOs
        } else if cfg!(windows) {
            Self::Windows
        } else {
            Self::Linux
        }
    }
}

/// The directory the Emulator writes its discovery files to. Windows follows the Emulator's own
/// discovery client (`aemu/discovery/emulator_discovery.py`): `%LOCALAPPDATA%\Temp`.
pub fn discovery_directory(host: DiscoveryHost, environment: &dyn Fn(&str) -> Option<String>, home: &Path) -> PathBuf {
    let value = |name: &str| environment(name).filter(|value| !value.is_empty());
    let base = match host {
        DiscoveryHost::MacOs => home.join("Library").join("Caches").join("TemporaryItems"),
        DiscoveryHost::Windows => {
            value("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(|| home.join("AppData").join("Local")).join("Temp")
        }
        DiscoveryHost::Linux => value("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(|| {
            let user = environment("USER").unwrap_or_else(|| "unknown".to_owned());
            PathBuf::from(format!("/tmp/android-{user}"))
        }),
    };
    base.join("avd").join("running")
}

/// Whether the process that wrote a discovery file still runs.
pub fn process_is_alive(pid: u32) -> bool {
    trail_host::identity::process_start_identity(pid).is_some()
}

/// Ends the Emulator process `pid` by force; `false` when it is gone or is not an Emulator. A
/// discovery file outlives a crash and its pid may since name any other program, so the program's
/// name is checked first.
pub fn end_process(pid: u32) -> bool {
    use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System};
    let pid = Pid::from_u32(pid);
    let mut system = System::new();
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[pid]), true, ProcessRefreshKind::nothing());
    system.process(pid).is_some_and(|process| is_emulator_program(&process.name().to_string_lossy()) && process.kill())
}

/// `emulator` starts the program that runs the device, `qemu-system-<architecture>`.
fn is_emulator_program(name: &str) -> bool {
    name.starts_with("qemu-system-") || name == "emulator" || name == "emulator.exe"
}

/// The endpoint of the live Emulator running `avd_name`, `None` when none is running. A file left
/// behind by a crashed Emulator names a dead process and is skipped.
pub fn endpoint_for_avd(avd_name: &str, directory: &Path, is_alive: &dyn Fn(u32) -> bool) -> Option<ControlEndpoint> {
    newest_live(directory, is_alive, &|endpoint| endpoint.avd_name == avd_name)
}

/// The endpoint of the live Emulator adb knows as `serial` (`emulator-<console port>`), `None` for
/// any other serial or when that Emulator wrote no discovery file.
pub fn endpoint_for_serial(serial: &str, directory: &Path, is_alive: &dyn Fn(u32) -> bool) -> Option<ControlEndpoint> {
    let port = console_port(serial)?;
    newest_live(directory, is_alive, &|endpoint| endpoint.console_port == Some(port))
}

/// `emulator-5554` → 5554; `None` for a serial that does not name an Emulator console.
pub fn console_port(serial: &str) -> Option<u16> {
    serial.strip_prefix("emulator-")?.parse().ok().filter(|&port| port > 0)
}

fn newest_live(
    directory: &Path,
    is_alive: &dyn Fn(u32) -> bool,
    matches: &dyn Fn(&ControlEndpoint) -> bool,
) -> Option<ControlEndpoint> {
    let entries = std::fs::read_dir(directory)
        .inspect_err(|error| LOG.debug("no emulator discovery directory", &[error_field(&error)]))
        .ok()?;
    entries
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let name = entry.file_name().into_string().ok()?;
            if !name.starts_with("pid_") || !name.ends_with(".ini") {
                return None;
            }
            let text = std::fs::read_to_string(entry.path())
                .inspect_err(|error| LOG.debug("emulator discovery file unreadable", &[error_field(&error)]))
                .ok()?;
            let endpoint = parse_discovery_file(&text, &name)?;
            if !matches(&endpoint) || !is_alive(endpoint.process_id) {
                return None;
            }
            let modified = entry.metadata().and_then(|metadata| metadata.modified());
            Some((modified.unwrap_or(SystemTime::UNIX_EPOCH), endpoint))
        })
        .max_by_key(|(modified, _)| *modified)
        .map(|(_, endpoint)| endpoint)
}

pub fn parse_discovery_file(text: &str, file_name: &str) -> Option<ControlEndpoint> {
    let values: BTreeMap<&str, &str> =
        text.lines().filter_map(|line| line.split_once('=')).map(|(key, value)| (key.trim(), value.trim())).collect();
    let process_id = file_name.strip_prefix("pid_")?.strip_suffix(".ini")?.parse().ok()?;
    let port_of = |key: &str| values.get(key).and_then(|value| value.parse::<u16>().ok()).filter(|&port| port > 0);
    Some(ControlEndpoint {
        process_id,
        avd_name: values.get("avd.id").filter(|name| !name.is_empty())?.to_string(),
        port: port_of("grpc.port")?,
        token: values.get("grpc.token").filter(|token| !token.is_empty()).map(|token| token.to_string()),
        avd_directory: values.get("avd.dir").map(PathBuf::from),
        arguments: values.get("cmdline").map(|line| tokenize(line)).unwrap_or_default(),
        console_port: port_of("port.serial"),
    })
}

/// `cmdline` quotes every argument (`"-avd" "Name" …`).
pub fn tokenize(line: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut token = String::new();
    let (mut quoted, mut has_token) = (false, false);
    for character in line.chars() {
        if character == '"' {
            quoted = !quoted;
            has_token = true;
        } else if character.is_whitespace() && !quoted {
            if has_token {
                tokens.push(std::mem::take(&mut token));
            }
            has_token = false;
        } else {
            token.push(character);
            has_token = true;
        }
    }
    if has_token {
        tokens.push(token);
    }
    tokens
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_an_emulator_is_ended_by_its_pid() {
        for name in ["qemu-system-x86_64.exe", "qemu-system-x86", "qemu-system-aarch64-headless", "emulator.exe"] {
            assert!(is_emulator_program(name), "{name}");
        }
        assert!(!is_emulator_program("explorer.exe"));
        // This test's own process, as a reused pid would be.
        assert!(!end_process(std::process::id()));
        assert!(process_is_alive(std::process::id()));
    }
}
