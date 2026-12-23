//! Who may stop and start the adb server, which belongs to everyone on the computer.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use trail_android::command::{AndroidCommand, CommandError, CommandRunner};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::{
    AndroidADBServerRecord, AndroidADBServerRecordStore, AndroidADBServerStarter, AndroidProcessIdentity,
    AndroidProcessStartTime,
};

static LOG: Logger = Logger::new(Area::Android, "device.adb-server");

/// The processes the steward reasons about.
#[async_trait]
pub trait AndroidProcessInspecting: Send + Sync {
    /// This daemon.
    fn current(&self) -> AndroidProcessIdentity;
    /// The process listening on the adb server port (5037), `None` when nothing listens.
    async fn listening_adb_server_pid(&self) -> Option<i32>;
    /// Whether exactly this process (PID and start time) still runs.
    fn is_running(&self, process: &AndroidProcessIdentity) -> bool;
    /// When that process started; `None` when the system does not say.
    fn start_time(&self, pid: i32) -> Option<AndroidProcessStartTime>;
}

/// Whether another Trail on this computer drives an Android device through the shared server now.
pub type AnotherTrailUsesAdb = Arc<dyn Fn() -> BoxFuture<'static, bool> + Send + Sync>;

/// Restarts the adb server when it lost Local Network access: by itself only when a Trail daemon
/// that has quit started it; with the person's consent (Desktop, `trail doctor --fix adb-server`,
/// MCP) otherwise. Restarting stops the server for about a second: Android Studio, React Native,
/// Flutter and the terminal's adb reconnect by themselves. Trail never runs a server on a private
/// port.
pub struct AndroidADBServerSteward<R> {
    adb_path: Option<PathBuf>,
    executor: R,
    store: AndroidADBServerRecordStore,
    processes: Arc<dyn AndroidProcessInspecting>,
    another_trail_uses_adb: AnotherTrailUsesAdb,
}

impl<R: CommandRunner> AndroidADBServerSteward<R> {
    pub(crate) const COMMAND_TIMEOUT: Duration = Duration::from_secs(15);
    pub const MAX_RESTART_ATTEMPTS: u32 = 3;

    /// `another_trail_uses_adb` serves the rule "a daemon only changes what it uses": the automatic
    /// restart waits while another Trail drives an Android device (physical or emulator) through
    /// the server.
    pub fn new(
        adb_path: Option<PathBuf>,
        executor: R,
        store: AndroidADBServerRecordStore,
        processes: Arc<dyn AndroidProcessInspecting>,
        another_trail_uses_adb: AnotherTrailUsesAdb,
    ) -> Self {
        Self { adb_path, executor, store, processes, another_trail_uses_adb }
    }

    /// Who started the server that listens now.
    pub async fn starter(&self) -> AndroidADBServerStarter {
        AndroidADBServerStarter::classify(
            self.store.read().as_ref(),
            self.processes.listening_adb_server_pid().await,
            self.processes.current(),
            |process| self.processes.is_running(process),
        )
    }

