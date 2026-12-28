use super::Inner;
use crate::Active;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, SystemTime};
use trail_base::TrailResult;
use trail_diagnostics::{
    LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogFollowProviderSubscription, LogSeverity, dates,
};
use trail_instance::{
    app_logs::{LiveLogs, backfill},
    invalid_reply,
};

#[derive(Deserialize)]
struct Page {
    partial: bool,
    newest: u64,
    next: u64,
    more: bool,
    entries: Vec<Event>,
}

#[derive(Deserialize)]
struct Event {
    id: u64,
    elapsed_ms: u64,
    source: String,
    level: String,
    event: String,
}

impl Event {
    fn entry(&self, start: SystemTime, app: &str) -> TrailResult<(SystemTime, LogEntry)> {
        let level = match self.level.as_str() {
            "fault" => LogSeverity::Critical,
            "error" => LogSeverity::Error,
            "warning" => LogSeverity::Warning,
            "info" => LogSeverity::Info,
            "debug" => LogSeverity::Debug,
            _ => return Err(invalid_reply("diagnostic_level")),
        };
        match (self.source.as_str(), self.event.as_str()) {
            (
                "agent",
                "installed" | "main_ready" | "became_active" | "entered_background" | "memory_warning" | "main_stalled"
                | "main_recovered",
            )
            | (
                "app",
                "ready"
                | "action"
                | "network_started"
                | "network_completed"
                | "network_retry"
                | "network_failed"
                | "storage_read"
                | "storage_write"
                | "validation_failed"
                | "render_completed"
                | "operation_cancelled"
                | "failure",
            ) => {}
            _ => return Err(invalid_reply("diagnostic_code")),
        }
        let date = start
            .checked_add(Duration::from_millis(self.elapsed_ms))
            .ok_or_else(|| invalid_reply("diagnostic_time"))?;
        let raw = format!("{} [{}] {}", self.level, self.source, self.event);
        let mut entry = LogEntry::new(raw, level, &self.event);
        entry.tag = Some(self.source.clone());
        entry.source_level = Some(self.level.clone());
        entry.source_timestamp = Some(dates::format(date));
        entry.process = Some(app.to_owned());
        Ok((date, entry))
    }
}

impl Inner {
    async fn log_page(&self, after: u64) -> TrailResult<Page> {
        let reply = self.exchange("diagnostic_logs", "", json!({"after":after,"limit":64})).await?;
        let page: Page = serde_json::from_value(reply.value).map_err(|_| invalid_reply("diagnostic_log"))?;
        if !page.partial
            || page.entries.len() > 64
            || page.next < after
            || page.next > page.newest
            || (page.more && (page.entries.is_empty() || page.next == after))
            || page.entries.first().is_some_and(|e| e.id <= after)
            || page.entries.last().is_some_and(|e| e.id > page.next)
            || page.entries.windows(2).any(|pair| pair[0].id >= pair[1].id)
        {
            return Err(invalid_reply("diagnostic_cursor"));
        }
        Ok(page)
    }

    async fn log_origin(&self) -> TrailResult<SystemTime> {
        let elapsed = self.reading().await?.elapsed_ms;
        SystemTime::now().checked_sub(Duration::from_millis(elapsed)).ok_or_else(|| invalid_reply("diagnostic_time"))
    }
}

pub(super) async fn read(inner: &Inner, request: &LogBackfillRequest) -> TrailResult<LogBackfillProviderPayload> {
    let origin = inner.log_origin().await?;
    let mut entries = Vec::new();
    let mut after = 0;
    let mut last = None;
    let mut missed: u64 = 0;
    // Freeze the upper bound. A busy app can keep logging faster than a client can read.
    for _ in 0..4 {
        let page = inner.log_page(after).await?;
        let ceiling = *last.get_or_insert(page.newest);
        for event in page.entries.iter().take_while(|item| item.id <= ceiling) {
            if after > 0 {
                missed = missed.saturating_add(event.id.saturating_sub(after + 1));
            }
            entries.push(event.entry(origin, &inner.app)?);
            after = event.id;
        }
        if !page.more || page.next >= ceiling {
            break;
        }
        after = page.next;
    }
    let since = entries.first().map(|(date, _)| *date);
    Ok(backfill(request, entries, since, missed))
}

pub(super) async fn follow(active: &Arc<Active>) -> TrailResult<LogFollowProviderSubscription> {
    let inner = active.current.read().await;
    let mut target = inner.lease.target.clone();
    let mut after = inner.log_page(0).await?.newest;
    let mut origin = inner.log_origin().await?;
    let clock = inner.lease.clock.clone();
    let ended = active.ended.clone();
    let weak = Arc::downgrade(active);
    Ok(LiveLogs::subscribe(move |mut sink| async move {
        let mut more = false;
        loop {
            if !more {
                tokio::select! {
                    biased;
                    _ = ended.cancelled() => break,
                    _ = clock.sleep_for(Duration::from_millis(400)) => {}
                }
            }
            let Some(run) = weak.upgrade() else { break };
            let inner = run.current.read().await;
            if inner.lease.target != target {
                target = inner.lease.target.clone();
                after = 0;
                origin = inner.log_origin().await?;
            }
            let page = inner.log_page(after).await?;
            for event in &page.entries {
                sink.dropped(event.id.saturating_sub(after + 1));
                sink.send(event.entry(origin, &inner.app)?.1);
                after = event.id;
            }
            after = page.next;
            more = page.more;
        }
        Ok(())
    }))
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn only_structured_process_events_reach_the_log_stream() {
        let mut e = Event {
            id: 1,
            elapsed_ms: 1510,
            source: "app".into(),
            level: "warning".into(),
            event: "network_retry".into(),
        };
        let (_, entry) = e.entry(SystemTime::UNIX_EPOCH, "com.example.app").unwrap();
        assert_eq!(entry.message, "network_retry");
        assert_eq!(entry.source_timestamp.as_deref(), Some("1970-01-01T00:00:01.510Z"));
        e.event = "main_ready".into();
        assert!(e.entry(SystemTime::UNIX_EPOCH, "com.example.app").is_err());
        e.source = "agent".into();
        assert!(e.entry(SystemTime::UNIX_EPOCH, "com.example.app").is_ok());
        e.event = "unrecognized".into();
        assert!(e.entry(SystemTime::UNIX_EPOCH, "com.example.app").is_err());
    }
}
