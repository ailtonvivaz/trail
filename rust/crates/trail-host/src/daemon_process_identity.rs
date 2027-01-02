//! Which process wrote the registry, proven by more than its PID: a PID is reused, its start time
//! is not.

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

/// Where a start identity was read, which decides its shape.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonProcessStartIdentitySource {
    /// `darwin:<pid>:<start seconds>:<start microseconds>`.
    Darwin,
    /// `linux:<pid>:<start ticks>`.
    Linux,
    /// `windows:<pid>:<start, in 100 ns intervals since 1601-01-01>`.
    Windows,
}

impl DaemonProcessStartIdentitySource {
    pub const ALL: [Self; 3] = [Self::Darwin, Self::Linux, Self::Windows];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Darwin => "darwin",
            Self::Linux => "linux",
            Self::Windows => "windows",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|source| source.as_str() == raw)
    }
}

/// A process's PID together with when it started, in its one canonical text.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct DaemonProcessStartIdentity {
    pub raw_value: String,
    pub source: DaemonProcessStartIdentitySource,
    pub process_id: i32,
}

impl DaemonProcessStartIdentity {
    /// Parses a recorded identity; anything but the canonical text is refused.
    pub fn new(raw_value: &str) -> DaemonInfrastructureResult<Self> {
        let invalid = || DaemonInfrastructureError::invalid_registry("invalid_process_start_identity");
        let components: Vec<&str> = raw_value.split(':').collect();
        let source = DaemonProcessStartIdentitySource::from_raw(components[0]).ok_or_else(invalid)?;
        let expected = match source {
            DaemonProcessStartIdentitySource::Darwin => 4,
            DaemonProcessStartIdentitySource::Linux | DaemonProcessStartIdentitySource::Windows => 3,
        };
        if components.len() != expected {
            return Err(invalid());
        }
        let process_id: i32 = components[1].parse().map_err(|_| invalid())?;
        if process_id <= 0 {
            return Err(invalid());
        }
        let canonical = match source {
            DaemonProcessStartIdentitySource::Darwin => {
                let seconds: u64 = components[2].parse().map_err(|_| invalid())?;
                let microseconds: u64 = components[3].parse().map_err(|_| invalid())?;
                if microseconds >= 1_000_000 {
                    return Err(invalid());
                }
                format!("darwin:{process_id}:{seconds}:{microseconds}")
            }
            DaemonProcessStartIdentitySource::Linux | DaemonProcessStartIdentitySource::Windows => {
                let started: u64 = components[2].parse().map_err(|_| invalid())?;
                format!("{}:{process_id}:{started}", source.as_str())
            }
        };
        if raw_value != canonical {
            return Err(DaemonInfrastructureError::invalid_registry("noncanonical_process_start_identity"));
        }
        Ok(Self { raw_value: canonical, source, process_id })
    }

    pub fn darwin(process_id: i32, start_seconds: u64, start_microseconds: u64) -> Self {
        Self {
            raw_value: format!("darwin:{process_id}:{start_seconds}:{start_microseconds}"),
            source: DaemonProcessStartIdentitySource::Darwin,
            process_id,
        }
    }

    pub fn linux(process_id: i32, start_ticks: u64) -> Self {
        Self {
            raw_value: format!("linux:{process_id}:{start_ticks}"),
            source: DaemonProcessStartIdentitySource::Linux,
            process_id,
        }
    }

    pub fn windows(process_id: i32, start_time: u64) -> Self {
        Self {
            raw_value: format!("windows:{process_id}:{start_time}"),
            source: DaemonProcessStartIdentitySource::Windows,
            process_id,
        }
    }
}

impl Serialize for DaemonProcessStartIdentity {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.raw_value)
    }
}

impl<'de> Deserialize<'de> for DaemonProcessStartIdentity {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Self::new(&raw).map_err(serde::de::Error::custom)
    }
}

/// What the system says about a PID now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonProcessIdentityLookup {
    Running(DaemonProcessStartIdentity),
    NotRunning,
}

