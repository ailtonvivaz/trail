//! One forward-only `adb logcat` subprocess, as a bounded stream of lines.

use std::process::Stdio;
use std::sync::Arc;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::sync::{Mutex, Notify};
use tokio::task::JoinHandle;
use trail_base::{
    Buffering, ThrowingEventSender, ThrowingEventStream, TrailError, TrailErrorCode, TrailResult, Yielded,
    throwing_event_stream,
};

use crate::command::{AndroidCommand, mdns_overrides};
use crate::log::{LOGS as LOG, error_field, private};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidLogSourceEvent {
    Line(String),
    Dropped { count: usize, reason: AndroidLogSourceDropReason },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidLogSourceDropReason {
    BufferOverflow,
    OversizedLine,
}

/// Stops the source: returns only after it has ended and its process is reaped.
#[async_trait]
pub trait AndroidLogSourceClosing: Send + Sync {
    async fn close(&self);
}

pub struct AndroidLogLineSource {
    pub events: ThrowingEventStream<AndroidLogSourceEvent, TrailError>,
    closer: Arc<dyn AndroidLogSourceClosing>,
}

impl AndroidLogLineSource {
    pub fn new(
        events: ThrowingEventStream<AndroidLogSourceEvent, TrailError>,
        closer: Arc<dyn AndroidLogSourceClosing>,
    ) -> Self {
        Self { events, closer }
    }

    pub fn closer(&self) -> Arc<dyn AndroidLogSourceClosing> {
        Arc::clone(&self.closer)
    }

    pub async fn close(&self) {
        self.closer.close().await;
    }
}

#[async_trait]
pub trait AndroidLogFollowing: Send + Sync {
    async fn open(
        &self,
        command: AndroidCommand,
        maximum_line_bytes: usize,
        buffer_capacity: usize,
    ) -> TrailResult<AndroidLogLineSource>;
}

/// Follows with a child process. Closing kills it and waits for it to be reaped.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidSubprocessLogFollower;

struct FollowTask {
    stop: Arc<Notify>,
    task: Mutex<Option<JoinHandle<()>>>,
}

#[async_trait]
impl AndroidLogSourceClosing for FollowTask {
    async fn close(&self) {
        // Held while waiting, so a second close returns only once the process is gone too.
        let mut task = self.task.lock().await;
        self.stop.notify_one();
        if let Some(running) = task.take()
            && let Err(error) = running.await
        {
            LOG.debug("android_logcat_follow_failed", &[error_field(&error)]);
        }
    }
}

#[async_trait]
impl AndroidLogFollowing for AndroidSubprocessLogFollower {
    async fn open(
        &self,
        command: AndroidCommand,
        maximum_line_bytes: usize,
        buffer_capacity: usize,
    ) -> TrailResult<AndroidLogLineSource> {
        if maximum_line_bytes == 0 || buffer_capacity == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Android log follow bounds must be positive.",
            ));
        }
        let (sender, events) = throwing_event_stream(Buffering::Oldest(buffer_capacity));
        let stop = Arc::new(Notify::new());
        let cancelled = Arc::clone(&stop);
        sender.on_termination(move |_| cancelled.notify_one());
        let stopped = Arc::clone(&stop);
        let task = tokio::spawn(follow(command, maximum_line_bytes, sender, stopped));
        Ok(AndroidLogLineSource::new(events, Arc::new(FollowTask { stop, task: Mutex::new(Some(task)) })))
    }
}

async fn follow(
    command: AndroidCommand,
    maximum_line_bytes: usize,
    sender: ThrowingEventSender<AndroidLogSourceEvent, TrailError>,
    stop: Arc<Notify>,
) {
    let mut emitter = AndroidLogSourceEmitter::new(sender);
    if let Some(key) = command.environment.keys().find(|key| key.is_empty() || key.contains(['=', '\0'])) {
        emitter.finish(Some(
            TrailError::new(TrailErrorCode::InvalidArgument, "An Android log subprocess environment key is invalid.")
                .detail("environmentKey", key),
        ));
        return;
    }
    let failed = |error: std::io::Error| {
        LOG.debug("android_logcat_follow_failed", &[error_field(&error)]);
        TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android log stream failed.")
            .retryable(true)
            .detail("causeType", error.kind().to_string())
    };
    let spawned = tokio::process::Command::new(&command.executable)
        .args(&command.arguments)
        .envs(mdns_overrides())
        .envs(&command.environment)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(error) => return emitter.finish(Some(failed(error))),
    };
    let (Some(mut standard_output), Some(standard_error)) = (child.stdout.take(), child.stderr.take()) else {
        return emitter.finish(Some(failed(std::io::Error::other("no output pipe"))));
    };
    let read = async {
        let mut framer = AndroidLogLineFramer::new(maximum_line_bytes);
        let mut chunk = [0u8; 8 * 1_024];
        let lines = async {
            loop {
                let count = standard_output.read(&mut chunk).await?;
                if count == 0 {
                    break;
                }
                for event in framer.consume(&chunk[..count]) {
                    emitter.emit(event);
                }
            }
            for event in framer.finish() {
                emitter.emit(event);
            }
            Ok::<_, std::io::Error>(())
        };
        let (lines, error_text) = tokio::join!(lines, capture_standard_error(standard_error, 64 * 1_024));
        lines?;
        Ok::<_, std::io::Error>((child.wait().await?, error_text?))
    };
    let outcome = tokio::select! {
        outcome = read => Some(outcome),
        () = stop.notified() => None,
    };
    match outcome {
        None => {
            if let Err(error) = child.kill().await {
                LOG.debug("android_logcat_follow_failed", &[error_field(&error)]);
            }
            emitter.finish(None);
        }
        Some(Err(error)) => emitter.finish(Some(failed(error))),
        Some(Ok((status, error_text))) => match status.code() {
            Some(0) => emitter.finish(None),
            Some(code) => {
                LOG.debug(
                    "android_logcat_follow_exited",
                    &[
                        ("exitCode", private(code)),
                        ("stderr", private(error_text.chars().take(4_096).collect::<String>())),
                    ],
                );
                emitter.finish(Some(
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The Android log stream exited unexpectedly.",
                    )
                    .retryable(true)
                    .detail("exitCode", code.to_string()),
                ));
            }
            None => {
                let signal = crate::command::signal(status);
                LOG.debug("android_logcat_follow_signaled", &[("signal", private(signal))]);
                emitter.finish(Some(
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The Android log stream was terminated unexpectedly.",
                    )
                    .retryable(true)
                    .detail("signal", signal.to_string()),
                ));
            }
        },
    }
}