    /// After this daemon ran `start-server` at `since`: records the listening server as this
    /// daemon's, but only when that server started at or after `since`. adb exits 0 when a server
    /// already answers, so an older server (another program won the race) is not Trail's and is
    /// never recorded as such. Returns whether the record was written.
    pub async fn record_started_server(&self, since: AndroidProcessStartTime) -> bool {
        let Some(server_pid) = self.processes.listening_adb_server_pid().await else {
            LOG.debug("adb server started but nothing listens on 5037; no record written", &[]);
            return false;
        };
        if self.processes.start_time(server_pid).is_none_or(|started| started < since) {
            LOG.debug("adb server listening on 5037 was up before Trail's start; not recorded as Trail's", &[]);
            return false;
        }
        let record = AndroidADBServerRecord { server_pid, starter: self.processes.current() };
        match self.store.write(&record) {
            Ok(()) => true,
            Err(error) => {
                LOG.debug("adb server record could not be written", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    /// `kill-server` then `start-server` from this daemon, so the new server takes this daemon's
    /// Local Network access. Every Trail on this computer starts the adb server when it sees none,
    /// so right after the kill another daemon can win: our `start-server` then exits non-zero while
    /// that other program's server listens. The server is then not ours (and no record is written):
    /// try again, up to `attempts` times (each kills the server that listens, so only a restart the
    /// person asked for retries). Fails when no SDK adb is known or the server never came back as
    /// ours.
    pub async fn restart(&self, attempts: u32) -> TrailResult<()> {
        let Some(adb_path) = &self.adb_path else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail has no Android SDK adb to restart the adb server with.",
            ));
        };
        let mut another_program_listens = false;
        for attempt in 1..=attempts.max(1) {
            let kill = self.run(adb_path, "kill-server").await?;
            if !kill.termination.succeeded() {
                // Nothing running is not a failure: the start below decides.
                LOG.debug(
                    "adb kill-server did not succeed",
                    &[("termination", LogValue::private(format!("{:?}", kill.termination)))],
                );
            }
            let started_at = AndroidProcessStartTime::now();
            let start = self.run(adb_path, "start-server").await?;
            let listening = self.processes.listening_adb_server_pid().await.is_some();
            if start.termination.succeeded() && listening && self.record_started_server(started_at).await {
                LOG.notice("adb server restarted by Trail", &[]);
                return Ok(());
            }
            another_program_listens = listening;
            LOG.debug(
                "adb start-server did not give Trail the server",
                &[
                    ("attempt", LogValue::private(attempt)),
                    ("termination", LogValue::private(format!("{:?}", start.termination))),
                    ("anotherServerListens", LogValue::private(listening)),
                ],
            );
        }
        Err(TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            if another_program_listens {
                "Another program started the adb server again before Trail could."
            } else {
                "The adb server did not start again."
            },
        )
        .retryable(true))
    }

    async fn run(
        &self,
        adb_path: &std::path::Path,
        argument: &str,
    ) -> TrailResult<trail_android::command::CommandResult> {
        self.executor.run(AndroidCommand::new(adb_path, [argument]), Self::COMMAND_TIMEOUT).await.map_err(
            |error: CommandError| {
                TrailError::new(TrailErrorCode::HostTransportUnavailable, error.message).retryable(true)
            },
        )
    }

