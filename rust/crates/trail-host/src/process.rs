//! Child processes: tool invocations (adb, emulator) with bounded output and deadlines, and
//! long-lived children that must not die with the daemon's terminal.

use std::ffi::{OsStr, OsString};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;
#[cfg(target_os = "linux")]
use trail_logging::{Area, LogValue, Logger};

#[cfg(target_os = "linux")]
static LOG: Logger = Logger::new(Area::Daemon, "process");

/// Output of a finished tool invocation.
#[derive(Debug, Clone)]
pub struct Output {
    pub status: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

impl Output {
    pub fn success(&self) -> bool {
        self.status == Some(0)
    }
    pub fn stdout_text(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }
    pub fn stderr_text(&self) -> String {
        String::from_utf8_lossy(&self.stderr).into_owned()
    }
}

/// Whether the process was started with `entry` (`NAME=value`) in its environment. False for a
/// process that is gone or belongs to someone else.
#[cfg(windows)]
pub fn environment_contains(process_id: u32, entry: &str) -> bool {
    use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
    let process_id = Pid::from_u32(process_id);
    let mut system = System::new();
    let what = ProcessRefreshKind::nothing().with_environ(UpdateKind::Always);
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[process_id]), true, what);
    system.process(process_id).is_some_and(|process| process.environ().iter().any(|known| known == entry))
}

/// Whether the process was started with `entry` (`NAME=value`) in its environment. False for a
/// process that is gone or belongs to someone else.
#[cfg(target_os = "linux")]
pub fn environment_contains(process_id: u32, entry: &str) -> bool {
    match std::fs::read(format!("/proc/{process_id}/environ")) {
        Ok(environment) => environment.split(|byte| *byte == 0).any(|known| known == entry.as_bytes()),
        Err(error) => {
            LOG.debug("Could not read a process's environment", &[("error", LogValue::error(&error))]);
            false
        }
    }
}

/// The process listening on the IPv4 TCP `port` of this computer.
#[cfg(windows)]
pub fn listening_process(port: u16) -> std::io::Result<Option<u32>> {
    trail_windows::listening_process(port)
}

#[derive(Debug, thiserror::Error)]
pub enum RunError {
    #[error("could not start {program}: {source}")]
    Spawn {
        program: String,
        #[source]
        source: std::io::Error,
    },
    #[error("{program} did not finish within {timeout:?}")]
    Timeout { program: String, timeout: Duration },
    #[error("{program} wrote more than {limit} bytes")]
    OutputTooLarge { program: String, limit: usize },
    #[error("reading {program} failed: {source}")]
    Io {
        program: String,
        #[source]
        source: std::io::Error,
    },
}

/// Runs `program` with `args` to completion, killing it at `timeout`, reading at most
/// `output_limit` bytes from each stream. The child inherits this process's environment.
pub async fn run<I, S>(program: &OsStr, args: I, timeout: Duration, output_limit: usize) -> Result<Output, RunError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    run_with_environment(program, args, &[], timeout, output_limit).await
}

/// [`run`] with `environment` set on top of the inherited environment.
pub async fn run_with_environment<I, S>(
    program: &OsStr,
    args: I,
    environment: &[(OsString, OsString)],
    timeout: Duration,
    output_limit: usize,
) -> Result<Output, RunError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let name = program.to_string_lossy().into_owned();
    let mut command = tokio::process::Command::new(program);
    command
        .args(args)
        .envs(environment.iter().map(|(key, value)| (key, value)))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = command.spawn().map_err(|source| RunError::Spawn { program: name.clone(), source })?;
    // Both streams were set to `piped` above, so the child always has them.
    let (Some(mut stdout), Some(mut stderr)) = (child.stdout.take(), child.stderr.take()) else {
        return Err(RunError::Io { program: name, source: std::io::Error::other("the child has no output pipes") });
    };
    let work = async {
        let mut out = Vec::new();
        let mut err = Vec::new();
        let limit = output_limit as u64 + 1;
        let mut out_reader = (&mut stdout).take(limit);
        let mut err_reader = (&mut stderr).take(limit);
        let (r1, r2) = tokio::join!(out_reader.read_to_end(&mut out), err_reader.read_to_end(&mut err));
        r1.and(r2).map_err(|source| RunError::Io { program: name.clone(), source })?;
        if out.len() > output_limit || err.len() > output_limit {
            return Err(RunError::OutputTooLarge { program: name.clone(), limit: output_limit });
        }
        let status = child.wait().await.map_err(|source| RunError::Io { program: name.clone(), source })?;
        Ok(Output { status: status.code(), stdout: out, stderr: err })
    };
    match tokio::time::timeout(timeout, work).await {
        Ok(result) => result,
        Err(_) => Err(RunError::Timeout { program: name, timeout }),
    }
}

