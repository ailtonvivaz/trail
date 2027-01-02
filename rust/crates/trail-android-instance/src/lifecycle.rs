//! The cold launcher execs the runtime in place. Record the child before releasing the
//! launch gate. A running instance is forced to exit through that live Child handle. One left by a
//! lost daemon is forced by PID only right after its recorded start identity matched again.
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

use tokio::io::AsyncWriteExt;
use tokio::process::{Child, Command};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_host::identity::{self, IdentityEvidence};
use trail_instance::{LaunchOptions, cleanup_required, disconnected, invalid_reply};
use trail_logging::LogValue;

use crate::channel::Channel;
use crate::storage::{Journal, Package, Process, unavailable};
use crate::{LOG, surface};

const PROBE: Duration = Duration::from_millis(80);
const STOP: Duration = Duration::from_secs(4);
/// How long an abandoned app has to close by itself.
const QUIT: Duration = Duration::from_secs(8);

pub(crate) fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Opening the app instance was cancelled.")
}

fn launch_error() -> TrailError {
    TrailError::new(
        TrailErrorCode::RunnerUnavailable,
        "The Android app instance stopped during launch. Check the APK and the installed apksim package.",
    )
    .detail("reason", "android_launch_failed")
}

pub(crate) const DATA_SLOT: &str = if cfg!(target_os = "macos") { "beam-0" } else { "default" };

/// Only the Mac has the profile that closes the host's files and ports to a connected app.
pub(crate) fn offline(options: LaunchOptions) -> bool {
    options.offline.unwrap_or(false) || !cfg!(target_os = "macos")
}

fn isolate_network(cmd: &mut Command, options: LaunchOptions) {
    if offline(options) {
        cmd.arg("--no-network");
    }
    if cfg!(target_os = "macos") {
        // The ordinary profile permits connections to every localhost port, even offline.
        // This stricter one denies those, except for a single port the caller chose, and keeps
        // the host's files out of reach. A connected app must never run without it.
        cmd.env("APKSIM_BEAM_SANDBOX", "1").args(["--data-slots", "beam", "--no-autofill"]);
        if let Some(port) = options.loopback_port {
            cmd.env("APKSIM_BEAM_LOOPBACK", port.get().to_string());
        }
    }
}

fn launch_command(package: &Package, journal: &Journal, options: LaunchOptions) -> Command {
    // A lost parent closes stdin before the gate. Paths are positional arguments only.
    // No time limit: an instance lasts until it is discarded, and the journal finds one a lost daemon left.
    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", r#"read -r ready && [ "$ready" = go ] && exec "$@""#, "trail"]).arg(&package.binary).env_clear();
    isolate_network(&mut cmd, options);
    if options.foldable {
        cmd.args(["--device", super::fold::PROFILE]);
    }
    cmd.args([
        "--no-defaults",
        "--headless",
        "--network-inspect",
        "--camera",
        "fake",
        "--audio",
        "mute",
        "--max-fps",
        &trail_instance::Drawing::UNWATCHED.to_string(),
        "--control",
        "auto",
        "--control-bind",
        "127.0.0.1",
        "--control-token-file",
    ])
    .arg(journal.token_file())
    .arg(journal.build_file())
    .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
    // A virtual output preserves AudioTrack timing without opening a host audio device.
    // The monitor and a recording can attach independently on their own streams.
    .env("JAVA_TOOL_OPTIONS", "-Dapksim.virtualAudio=true")
    .env("APKSIM_LOGCAT", "1")
    .env("APKSIM_HOME", journal.root.join("state"))
    .env("APKSIM_STANDBY", "0")
    .env("APKSIM_STANDBY_REFILL", "0")
    .env("APKSIM_APK_AOT", "0")
    .env("APKSIM_NO_PIN", "1")
    .env("APKSIM_NO_TRAIN", "1")
    .env("APKSIM_NO_CORE", "1")
    .current_dir(&journal.root)
    .stdin(Stdio::piped())
    .stdout(Stdio::null())
    .stderr(Stdio::piped())
    .kill_on_drop(true);
    // The engine's host sandbox uses the real home to protect user files.
    for key in ["HOME", "LANG", "TMPDIR", "USER"] {
        if let Some(value) = std::env::var_os(key) {
            cmd.env(key, value);
        }
    }
    cmd
}