/// Reads the start identity of a process.
pub trait DaemonProcessIdentityReading: Send + Sync {
    fn lookup(&self, process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup>;
}

/// The system's own record of a process: the BSD info on macOS, `/proc/<pid>/stat` on Linux, its
/// times on Windows.
#[derive(Debug, Clone, Copy, Default)]
pub struct SystemDaemonProcessIdentityReader;

impl DaemonProcessIdentityReading for SystemDaemonProcessIdentityReader {
    fn lookup(&self, process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        if process_id <= 0 {
            return Err(DaemonInfrastructureError::ProcessIdentityUnavailable {
                process_id,
                reason: "non_positive_pid".into(),
            });
        }
        platform::lookup(process_id)
    }
}

impl SystemDaemonProcessIdentityReader {
    /// The start identity of this process.
    pub fn current(&self) -> DaemonInfrastructureResult<DaemonProcessStartIdentity> {
        let process_id = current_process_id();
        match self.lookup(process_id)? {
            DaemonProcessIdentityLookup::Running(identity) => Ok(identity),
            DaemonProcessIdentityLookup::NotRunning => Err(DaemonInfrastructureError::ProcessIdentityUnavailable {
                process_id,
                reason: "current_process_reported_not_running".into(),
            }),
        }
    }
}

/// This process's PID.
pub fn current_process_id() -> i32 {
    i32::try_from(std::process::id()).unwrap_or(i32::MAX)
}

/// Whether a process with this PID exists, including one of another user's that this process may
/// not signal.
pub fn process_is_alive(process_id: i32) -> bool {
    process_id > 0 && platform::exists(process_id)
}

#[cfg(unix)]
fn signal_probe(process_id: i32) -> Result<(), nix::errno::Errno> {
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(process_id), None)
}

#[cfg(target_os = "macos")]
mod platform {
    use libproc::libproc::bsd_info::BSDInfo;
    use libproc::libproc::proc_pid::pidinfo;
    use nix::errno::Errno;

    use super::{DaemonProcessIdentityLookup, DaemonProcessStartIdentity, signal_probe};
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn lookup(process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        // A non-zero argument also finds a process that is ending or waiting to be collected.
        // Without it the call fails for one that `kill` still answers for.
        if let Ok(information) = pidinfo::<BSDInfo>(process_id, 1)
            && information.pbi_pid == process_id as u32
        {
            // One that exited keeps its entry until its parent collects it.
            if information.pbi_status == libc::SZOMB {
                return Ok(DaemonProcessIdentityLookup::NotRunning);
            }
            return Ok(DaemonProcessIdentityLookup::Running(DaemonProcessStartIdentity::darwin(
                process_id,
                information.pbi_start_tvsec,
                information.pbi_start_tvusec,
            )));
        }
        if signal_probe(process_id) == Err(Errno::ESRCH) {
            return Ok(DaemonProcessIdentityLookup::NotRunning);
        }
        Err(DaemonInfrastructureError::ProcessIdentityUnavailable { process_id, reason: "proc_pidinfo_failed".into() })
    }

    pub(super) fn exists(process_id: i32) -> bool {
        matches!(signal_probe(process_id), Ok(()) | Err(Errno::EPERM))
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use nix::errno::Errno;

    use super::{DaemonProcessIdentityLookup, DaemonProcessStartIdentity, signal_probe};
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn lookup(process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        let unavailable = |reason: String| DaemonInfrastructureError::ProcessIdentityUnavailable { process_id, reason };
        match std::fs::read_to_string(format!("/proc/{process_id}/stat")) {
            Ok(contents) => {
                let command_end = contents.rfind(')').ok_or_else(|| unavailable("malformed_proc_stat".into()))?;
                let fields: Vec<&str> = contents[command_end + 1..].split_whitespace().collect();
                // One that exited keeps its entry until its parent collects it.
                if matches!(fields.first(), Some(&("Z" | "X"))) {
                    return Ok(DaemonProcessIdentityLookup::NotRunning);
                }
                let ticks = fields
                    .get(19)
                    .and_then(|field| field.parse::<u64>().ok())
                    .ok_or_else(|| unavailable("missing_proc_start_ticks".into()))?;
                Ok(DaemonProcessIdentityLookup::Running(DaemonProcessStartIdentity::linux(process_id, ticks)))
            }
            Err(error) => {
                if signal_probe(process_id) == Err(Errno::ESRCH) {
                    return Ok(DaemonProcessIdentityLookup::NotRunning);
                }
                Err(unavailable(format!("proc_stat_unreadable_{error}")))
            }
        }
    }

    pub(super) fn exists(process_id: i32) -> bool {
        matches!(signal_probe(process_id), Ok(()) | Err(Errno::EPERM))
    }
}

#[cfg(windows)]
mod platform {
    use super::{DaemonProcessIdentityLookup, DaemonProcessStartIdentity};
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn lookup(process_id: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        match trail_windows::process_start_time(process_id.unsigned_abs()) {
            Ok(Some(started)) => {
                Ok(DaemonProcessIdentityLookup::Running(DaemonProcessStartIdentity::windows(process_id, started)))
            }
            Ok(None) => Ok(DaemonProcessIdentityLookup::NotRunning),
            Err(error) => Err(DaemonInfrastructureError::ProcessIdentityUnavailable {
                process_id,
                reason: format!("process_times_unreadable_{error}"),
            }),
        }
    }

