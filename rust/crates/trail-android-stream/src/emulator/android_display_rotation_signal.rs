//! How the Emulator's host frame relates to the interface the guest draws, and when that may change.
//!
//! The Emulator composes the panel's native buffer and turns it by the PHYSICAL rotation only (the
//! way the device is held: `Image.format.rotation`). The guest draws its interface into that native
//! buffer turned by its own display rotation (`Surface.ROTATION_*`), which can differ: an app that
//! forces landscape on a device held upright arrives as a portrait frame with the interface lying on
//! its side. Both measured on Emulator 37.2 (API 36).

use std::path::PathBuf;
use std::process::Stdio;

use async_trait::async_trait;
use tokio::io::{AsyncBufReadExt, BufReader, Lines};
use tokio::process::{Child, ChildStdout};
use trail_android::command::{AndroidCommand, mdns_overrides};
use trail_android_control::AndroidEmulatorScreenRotation;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_stream::SpawnLedger;

pub struct AndroidEmulatorFrameRotation;

impl AndroidEmulatorFrameRotation {
    /// Clockwise quarter turns the Emulator applied to the native buffer: one `emu rotate` turns
    /// the panel's top to the frame's right (`reverseLandscape`).
    pub fn clockwise_turns(rotation: AndroidEmulatorScreenRotation) -> i64 {
        match rotation {
            AndroidEmulatorScreenRotation::Portrait => 0,
            AndroidEmulatorScreenRotation::ReverseLandscape => 1,
            AndroidEmulatorScreenRotation::ReversePortrait => 2,
            AndroidEmulatorScreenRotation::Landscape => 3,
        }
    }

    /// Clockwise quarter turns that bring a host frame upright in the interface's orientation.
    /// `Surface.ROTATION_90` draws the interface a quarter turn clockwise on the native buffer, so
    /// the native buffer comes upright with `(4 - surface_rotation)` clockwise turns; the frame was
    /// already turned by the physical rotation.
    pub fn upright_turns(rotation: AndroidEmulatorScreenRotation, surface_rotation: i64) -> i64 {
        let content = (4 - surface_rotation % 4) % 4;
        ((content - Self::clockwise_turns(rotation)) % 4 + 4) % 4
    }
}

/// An open stream of configuration changes.
#[async_trait]
pub trait AndroidDisplayRotationChanges: Send {
    /// Waits for the next change; `None` when the source ended.
    async fn next(&mut self) -> TrailResult<Option<()>>;
    /// Ends the source and waits for what it owns to be gone.
    async fn close(&mut self);
}

/// Tells when the interface may have rotated: every global configuration change the guest logs
/// (`configuration_changed` in the `events` buffer: rotation, but also locale, dark mode, font
/// scale). The Android system pushes it, so a quiet screen costs nothing, and it needs no Runner (a
/// locked device and the boot animation have one too). The consumer re-reads the rotation on each.
#[async_trait]
pub trait AndroidDisplayRotationSignaling: Send + Sync {
    /// Yields once per configuration change (and once at open: the log's newest entry), until
    /// closed. Ends with an error when the log stream dies.
    async fn changes(&self) -> TrailResult<Box<dyn AndroidDisplayRotationChanges>>;
}

#[derive(Debug, Clone)]
pub struct AndroidLogcatDisplayRotationSignal {
    pub adb_path: PathBuf,
    pub serial: String,
}

impl AndroidLogcatDisplayRotationSignal {
    pub fn new(adb_path: impl Into<PathBuf>, serial: impl Into<String>) -> Self {
        Self { adb_path: adb_path.into(), serial: serial.into() }
    }

    /// `-T 1` starts at the newest entry instead of replaying the buffer; only the
    /// `configuration_changed` tag passes.
    pub fn command(&self) -> AndroidCommand {
        AndroidCommand::new(
            self.adb_path.clone(),
            [
                "-s",
                self.serial.as_str(),
                "logcat",
                "-b",
                "events",
                "-v",
                "brief",
                "-T",
                "1",
                "configuration_changed:I",
                "*:S",
            ],
        )
    }
}

struct LogcatChanges {
    child: Child,
    lines: Lines<BufReader<ChildStdout>>,
}

fn log_failure(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android log stream failed.")
        .retryable(true)
        .detail("cause", cause.to_string())
}

#[async_trait]
impl AndroidDisplayRotationSignaling for AndroidLogcatDisplayRotationSignal {
    async fn changes(&self) -> TrailResult<Box<dyn AndroidDisplayRotationChanges>> {
        let command = self.command();
        SpawnLedger::shared().record_start(&command.executable.to_string_lossy(), &command.arguments);
        let mut child = tokio::process::Command::new(&command.executable)
            .args(&command.arguments)
            .envs(mdns_overrides())
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(log_failure)?;
        let stdout = child.stdout.take().ok_or_else(|| log_failure("no standard output pipe"))?;
        Ok(Box::new(LogcatChanges { child, lines: BufReader::new(stdout).lines() }))
    }
}

#[async_trait]
impl AndroidDisplayRotationChanges for LogcatChanges {
    async fn next(&mut self) -> TrailResult<Option<()>> {
        Ok(self.lines.next_line().await.map_err(log_failure)?.map(|_| ()))
    }

    async fn close(&mut self) {
        // The process may have exited already; either way it is reaped here.
        if let Err(error) = self.child.kill().await {
            trail_android::log::STREAM.debug(
                "android_emulator_rotation_signal_close_failed",
                &[("cause", trail_logging::LogValue::private(error))],
            );
        }
    }
}