pub(crate) async fn connect(journal: &Journal, port: u16) -> TrailResult<Channel> {
    let process = journal.process()?;
    if identity::evidence(process.pid, &process.start) != IdentityEvidence::Matching {
        return Err(disconnected());
    }
    let mut channel = Channel::authenticate(port, &journal.record.token).await?;
    let stats = channel.command("stats").await?;
    if surface::field(&stats, "pid")? != process.pid.to_string()
        || identity::evidence(process.pid, &process.start) != IdentityEvidence::Matching
    {
        return Err(invalid_reply("android_process_changed"));
    }
    Ok(channel)
}

pub(crate) struct Running {
    pub journal: Journal,
    pub logs: crate::inspection::logs::Logs,
    pub ended: CancellationToken,
    force: CancellationToken,
}

impl Drop for Running {
    fn drop(&mut self) {
        self.force.cancel();
    }
}

impl Running {
    pub async fn launch(package: &Package, mut journal: Journal, options: LaunchOptions) -> TrailResult<Self> {
        let mut child = launch_command(package, &journal, options).spawn().map_err(|_| unavailable())?;
        let pid = child.id().ok_or_else(launch_error)?;
        let logs = crate::inspection::logs::Logs::start(child.stderr.take().ok_or_else(launch_error)?, pid);
        let start = async {
            let start = identity::process_start_identity(pid).ok_or_else(launch_error)?;
            journal.record.process = Some(Process { pid, start });
            journal.persist()?;
            let mut gate = child.stdin.take().ok_or_else(launch_error)?;
            gate.write_all(b"go\n").await.map_err(|_| launch_error())
        }
        .await;
        if let Err(error) = start {
            drop(child.stdin.take());
            timeout(STOP, child.wait()).await.map_err(|_| cleanup_required())?.map_err(|_| cleanup_required())?;
            return Err(error);
        }
        let running = Self { journal, logs, ended: CancellationToken::new(), force: CancellationToken::new() };
        tokio::spawn(watch(child, running.force.clone(), running.ended.clone()));
        Ok(running)
    }

    pub async fn ready(&self, clock: SharedClock, cancel: &CancellationToken) -> TrailResult<(u16, Channel)> {
        let until = monotonic_deadline(Duration::from_secs(100), clock.now());
        let wait = async {
            while clock.now() < until {
                if let Some(port) = self.journal.port()? {
                    return Ok((port, connect(&self.journal, port).await?));
                }
                clock.sleep_for(PROBE).await;
            }
            Err(launch_error())
        };
        tokio::select! {
            biased;
            _ = cancel.cancelled()=>Err(cancelled()),
            _ = self.ended.cancelled()=>Err(launch_error()),
            result=wait=>result,
        }
    }

    pub async fn discard(&self) -> TrailResult<()> {
        if !self.ended.is_cancelled() {
            let quit = async {
                if let Some(port) = self.journal.port()? {
                    connect(&self.journal, port).await?.quit().await?;
                    self.ended.cancelled().await;
                }
                Ok::<(), TrailError>(())
            };
            match timeout(STOP, quit).await {
                Ok(Ok(())) => {}
                Ok(Err(error)) => {
                    LOG.debug("Android quit was not acknowledged", &[("error.code", LogValue::public(error.code))])
                }
                Err(_) => LOG.debug("Android quit exceeded its deadline", &[]),
            }
            if !self.ended.is_cancelled() {
                self.force.cancel();
                timeout(STOP, self.ended.cancelled()).await.map_err(|_| cleanup_required())?;
            }
        }
        clear(self.journal.clone()).await
    }
}

async fn watch(mut child: Child, force: CancellationToken, ended: CancellationToken) {
    let result = tokio::select! {
        status=child.wait()=>status,
        _=force.cancelled()=>{
            if let Err(error)=child.start_kill(){
                LOG.debug("Android child could not be stopped",&[("errno",LogValue::public(error.raw_os_error()))]);
            }
            child.wait().await
        }
    };
    match result {
        Ok(_) => ended.cancel(),
        Err(error) => {
            LOG.debug("Could not observe Android child exit", &[("errno", LogValue::public(error.raw_os_error()))])
        }
    }
}

