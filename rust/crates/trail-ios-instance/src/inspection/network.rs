//! Completed loopback HTTP tasks. No URL or arbitrary payload leaves this engine.
use crate::{Active, Inner};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    sync::Arc,
    time::{Duration, SystemTime},
};
use trail_base::TrailResult;
use trail_instance::{
    invalid_reply,
    traffic::{Exchange, Message},
};
use trail_tools::{AppTrafficReader, AppTrafficSink};

#[derive(Deserialize)]
struct Page {
    partial: bool,
    more: bool,
    next: u64,
    entries: Vec<Summary>,
}

#[derive(PartialEq, Eq, Deserialize)]
struct Summary {
    id: u64,
    elapsed_ms: u64,
    duration_ms: u64,
    method: String,
    status: u16,
    failed: bool,
    request_bytes: i64,
    response_bytes: i64,
}

fn part(detail: &Value, size: i64) -> TrailResult<Message> {
    let mut message = Message { byte_count: Some(size), ..Default::default() };
    if detail.is_null() {
        return Ok(message);
    }
    let headers = &detail["headers"];
    let content_type = headers["content_type"].as_str();
    if let Some(kind @ ("application/json" | "text/plain" | "application/octet-stream")) = content_type {
        message.headers.insert("content-type".into(), vec![kind.to_string()]);
    }
    if let Some(encoding @ ("gzip" | "deflate" | "br" | "identity")) = headers["content_encoding"].as_str() {
        message.headers.insert("content-encoding".into(), vec![encoding.to_string()]);
    }
    if let Some(state) = detail["preview"]["state"].as_str() {
        if content_type != Some("application/json")
            || headers["content_encoding"] != "identity"
            || !matches!(state, "ready" | "pending" | "approved" | "declined" | "expired" | "ok" | "error")
        {
            return Err(invalid_reply("network_preview"));
        }
        let projected = json!({"state":state}).to_string().into_bytes();
        if projected.len() as i64 <= size {
            message.preview = projected
        }
    }
    Ok(message)
}

impl Inner {
    async fn flows(&self, after: u64) -> TrailResult<Page> {
        let response = self.exchange("network_flows", "", json!({"after":after,"limit":16})).await?;
        let page: Page = serde_json::from_value(response.value).map_err(|_| invalid_reply("network_page"))?;
        if !page.partial
            || page.entries.len() > 16
            || page.entries.first().is_some_and(|v| v.id <= after)
            || page.entries.windows(2).any(|pair| pair[0].id >= pair[1].id)
            || page.next != page.entries.last().map_or(after, |entry| entry.id)
            || page.more && page.entries.is_empty()
        {
            return Err(invalid_reply("network_cursor"));
        }
        Ok(page)
    }

    async fn exchange_detail(&self, entry: Summary, origin: SystemTime) -> TrailResult<Exchange> {
        if !matches!(entry.method.as_str(), "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE" | "OPTIONS" | "OTHER")
            || !(entry.status == 0 || (100..=599).contains(&entry.status))
            || entry.duration_ms > entry.elapsed_ms.saturating_add(1)
        {
            return Err(invalid_reply("network_summary"));
        }
        let reply = self.exchange("network_flow", "", json!({"id":entry.id})).await?;
        let detail = &reply.value["flow"];
        if reply.value["partial"] != true
            || !detail.is_null()
                && serde_json::from_value::<Summary>(detail["summary"].clone())
                    .map_err(|_| invalid_reply("network_detail"))?
                    != entry
        {
            return Err(invalid_reply("network_detail"));
        }
        let elapsed = Duration::from_millis(entry.duration_ms);
        let started = origin
            .checked_add(Duration::from_millis(entry.elapsed_ms))
            .and_then(|date| date.checked_sub(elapsed))
            .ok_or_else(|| invalid_reply("network_time"))?;
        Ok(Exchange {
            method: entry.method,
            url: None,
            status: (entry.status != 0).then_some(i64::from(entry.status)),
            failed: entry.failed,
            started,
            elapsed,
            request: part(&detail["request"], entry.request_bytes)?,
            response: part(&detail["response"], entry.response_bytes)?,
        })
    }
}

pub(super) async fn open(active: &Arc<Active>, sink: AppTrafficSink) -> TrailResult<AppTrafficReader> {
    let inner = active.current.read().await;
    let mut generation = inner.lease.target.clone();
    let mut page = inner.flows(0).await?;
    let clock = inner.lease.clock.clone();
    let ended = active.ended.clone();
    let weak = Arc::downgrade(active);
    Ok(AppTrafficReader {
        connectivity: None,
        events: Box::pin(async move {
            let mut origin = None;
            let mut after = 0;
            loop {
                let Some(run) = weak.upgrade() else { break };
                let inner = run.current.read().await;
                if generation != inner.lease.target {
                    generation = inner.lease.target.clone();
                    after = 0;
                    origin = None;
                    page = inner.flows(0).await?;
                }
                if let Some(last) = page.entries.last() {
                    // The engine's monotonic times are relative to this generation.
                    let start = *origin.get_or_insert_with(|| {
                        SystemTime::now()
                            .checked_sub(Duration::from_millis(last.elapsed_ms))
                            .unwrap_or(SystemTime::UNIX_EPOCH)
                    });
                    for entry in page.entries {
                        let skipped = entry.id.saturating_sub(after).saturating_sub(1);
                        if skipped > 0 && after != 0 {
                            (sink.dropped)(skipped as usize).await;
                        }
                        after = entry.id;
                        inner.exchange_detail(entry, start).await?.publish(&sink)?;
                    }
                }
                drop(inner);
                if !page.more {
                    tokio::select! {
                        biased;
                        _=ended.cancelled()=>break,
                        _=clock.sleep_for(Duration::from_millis(400))=>{}
                    }
                }
                let inner = run.current.read().await;
                if generation != inner.lease.target {
                    generation = inner.lease.target.clone();
                    after = 0;
                    origin = None;
                }
                page = inner.flows(after).await?;
            }
            Ok(())
        }),
    })
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn the_only_preview_is_the_projected_state() {
        let mut detail = json!({"headers":{"content_type":"application/json","content_encoding":"identity","other":"ignored"},
            "preview":{"state":"approved","text":"ignored"}});
        let message = part(&detail, 60).unwrap();
        assert_eq!(message.preview, br#"{"state":"approved"}"#);
        assert!(!message.headers.contains_key("other"));
        detail["preview"]["state"] = json!("unknown");
        assert!(part(&detail, 60).is_err());
    }
}