/// Builds a command for a long-lived child in a process group of its own (on Windows, a new
/// process group), so a signal sent to the daemon's group, such as the terminal's Ctrl-C, does not
/// reach it. It stays in the daemon's session.
pub fn detached_command(program: &OsStr) -> std::process::Command {
    #[allow(unused_mut)]
    let mut command = std::process::Command::new(program);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        command.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        command.creation_flags(CREATE_NEW_PROCESS_GROUP);
    }
    command
}

/// Builds the command that starts `traild` for a client, to outlive it. On Windows it gets a console
/// of its own without a window, which the tools it runs share instead of each opening one, and none
/// of the client's own input and output. On Unix the daemon leaves the client's session by itself
/// ([`DaemonProcessDetachment`](crate::DaemonProcessDetachment)), which it could not do already
/// leading a process group.
pub fn daemon_command(program: &OsStr) -> std::io::Result<std::process::Command> {
    #[allow(unused_mut)]
    let mut command = std::process::Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        trail_windows::keep_standard_handles_from_children()?;
        command.creation_flags(CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW);
    }
    Ok(command)
}

/// The executable file name for `base` on this host (`adb` → `adb.exe` on Windows).
pub fn executable_name(base: &str) -> String {
    if cfg!(windows) { format!("{base}.exe") } else { base.to_string() }
}

/// Whether `path` is a file this host can run. Windows has no executable bit: a file is enough.
pub fn is_executable_file(path: &std::path::Path) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else { return false };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        metadata.is_file() && metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        metadata.is_file()
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[tokio::test]
    async fn runs_and_times_out() {
        let out = run(OsStr::new("/bin/echo"), ["hi"], Duration::from_secs(5), 1024).await.unwrap();
        assert!(out.success());
        assert_eq!(out.stdout_text(), "hi\n");
        let slow = run(OsStr::new("/bin/sleep"), ["5"], Duration::from_millis(100), 1024).await;
        assert!(matches!(slow, Err(RunError::Timeout { .. })));
    }

    #[tokio::test]
    async fn the_environment_reaches_the_child() {
        let environment = [(OsString::from("TRAIL_EXAMPLE"), OsString::from("Ada"))];
        let out = run_with_environment(
            OsStr::new("/usr/bin/printenv"),
            ["TRAIL_EXAMPLE"],
            &environment,
            Duration::from_secs(5),
            1024,
        )
        .await
        .unwrap();
        assert_eq!(out.stdout_text(), "Ada\n");
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use std::io::BufRead as _;

    use super::*;

    #[test]
    fn a_process_is_known_by_the_environment_it_was_started_with() {
        let mut command = detached_command(OsStr::new("cmd.exe"));
        command.args(["/d", "/c", "echo started& pause"]);
        command.env("TRAIL_EXAMPLE", "Ada").stdin(Stdio::piped()).stdout(Stdio::piped());
        let mut child = command.spawn().unwrap();
        // The environment moves while a process starts, and cannot be read then.
        let mut output = std::io::BufReader::new(child.stdout.take().unwrap());
        output.read_line(&mut String::new()).unwrap();
        assert!(environment_contains(child.id(), "TRAIL_EXAMPLE=Ada"));
        assert!(!environment_contains(child.id(), "TRAIL_EXAMPLE=Bob"));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!environment_contains(child.id(), "TRAIL_EXAMPLE=Ada"));
    }
}