pub(crate) async fn clear(journal: Journal) -> TrailResult<()> {
    tokio::task::spawn_blocking(move || journal.clear()).await.map_err(|_| cleanup_required())?
}

pub(crate) async fn recover(file: PathBuf, clock: SharedClock) -> TrailResult<()> {
    let Some(journal) = Journal::load(file)? else {
        return Ok(());
    };
    if journal.record.process.is_some() {
        stop_abandoned(&journal, &clock).await?;
    }
    clear(journal).await
}

/// Ends the app a lost daemon left running.
async fn stop_abandoned(journal: &Journal, clock: &SharedClock) -> TrailResult<()> {
    let Some(process) = &journal.record.process else { return Ok(()) };
    // An app that answers closes by itself. One that is stuck, or whose control is gone, must
    // not keep its memory and its data until the Mac restarts.
    let mut quitting = std::pin::pin!(ask_to_quit(journal, clock));
    let deadline = monotonic_deadline(QUIT, clock.now());
    let mut asked = false;
    while alive(process)? && clock.now() < deadline {
        tokio::select! {
            biased;
            () = &mut quitting, if !asked => asked = true,
            () = clock.sleep_for(PROBE) => {}
        }
    }
    if !alive(process)? {
        return Ok(());
    }
    LOG.debug("Forcing an abandoned Android app instance to exit", &[]);
    force_exit(process)?;
    let deadline = monotonic_deadline(STOP, clock.now());
    while alive(process)? {
        if clock.now() >= deadline {
            return Err(cleanup_required());
        }
        clock.sleep_for(PROBE).await;
    }
    Ok(())
}

/// Whether the recorded process still runs. One that cannot be identified is left alone.
fn alive(process: &Process) -> TrailResult<bool> {
    match identity::evidence(process.pid, &process.start) {
        IdentityEvidence::Matching => Ok(true),
        IdentityEvidence::MismatchProven => Ok(false),
        IdentityEvidence::Indeterminate(_) => Err(cleanup_required()),
    }
}

/// Waits for the app's control port and asks once. A refusal only means that the exit is forced.
async fn ask_to_quit(journal: &Journal, clock: &SharedClock) {
    let quit = async {
        let port = loop {
            match journal.port()? {
                Some(port) => break port,
                None => clock.sleep_for(PROBE).await,
            }
        };
        connect(journal, port).await?.quit().await
    };
    if let Err(error) = quit.await {
        LOG.debug("An abandoned Android app instance did not quit", &[("error.code", LogValue::public(error.code))]);
    }
}