    /// The user turned Wi-Fi on, so the adb server must browse mDNS (Trail started it without,
    /// until now): restarts a server this daemon or a quit Trail started, and only while no other
    /// Trail drives an Android device through it. Any other server (Android Studio, a terminal) is
    /// left alone: its own mDNS setting stays. True when it restarted.
    pub async fn restart_for_local_network_intent(&self) -> bool {
        let starter = self.starter().await;
        if !matches!(starter, AndroidADBServerStarter::ThisTrail | AndroidADBServerStarter::TrailGone) {
            return false;
        }
        if (self.another_trail_uses_adb)().await {
            LOG.debug("adb server kept without mDNS: another Trail uses an Android device through it", &[]);
            return false;
        }
        match self.restart(1).await {
            Ok(()) => true,
            Err(error) => {
                LOG.debug("adb server restart for the Wi-Fi intent failed", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }

    /// The automatic half: restarts only a server a quit Trail daemon left, and only while no other
    /// Trail drives an Android device through it (killing it would drop that Trail's Session).
    /// True when it did.
    pub async fn restart_if_left_by_trail(&self) -> bool {
        if self.starter().await != AndroidADBServerStarter::TrailGone {
            return false;
        }
        if (self.another_trail_uses_adb)().await {
            LOG.debug("adb server left by a quit Trail kept: another Trail uses an Android device through it", &[]);
            return false;
        }
        // One kill only: a server another program starts right after it is not Trail's to kill
        // again.
        match self.restart(1).await {
            Ok(()) => true,
            Err(error) => {
                LOG.debug("automatic adb server restart failed", &[("error", LogValue::error(&error))]);
                false
            }
        }
    }
}

/// The real processes: `lsof` (`/proc` on Linux, the system's table on Windows) for the listener on
/// 5037, the host's process identity for start times.
pub struct SystemProcessInspector<R> {
    #[cfg_attr(any(target_os = "linux", windows), allow(dead_code))]
    executor: R,
}

impl<R: CommandRunner> SystemProcessInspector<R> {
    pub fn new(executor: R) -> Self {
        Self { executor }
    }

    pub(crate) fn start_time_of(pid: i32) -> Option<AndroidProcessStartTime> {
        let identity = trail_host::identity::process_start_identity(u32::try_from(pid).ok()?)?;
        start_time_from_identity(&identity, || std::fs::read_to_string("/proc/stat").ok())
    }
}

/// The wall-clock start in the host's process identity (`darwin:<pid>:<sec>:<usec>`,
/// `linux:<pid>:<ticks after boot>`, `windows:<pid>:<filetime>`).
fn start_time_from_identity(
    identity: &str,
    linux_system_stat: impl FnOnce() -> Option<String>,
) -> Option<AndroidProcessStartTime> {
    let mut parts = identity.split(':');
    let host = parts.next()?;
    let _pid = parts.next()?;
    let first: f64 = parts.next()?.parse().ok()?;
    let unix_seconds = match host {
        "darwin" => first + parts.next()?.parse::<f64>().ok()? / 1_000_000.0,
        "linux" => {
            let boot: f64 = linux_system_stat()?.lines().find_map(|line| line.strip_prefix("btime "))?.parse().ok()?;
            // The kernel reports process times to user space in ticks of 1/100 s.
            boot + first / 100.0
        }
        // 100 ns intervals since 1601-01-01.
        "windows" => first / 10_000_000.0 - 11_644_473_600.0,
        _ => return None,
    };
    Some(AndroidProcessStartTime::from_unix_seconds(unix_seconds))
}

#[async_trait]
impl<R: CommandRunner> AndroidProcessInspecting for SystemProcessInspector<R> {
    fn current(&self) -> AndroidProcessIdentity {
        let pid = i32::try_from(std::process::id()).unwrap_or(i32::MAX);
        AndroidProcessIdentity {
            pid,
            started_at: Self::start_time_of(pid).unwrap_or(AndroidProcessStartTime::DISTANT_PAST),
        }
    }

    #[cfg(target_os = "linux")]
    async fn listening_adb_server_pid(&self) -> Option<i32> {
        // Walks every process's descriptors, so not on the runtime's threads.
        let searched = tokio::task::spawn_blocking(|| crate::linux_listening_process::listening_process(5_037)).await;
        searched.unwrap_or_else(|error| {
            LOG.debug("The search for the adb server's process did not finish", &[("error", LogValue::error(&error))]);
            None
        })
    }

    #[cfg(windows)]
    async fn listening_adb_server_pid(&self) -> Option<i32> {
        match trail_host::process::listening_process(5_037) {
            Ok(process) => process.and_then(|process| i32::try_from(process).ok()),
            Err(error) => {
                LOG.debug("The adb server port could not be read", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    #[cfg(not(any(target_os = "linux", windows)))]
    async fn listening_adb_server_pid(&self) -> Option<i32> {
        let command = AndroidCommand::new("/usr/sbin/lsof", ["-nP", "-iTCP:5037", "-sTCP:LISTEN", "-t"]);
        match self.executor.run(command, Duration::from_secs(5)).await {
            // lsof exits 1 when nothing listens.
            Ok(result) => result.standard_output.lines().find_map(|line| line.parse().ok()),
            Err(error) => {
                LOG.debug("lsof could not read the adb server port", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    fn is_running(&self, process: &AndroidProcessIdentity) -> bool {
        Self::start_time_of(process.pid) == Some(process.started_at)
    }

    fn start_time(&self, pid: i32) -> Option<AndroidProcessStartTime> {
        Self::start_time_of(pid)
    }
}