    pub(super) fn exists(process_id: i32) -> bool {
        trail_windows::process_exists(process_id.unsigned_abs())
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", windows)))]
mod platform {
    use super::DaemonProcessIdentityLookup;
    use crate::{DaemonInfrastructureError, DaemonInfrastructureResult};

    pub(super) fn lookup(_: i32) -> DaemonInfrastructureResult<DaemonProcessIdentityLookup> {
        Err(DaemonInfrastructureError::unsupported_platform("process_start_identity"))
    }

    pub(super) fn exists(_: i32) -> bool {
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_identities_parse() {
        let darwin = DaemonProcessStartIdentity::new("darwin:42:1700000000:123456").unwrap();
        assert_eq!(darwin.source, DaemonProcessStartIdentitySource::Darwin);
        assert_eq!(darwin.process_id, 42);
        let linux = DaemonProcessStartIdentity::new("linux:42:987654").unwrap();
        assert_eq!(linux.source, DaemonProcessStartIdentitySource::Linux);
        assert_eq!(linux, DaemonProcessStartIdentity::linux(42, 987_654));
        let windows = DaemonProcessStartIdentity::new("windows:42:134100000000000000").unwrap();
        assert_eq!(windows, DaemonProcessStartIdentity::windows(42, 134_100_000_000_000_000));
    }

    #[test]
    fn malformed_identities_are_refused() {
        let invalid = DaemonInfrastructureError::invalid_registry("invalid_process_start_identity");
        for raw in [
            "",
            "darwin:42:1",
            "darwin:0:1:2",
            "darwin:-4:1:2",
            "darwin:42:1:1000000",
            "linux:42",
            "linux:42:1:2",
            "windows:42",
            "plan9:42:1",
            "darwin:x:1:2",
        ] {
            assert_eq!(DaemonProcessStartIdentity::new(raw), Err(invalid.clone()), "{raw}");
        }
        let noncanonical = DaemonInfrastructureError::invalid_registry("noncanonical_process_start_identity");
        assert_eq!(DaemonProcessStartIdentity::new("darwin:042:1:2"), Err(noncanonical.clone()));
        assert_eq!(DaemonProcessStartIdentity::new("linux:+42:1"), Err(noncanonical));
    }

    #[test]
    fn an_identity_is_written_as_its_text() {
        let identity = DaemonProcessStartIdentity::darwin(7, 8, 9);
        assert_eq!(serde_json::to_string(&identity).unwrap(), "\"darwin:7:8:9\"");
        let decoded: DaemonProcessStartIdentity = serde_json::from_str("\"linux:3:4\"").unwrap();
        assert_eq!(decoded, DaemonProcessStartIdentity::linux(3, 4));
        assert!(serde_json::from_str::<DaemonProcessStartIdentity>("\"linux:03:4\"").is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "linux", windows))]
    #[test]
    fn this_process_proves_its_own_identity() {
        let reader = SystemDaemonProcessIdentityReader;
        let current = reader.current().unwrap();
        assert_eq!(current.process_id, current_process_id());
        assert_eq!(reader.lookup(current_process_id()).unwrap(), DaemonProcessIdentityLookup::Running(current));
        assert!(process_is_alive(current_process_id()));
        assert!(!process_is_alive(0));
    }

    #[cfg(unix)]
    #[test]
    fn a_process_that_exited_is_not_running_before_its_parent_collects_it() {
        let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        let process_id = i32::try_from(child.id()).unwrap();
        let lookup = || SystemDaemonProcessIdentityReader.lookup(process_id);
        let is_running = || matches!(lookup(), Ok(DaemonProcessIdentityLookup::Running(_)));
        assert!(is_running());
        child.kill().unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        while is_running() && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
        let ended = lookup();
        child.wait().unwrap();
        assert_eq!(ended, Ok(DaemonProcessIdentityLookup::NotRunning));
    }

    #[test]
    fn a_non_positive_pid_has_no_identity() {
        assert_eq!(
            SystemDaemonProcessIdentityReader.lookup(0),
            Err(DaemonInfrastructureError::ProcessIdentityUnavailable {
                process_id: 0,
                reason: "non_positive_pid".into()
            })
        );
    }
}
