//! Darwin notifications posted inside a booted Simulator, as host signals: one resident
//! `xcrun simctl spawn <udid> notifyutil -w <name>…` per watch, no timer. notifyutil prints one
//! line per notification; terminating simctl ends the notifyutil it spawned in the guest
//! (verified on iOS 27.2).
//!
//! The power button posts `com.apple.springboard.hasBlankedScreen` ~185 ms later; Trail's own
//! biometric enrollment posts `com.apple.BiometricKit.enrollmentChanged`.

use std::process::{ExitStatus, Stdio};
use std::sync::Arc;

use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Child;
use tokio::sync::Notify;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::native;

pub struct IosSimulatorDarwinNotificationWatcher;

impl IosSimulatorDarwinNotificationWatcher {
    /// A signal per notification of any of `names`. The stream ends when the watch process exits
    /// (the device shut down); dropping it stops the process. It runs on the current Tokio
    /// runtime.
    pub fn changes(udid: &str, names: &[&str]) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        if names.is_empty() {
            sender.finish();
            return stream;
        }
        let mut arguments = vec!["simctl", "spawn", udid, "notifyutil"];
        for name in names {
            arguments.extend(["-w", name]);
        }
        let arguments: Vec<String> = arguments.into_iter().map(str::to_owned).collect();
        let stop = Arc::new(Notify::new());
        let terminated = Arc::clone(&stop);
        sender.on_termination(move |_| terminated.notify_one());
        tokio::spawn(watch(arguments, sender, stop));
        stream
    }
}

async fn watch(arguments: Vec<String>, sender: EventSender<()>, stop: Arc<Notify>) {
    let spawned = tokio::process::Command::new("/usr/bin/xcrun")
        .args(&arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(error) => {
            ended(&format!("spawn_{}", error.kind()));
            sender.finish();
            return;
        }
    };
    let exited = tokio::select! {
        status = follow(&mut child, &sender) => Some(status),
        () = stop.notified() => None,
    };
    match exited {
        Some(Ok(status)) => ended(&format!("exit_{}", status.code().unwrap_or(-1))),
        Some(Err(error)) => ended(&format!("wait_{}", error.kind())),
        None => terminate(child).await,
    }
    sender.finish();
}

async fn follow(child: &mut Child, sender: &EventSender<()>) -> std::io::Result<ExitStatus> {
    if let Some(output) = child.stdout.take() {
        let mut lines = BufReader::new(output).split(b'\n');
        while let Some(line) = lines.next_segment().await? {
            if !line.is_empty() {
                sender.send(());
            }
        }
    }
    child.wait().await
}

async fn terminate(mut child: Child) {
    if let Some(pid) = child.id()
        && let Err(error) = native::send_signal(pid, libc::SIGTERM)
    {
        LOG.debug("Could not stop a Darwin notification watch", &[("cause", LogValue::error(&error))]);
    }
    if let Err(error) = child.wait().await {
        LOG.debug("Could not wait for a Darwin notification watch", &[("cause", LogValue::error(&error))]);
    }
}

fn ended(reason: &str) {
    LOG.debug("Darwin notification watch ended", &[("reason", LogValue::private(reason))]);
}