fn force_exit(process: &Process) -> TrailResult<()> {
    use rustix::process::{Pid, Signal, kill_process};
    let pid = i32::try_from(process.pid).ok().and_then(Pid::from_raw).ok_or_else(cleanup_required)?;
    // The PID may belong to another program by now: look again right before the signal.
    if !alive(process)? {
        return Ok(());
    }
    match kill_process(pid, Signal::KILL) {
        Ok(()) | Err(rustix::io::Errno::SRCH) => Ok(()),
        Err(error) => {
            LOG.debug(
                "An abandoned Android app instance could not be stopped",
                &[("errno", LogValue::public(error.raw_os_error()))],
            );
            Err(cleanup_required())
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod instance_tests {
    use super::*;
    use std::sync::Arc;

    /// An app that never answers: a program of this test, whose control port is not a file.
    fn stuck(start: impl FnOnce(u32) -> String) -> (tempfile::TempDir, std::process::Child, Journal) {
        let root = tempfile::tempdir().unwrap();
        let child = std::process::Command::new("/bin/sleep").arg("600").spawn().unwrap();
        let pid = child.id();
        std::fs::create_dir_all(root.path().join(format!("state/tmp/{pid}/control.port"))).unwrap();
        let record = serde_json::from_value(serde_json::json!({
            "name": "a".repeat(32), "root": root.path(), "token": "b".repeat(64), "volume": 0, "inode": 1,
            "process": {"pid": pid, "start": start(pid)}
        }))
        .unwrap();
        let journal = Journal { path: root.path().join("owner.json"), root: root.path().to_owned(), record };
        (root, child, journal)
    }

    #[tokio::test]
    async fn a_stuck_app_of_a_lost_daemon_is_forced_to_exit_after_its_time_to_close() {
        use std::os::unix::process::ExitStatusExt;

        let (_root, mut child, journal) = stuck(|pid| identity::process_start_identity(pid).unwrap());
        let clock = Arc::new(trail_base::testing::FakeRuntimeClock::new(1));
        let shared: SharedClock = clock.clone();
        let mut stopping = tokio::spawn(async move { stop_abandoned(&journal, &shared).await });
        clock.wait_for_pending_sleeps(1).await;
        assert!(child.try_wait().unwrap().is_none());
        clock.advance_by(QUIT.as_nanos() as u64);
        let status = tokio::task::spawn_blocking(move || child.wait()).await.unwrap().unwrap();
        assert_eq!(status.signal(), Some(9));
        // It may have looked once before the process was gone.
        let result = loop {
            tokio::select! {
                biased;
                result = &mut stopping => break result.unwrap(),
                () = clock.wait_for_pending_sleeps(1) => clock.advance_by(PROBE.as_nanos() as u64),
            }
        };
        result.unwrap();
    }

    #[tokio::test]
    async fn an_app_that_exited_and_was_not_collected_yet_counts_as_stopped() {
        let (_root, mut child, journal) = stuck(|pid| identity::process_start_identity(pid).unwrap());
        let pid = child.id();
        let start = identity::process_start_identity(pid).unwrap();
        child.kill().unwrap();
        // This test is the parent and collects it only at the end.
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while identity::evidence(pid, &start) == IdentityEvidence::Matching && std::time::Instant::now() < deadline {
            std::thread::yield_now();
        }
        let clock: SharedClock = Arc::new(trail_base::testing::FakeRuntimeClock::new(1));
        let result = stop_abandoned(&journal, &clock).await;
        child.wait().unwrap();
        result.unwrap();
    }

    #[tokio::test]
    async fn a_process_that_only_reuses_the_number_is_never_stopped() {
        let (_root, mut child, journal) = stuck(|_| "another start".to_owned());
        let clock: SharedClock = Arc::new(trail_base::testing::FakeRuntimeClock::new(1));
        stop_abandoned(&journal, &clock).await.unwrap();
        assert!(child.try_wait().unwrap().is_none());
        child.kill().unwrap();
        child.wait().unwrap();
    }

    #[test]
    fn an_instance_has_no_time_limit() {
        let root = PathBuf::from("/Users/dev/instance");
        let record = serde_json::from_value(serde_json::json!({
            "name": "a".repeat(32), "root": &root, "token": "b".repeat(64), "volume": 0, "inode": 1, "process": null
        }))
        .unwrap();
        let journal = Journal { path: root.join("owner.json"), root, record };
        let cmd = launch_command(&Package::pinned("/opt/apksim/apksim".into()), &journal, LaunchOptions::default());
        let args: Vec<_> = cmd.as_std().get_args().collect();
        assert!(args.iter().any(|arg| *arg == "--headless"));
        assert!(!args.iter().any(|arg| *arg == "--timeout"));
    }

    #[test]
    fn a_launch_stays_isolated_and_never_opens_an_implicit_local_port() {
        for (offline, port) in
            [true, false].into_iter().flat_map(|offline| [None, std::num::NonZeroU16::new(4455)].map(|p| (offline, p)))
        {
            let mut cmd = Command::new("app");
            cmd.env_clear();
            isolate_network(
                &mut cmd,
                LaunchOptions { loopback_port: port, offline: Some(offline), ..Default::default() },
            );
            let env: std::collections::BTreeMap<_, _> =
                cmd.as_std().get_envs().map(|(k, v)| (k.to_str().unwrap(), v.unwrap().to_str().unwrap())).collect();
            let args: Vec<_> = cmd.as_std().get_args().collect();
            assert_eq!(args.iter().any(|arg| *arg == "--no-network"), offline);
            assert!(args.windows(2).any(|pair| pair[0] == "--data-slots" && pair[1] == "beam"));
            assert_eq!(env["APKSIM_BEAM_SANDBOX"], "1");
            assert_eq!(env.get("APKSIM_BEAM_LOOPBACK").copied(), port.map(|_| "4455"));
        }
    }
}
