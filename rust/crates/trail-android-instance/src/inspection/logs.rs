//! Only complete android.util.Log records from the launched process are retained.
//! Launcher diagnostics and arbitrary stderr are never copied into a Trail log.
use std::{collections::VecDeque, sync::Arc, time::SystemTime};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::ChildStderr;
use tokio::sync::{Mutex, broadcast};
use tokio_util::sync::CancellationToken;
use trail_base::OwnedTask;
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogFollowProviderSubscription, LogSeverity, dates,
};
use trail_instance::app_logs::{LiveLogs, backfill};

const KEEP: usize = 256;
const LINE_LIMIT: u64 = 8 * 1024;

#[derive(Default)]
struct Buffer {
    lines: VecDeque<(SystemTime, LogEntry)>,
    overflow: u64,
}

pub(crate) struct Logs {
    history: Arc<Mutex<Buffer>>,
    events: broadcast::Sender<LogEntry>,
    _reader: OwnedTask<()>,
}

fn entry(text: &str, pid: u32, at: SystemTime) -> Option<LogEntry> {
    let (head, message) = text.strip_suffix('\n')?.trim_end_matches('\r').split_once(": ")?;
    let (level, tag) = head.split_once('/')?;
    let severity = match level {
        "V" => LogSeverity::Trace,
        "D" => LogSeverity::Debug,
        "I" => LogSeverity::Info,
        "W" => LogSeverity::Warning,
        "E" => LogSeverity::Error,
        "A" | "F" => LogSeverity::Critical,
        _ => return None,
    };
    if tag.is_empty()
        || tag.len() > 256
        || tag.contains(['/', '\\'])
        || text.trim_end().chars().any(|c| c.is_control() && c != '\t')
    {
        return None;
    }
    let mut entry = LogEntry::new(text.trim_end(), severity, message);
    entry.process_id = Some(i64::from(pid));
    entry.source_timestamp = Some(dates::format(at));
    entry.source_level = Some(level.into());
    entry.tag = Some(tag.into());
    Some(entry)
}

impl Logs {
    pub fn start(pipe: ChildStderr, pid: u32) -> Self {
        let history = Arc::new(Mutex::new(Buffer::default()));
        let (events, _) = broadcast::channel(KEEP);
        let writer = history.clone();
        let output = events.clone();
        let reader = OwnedTask::spawn(async move {
            let mut lines = BufReader::new(pipe);
            let mut buffer = Vec::new();
            let mut oversized = false;
            loop {
                buffer.clear();
                match (&mut lines).take(LINE_LIMIT + 1).read_until(b'\n', &mut buffer).await {
                    Ok(0) => break,
                    Err(_) => {
                        crate::LOG.debug("Android app log pipe closed while reading", &[]);
                        break;
                    }
                    Ok(_) => {}
                }
                if buffer.last() != Some(&b'\n') {
                    oversized = true;
                    continue;
                }
                if std::mem::take(&mut oversized) || buffer.len() as u64 > LINE_LIMIT {
                    continue;
                }
                let at = SystemTime::now();
                let Some(line) = std::str::from_utf8(&buffer).ok().and_then(|s| entry(s, pid, at)) else { continue };
                let mut state = writer.lock().await;
                if state.lines.len() == KEEP {
                    state.lines.pop_front();
                    state.overflow = state.overflow.saturating_add(1);
                }
                state.lines.push_back((at, line.clone()));
                if output.receiver_count() > 0 && output.send(line).is_err() {
                    crate::LOG.debug("Android log listener left before delivery", &[]);
                }
            }
        });
        Self { history, events, _reader: reader }
    }

    pub async fn read(&self, request: &LogBackfillRequest) -> LogBackfillProviderPayload {
        let history = self.history.lock().await;
        let first = history.lines.front().map(|(time, _)| *time);
        backfill(request, history.lines.iter().cloned(), first, history.overflow)
    }

    pub fn follow(&self, ended: CancellationToken) -> LogFollowProviderSubscription {
        use broadcast::error::RecvError;
        let mut receiver = self.events.subscribe();
        LiveLogs::subscribe(move |mut sink| async move {
            loop {
                tokio::select! {
                    biased;
                    _ = ended.cancelled() => break,
                    line = receiver.recv() => match line {
                        Ok(entry) => sink.send(entry),
                        Err(RecvError::Lagged(count)) => sink.dropped(count),
                        Err(RecvError::Closed) => break,
                    }
                }
            }
            Ok(())
        })
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn launcher_output_and_partial_lines_do_not_enter_app_logs() {
        let parse = |text| entry(text, 123, SystemTime::UNIX_EPOCH);
        assert!(parse("[runtime] data at /tmp/example\n").is_none());
        assert!(parse("Unexpected: E/Tag: not an event\n").is_none());
        assert!(parse("W/Example: partial").is_none());
        let line = parse("W/Example: one: two\n").unwrap();
        assert_eq!(line.tag.as_deref(), Some("Example"));
        assert_eq!(line.message, "one: two");
        assert_eq!(line.severity, LogSeverity::Warning);
    }
}