/// The first `limit` bytes; the rest is read and thrown away so the process never blocks on it.
async fn capture_standard_error(mut source: impl AsyncRead + Unpin, limit: usize) -> std::io::Result<String> {
    let mut bytes = Vec::new();
    let mut chunk = [0u8; 4_096];
    loop {
        let count = source.read(&mut chunk).await?;
        if count == 0 {
            return Ok(String::from_utf8_lossy(&bytes).into_owned());
        }
        let room = limit.saturating_sub(bytes.len());
        bytes.extend_from_slice(&chunk[..count.min(room)]);
    }
}

/// Puts framed lines into the stream, counting what a full buffer refused and saying so as soon as
/// there is room.
pub struct AndroidLogSourceEmitter {
    sender: ThrowingEventSender<AndroidLogSourceEvent, TrailError>,
    pending_overflow_count: usize,
    terminated: bool,
}

impl AndroidLogSourceEmitter {
    pub fn new(sender: ThrowingEventSender<AndroidLogSourceEvent, TrailError>) -> Self {
        Self { sender, pending_overflow_count: 0, terminated: false }
    }

    pub fn emit(&mut self, event: FramedLine) {
        if self.terminated {
            return;
        }
        self.flush_pending_overflow();
        if self.terminated {
            return;
        }
        let event = match event {
            FramedLine::Line(line) => AndroidLogSourceEvent::Line(line),
            FramedLine::Oversized => {
                AndroidLogSourceEvent::Dropped { count: 1, reason: AndroidLogSourceDropReason::OversizedLine }
            }
        };
        match self.sender.send(event) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => self.pending_overflow_count = self.pending_overflow_count.saturating_add(1),
            Yielded::Terminated(_) => self.terminated = true,
        }
    }

    pub fn finish(&mut self, error: Option<TrailError>) {
        if self.terminated {
            return;
        }
        self.flush_pending_overflow();
        if self.terminated {
            return;
        }
        self.terminated = true;
        let error = error.or_else(|| {
            (self.pending_overflow_count > 0).then(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android log source overflow could not be delivered.",
                )
                .retryable(true)
            })
        });
        match error {
            Some(error) => self.sender.fail(error),
            None => self.sender.finish(),
        }
    }

    fn flush_pending_overflow(&mut self) {
        if self.pending_overflow_count == 0 {
            return;
        }
        let notice = AndroidLogSourceEvent::Dropped {
            count: self.pending_overflow_count,
            reason: AndroidLogSourceDropReason::BufferOverflow,
        };
        match self.sender.send(notice) {
            Yielded::Enqueued => self.pending_overflow_count = 0,
            Yielded::Dropped(_) => {}
            Yielded::Terminated(_) => self.terminated = true,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FramedLine {
    Line(String),
    Oversized,
}

/// Splits bytes into lines no longer than a bound; a longer one is reported, not delivered.
pub struct AndroidLogLineFramer {
    maximum_line_bytes: usize,
    pending: Vec<u8>,
    discarding_oversized_line: bool,
}

impl AndroidLogLineFramer {
    pub fn new(maximum_line_bytes: usize) -> Self {
        Self {
            maximum_line_bytes,
            pending: Vec::with_capacity(maximum_line_bytes.min(64 * 1_024)),
            discarding_oversized_line: false,
        }
    }

    pub fn consume(&mut self, bytes: &[u8]) -> Vec<FramedLine> {
        let mut events = Vec::new();
        for &byte in bytes {
            if self.discarding_oversized_line {
                if byte == b'\n' {
                    self.discarding_oversized_line = false;
                    events.push(FramedLine::Oversized);
                }
                continue;
            }
            if byte == b'\n' {
                if self.pending.last() == Some(&b'\r') {
                    self.pending.pop();
                }
                if !self.pending.is_empty() {
                    events.push(FramedLine::Line(String::from_utf8_lossy(&self.pending).into_owned()));
                }
                self.pending.clear();
                continue;
            }
            self.pending.push(byte);
            if self.pending.len() > self.maximum_line_bytes {
                // A CR one past the limit may still be the framing half of CRLF. Keep it
                // provisionally; the next byte either accepts it as framing (`\n`) or proves the
                // record oversized and enters discard mode.
                if self.pending.len() == self.maximum_line_bytes + 1 && byte == b'\r' {
                    continue;
                }
                self.pending.clear();
                self.discarding_oversized_line = true;
            }
        }
        events
    }

    pub fn finish(&mut self) -> Vec<FramedLine> {
        if std::mem::take(&mut self.discarding_oversized_line) {
            return vec![FramedLine::Oversized];
        }
        if self.pending.last() == Some(&b'\r') {
            self.pending.pop();
        }
        let pending = std::mem::take(&mut self.pending);
        if pending.is_empty() {
            Vec::new()
        } else {
            vec![FramedLine::Line(String::from_utf8_lossy(&pending).into_owned())]
        }
    }
}
