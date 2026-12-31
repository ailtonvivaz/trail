//! Read the platform HttpURLConnection implementation at the point where it decides
//! whether to follow a redirect. Never invoke app methods or consume a stream.

use super::jdwp::{Debugger, Event, invalid};
use chrono::Utc;
use tokio::time::{Duration, Instant};
const BODY_IDLE: Duration = Duration::from_secs(3);
use std::collections::{HashMap, HashSet};
use std::io::Result;
use trail_network::NetworkProxyEventOffer;
use trail_network::{NetworkBodyCapture, NetworkEvent, NetworkHeaders, NetworkProxyObservation, NetworkTrafficdBody};

const BODY_LIMIT: usize = 128 * 1024;
const ENGINE: &str = "com.android.okhttp.internal.http.HttpEngine";
const SOURCE: &str = "com.android.okhttp.okio.RealBufferedSource";
const BUFFER: &str = "com.android.okhttp.okio.Buffer";

#[derive(Clone, Copy)]
enum Hook {
    Response,
    Read,
    Close,
}

impl Hook {
    fn method(self) -> (&'static str, &'static str, &'static str) {
        match self {
            Self::Response => (ENGINE, "followUpRequest", "()Lcom/android/okhttp/Request;"),
            Self::Read => (BUFFER, "read", "([BII)I"),
            Self::Close => (SOURCE, "close", "()V"),
        }
    }
}

pub(super) struct Inspector {
    hooks: HashMap<usize, Hook>,
    installed: HashSet<u64>,
    pending: HashMap<u64, Response>,
    tx: NetworkProxyEventOffer,
}

struct Response {
    flow: String,
    status: i64,
    headers: NetworkHeaders,
    buffer: u64,
    body: Vec<u8>,
    count: i64,
    updated: Instant,
    last: Option<(u64, usize, usize)>,
    observed_at: String,
}

fn body(data: &[u8], count: i64, headers: &NetworkHeaders) -> Option<NetworkTrafficdBody> {
    let first = |key: &str| headers.get(key).and_then(|values| values.first()).map(String::as_str);
    let mut capture = NetworkBodyCapture::new(BODY_LIMIT);
    capture.observe(data);
    let mut captured = capture.captured_body(first("content-type"), first("content-encoding"), None, None)?;
    captured.byte_count = count.max(captured.byte_count);
    Some(captured)
}

impl Response {
    // Count each newly exposed slice, even when no more bytes need to cross the debugger.
    fn segment(&mut self, id: u64, pos: usize, limit: usize) -> Result<(usize, usize)> {
        if pos > limit || limit > 8192 {
            return Err(invalid());
        }
        let start = match self.last {
            Some((previous, offset, end)) if previous == id && pos > offset => pos.max(end),
            _ => pos,
        };
        self.last = Some((id, pos, limit));
        self.updated = Instant::now();
        let new = limit.saturating_sub(start);
        self.count = self.count.saturating_add(new as i64);
        Ok((start, new.min(BODY_LIMIT - self.body.len())))
    }

    fn finish(self, tx: &NetworkProxyEventOffer) -> Result<()> {
        // An idle timeout, eviction or detach can precede the next read. Only an
        // unencoded, fixed-length response has a comparable declared byte count.
        let declared =
            if self.headers.contains_key("transfer-encoding") || self.headers.contains_key("content-encoding") {
                None
            } else {
                self.headers.get("content-length").and_then(|values| match values.as_slice() {
                    [length] => length.trim().parse::<i64>().ok(),
                    _ => None,
                })
            };
        let count = self.count.max(declared.unwrap_or_default());
        let body = body(&self.body, count, &self.headers);
        let summary = body.as_ref().map(|b| b.summary(None)).transpose().map_err(|_| invalid())?;
        let event = NetworkEvent::response(self.flow, self.observed_at, None, self.status, None, self.headers, summary)
            .map_err(|_| invalid())?;
        tx(NetworkProxyObservation::new(event, body));
        Ok(())
    }
}

// The daemon drops the reader before draining the event pump, including on cancellation.
impl Drop for Inspector {
    fn drop(&mut self) {
        for (_, response) in self.pending.drain() {
            if response.finish(&self.tx).is_err() {
                super::LOG.debug("Could not finalize Android HTTP response on detach", &[]);
            }
        }
    }
}

impl Inspector {
    fn track(&mut self, source: u64, response: Response) -> Result<()> {
        if let Some(old) = self.pending.remove(&source) {
            old.finish(&self.tx)?;
        }
        if response.buffer == 0
            || matches!(response.status, 204 | 304)
            || response.headers.get("content-length").is_some_and(|v| v.first().is_some_and(|s| s == "0"))
        {
            return response.finish(&self.tx);
        }
        if self.pending.len() >= 32 {
            let oldest = *self.pending.iter().min_by_key(|(_, r)| r.updated).ok_or_else(invalid)?.0;
            self.pending.remove(&oldest).ok_or_else(invalid)?.finish(&self.tx)?;
        }
        self.pending.insert(source, response);
        Ok(())
    }

    fn expire(&mut self, now: Instant) -> Result<()> {
        for (_, response) in self.pending.extract_if(|_, r| r.updated + BODY_IDLE <= now) {
            response.finish(&self.tx)?;
        }
        Ok(())
    }

    pub async fn next(&mut self, vm: &mut Debugger) -> Result<Event> {
        // Keep the same read alive across expirations, even midway through a packet.
        let next = vm.next();
        tokio::pin!(next);
        loop {
            self.expire(Instant::now())?;
            let Some(deadline) = self.pending.values().map(|r| r.updated + BODY_IDLE).min() else { return next.await };
            tokio::select! {
                event = &mut next => return event,
                () = tokio::time::sleep_until(deadline) => {}
            }
        }
    }

    fn new(tx: NetworkProxyEventOffer) -> Self {
        Self { hooks: HashMap::new(), installed: HashSet::new(), pending: HashMap::new(), tx }
    }

    pub async fn attach(vm: &mut Debugger, tx: NetworkProxyEventOffer) -> Result<Self> {
        let mut inspector = Self::new(tx);
        for hook in [Hook::Response, Hook::Read, Hook::Close] {
            // Subscribe before the snapshot. Preparation during the lookup can appear in both.
            let (class, _, _) = hook.method();
            inspector.hooks.insert(vm.watch_class(class).await?, hook);
            if let Some(id) = vm.class(class).await? {
                inspector.install(vm, hook, id).await?;
            }
        }
        Ok(inspector)
    }

    async fn install(&mut self, vm: &mut Debugger, hook: Hook, id: u64) -> Result<()> {
        if self.installed.insert(id) {
            let (_, method, signature) = hook.method();
            self.hooks.insert(vm.breakpoint(id, method, signature).await?, hook);
        }
        Ok(())
    }

    pub async fn inspect(&mut self, vm: &mut Debugger, event: Event) -> Result<()> {
        let hook = *self.hooks.get(&event.request).ok_or_else(invalid)?;
        if let Some(id) = event.prepared {
            self.install(vm, hook, id).await?;
        } else {
            match hook {
                Hook::Response => {
                    let engine = vm.receiver(event.thread).await?;
                    self.response(vm, engine).await?;
                }
                Hook::Read if !self.pending.is_empty() => {
                    let buffer = vm.receiver(event.thread).await?;
                    if let Some(response) = self.pending.values_mut().find(|r| r.buffer == buffer) {
                        let [segment] = vm.fields(buffer, ["head"]).await?;
                        if segment != 0 {
                            let [data, pos, limit] = vm.fields(segment, ["data", "pos", "limit"]).await?;
                            let (pos, limit) = (pos as usize, limit as usize);
                            let (start, len) = response.segment(segment, pos, limit)?;
                            if len > 0 {
                                response.body.extend(vm.bytes(data, start, len).await?);
                            }
                        }
                    }
                }
                Hook::Close if !self.pending.is_empty() => {
                    let source = vm.receiver(event.thread).await?;
                    if let Some(response) = self.pending.remove(&source) {
                        response.finish(&self.tx)?
                    }
                }
                _ => {}
            }
        }
        vm.resume(event.thread).await
    }

    async fn response(&mut self, vm: &mut Debugger, engine: u64) -> Result<()> {
        let [request, response, sink] = vm.fields(engine, ["userRequest", "userResponse", "requestBodyOut"]).await?;
        let [url, method, headers] = vm.fields(request, ["url", "method", "headers"]).await?;
        let [url] = vm.fields(url, ["url"]).await?;
        let [status, response_headers, response_body] = vm.fields(response, ["code", "headers", "body"]).await?;
        if url == 0 || method == 0 || status == 0 {
            return Err(invalid());
        }
        let url = request_url(&vm.string(url).await?)?;
        let method = vm.string(method).await?;
        let headers = headers_of(vm, headers).await?;
        let [content] = vm.fields(sink, ["content"]).await?;
        let (bytes, count) = request_bytes(vm, content).await?;
        let request_body = body(&bytes, count, &headers);
        let summary = request_body.as_ref().map(|b| b.summary(None)).transpose().map_err(|_| invalid())?;
        let flow = uuid::Uuid::new_v4().to_string();
        let now = Utc::now().to_rfc3339();
        let event = NetworkEvent::request(&flow, &now, None, method, url, headers, summary).map_err(|_| invalid())?;
        let [source] = vm.fields(response_body, ["source"]).await?;
        let [buffer] = vm.fields(source, ["buffer"]).await?;
        let headers = headers_of(vm, response_headers).await?;
        let response = Response {
            flow,
            status: status as i64,
            headers,
            buffer,
            body: vec![],
            count: 0,
            updated: Instant::now(),
            last: None,
            observed_at: now,
        };
        (self.tx)(NetworkProxyObservation::new(event, request_body));
        self.track(source, response)
    }
}

async fn request_bytes(vm: &mut Debugger, buffer: u64) -> Result<(Vec<u8>, i64)> {
    let [head, size] = vm.fields(buffer, ["head", "size"]).await?;
    let mut segment = head;
    let mut bytes = vec![];
    for _ in 0..=BODY_LIMIT / 8192 {
        if segment == 0 {
            break;
        }
        let [data, pos, limit, next] = vm.fields(segment, ["data", "pos", "limit", "next"]).await?;
        if pos > limit || limit > 8192 {
            return Err(invalid());
        }
        let len = ((limit - pos) as usize).min(BODY_LIMIT - bytes.len());
        bytes.extend(vm.bytes(data, pos as usize, len).await?);
        if bytes.len() == BODY_LIMIT || next == head {
            break;
        }
        segment = next;
    }
    Ok((bytes, i64::try_from(size).map_err(|_| invalid())?))
}

// User information and query parameters can contain credentials, including signed URLs.
fn request_url(raw: &str) -> Result<String> {
    let (scheme, rest) = raw.split_once("://").ok_or_else(invalid)?;
    if !matches!(scheme, "https" | "http") {
        return Err(invalid());
    }
    let rest = rest.split(['?', '#']).next().ok_or_else(invalid)?;
    let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let host = authority.rsplit('@').next().filter(|s| !s.is_empty()).ok_or_else(invalid)?;
    Ok(format!("{scheme}://{host}{path}"))
}

// Decide from the name alone, before requesting any value from the debugger.
fn public_header(name: &str) -> Option<String> {
    let name = name.trim().to_ascii_lowercase();
    // An allowlist also excludes nonstandard redirect and authentication headers.
    matches!(
        name.as_str(),
        "accept"
            | "accept-encoding"
            | "accept-language"
            | "content-type"
            | "content-length"
            | "content-encoding"
            | "transfer-encoding"
            | "connection"
            | "date"
            | "last-modified"
            | "expires"
            | "vary"
            | "cache-control"
            | "server"
            | "range"
            | "content-range"
    )
    .then_some(name)
}

async fn headers_of(vm: &mut Debugger, headers: u64) -> Result<NetworkHeaders> {
    let [array] = vm.fields(headers, ["namesAndValues"]).await?;
    let (names, values): (Vec<_>, Vec<_>) = vm.pairs(array).await?.into_iter().unzip();
    let (names, values): (Vec<_>, Vec<_>) = vm
        .strings(&names)
        .await?
        .into_iter()
        .zip(values)
        .filter_map(|(name, id)| public_header(&name).map(|name| (name, id)))
        .unzip();
    let mut result = NetworkHeaders::new();
    for (name, value) in names.into_iter().zip(vm.strings(&values).await?) {
        result.entry(name).or_default().push(value);
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_the_route_without_user_information_or_signed_parameters() {
        assert_eq!(request_url("https://ada@example.com:443/get?q=1#fragment").unwrap(), "https://example.com:443/get");
        assert_eq!(request_url("http://example.com/a@b").unwrap(), "http://example.com/a@b");
        assert!(request_url("file:///example").is_err());
    }

    #[test]
    fn credential_headers_are_excluded_before_reading_values() {
        for name in ["Authorization", "Proxy-Authorization", "Cookie", "set-COOKIE", "X-API-Key", "X-Auth-Token"] {
            assert_eq!(public_header(name), None);
        }
        assert_eq!(public_header("Content-Type").as_deref(), Some("content-type"));
    }

    #[test]
    fn body_preserves_binary_bytes_and_reports_truncation() {
        let data = vec![0xab; BODY_LIMIT + 17];
        let headers = NetworkHeaders::from([("content-type".into(), vec!["application/octet-stream".into()])]);
        let captured = body(&data, data.len() as i64, &headers).unwrap();
        assert_eq!(captured.data, &data[..BODY_LIMIT]);
        assert_eq!(captured.byte_count, data.len() as i64);
        assert_eq!(captured.media_type.as_deref(), Some("application/octet-stream"));
        assert!(body(&[], 0, &headers).is_none());
    }

    #[test]
    fn http_error_is_a_response_with_the_body_the_app_read() {
        let (sender, mut rx) = tokio::sync::mpsc::channel(1);
        let tx: NetworkProxyEventOffer = std::sync::Arc::new(move |event| sender.try_send(event).unwrap());
        Response {
            flow: "example".to_owned(),
            status: 404,
            headers: NetworkHeaders::new(),
            buffer: 1,
            body: b"missing".to_vec(),
            count: 7,
            updated: Instant::now(),
            last: None,
            observed_at: Utc::now().to_rfc3339(),
        }
        .finish(&tx)
        .unwrap();
        let obs = rx.try_recv().unwrap();
        assert_eq!(obs.event.status, Some(404));
        assert_eq!(obs.captured_body.unwrap().data, b"missing");
    }

    #[test]
    fn redirect_and_referrer_urls_never_reach_the_header_values_batch() {
        let retained: Vec<_> =
            ["Location", "Content-Location", "Referer", "Link", "Refresh", "X-Original-URL", "X-Redirect-To"]
                .into_iter()
                .filter_map(|name| public_header(name).map(|key| (key, "https://example.com/next?private=value")))
                .collect();
        assert!(retained.is_empty());
    }

    fn response(id: u64) -> Response {
        Response {
            flow: id.to_string(),
            status: 200,
            headers: NetworkHeaders::new(),
            buffer: id,
            body: vec![],
            count: 0,
            last: None,
            observed_at: Utc::now().to_rfc3339(),
            updated: Instant::now(),
        }
    }

    #[test]
    fn an_expired_partial_response_is_marked_in_the_exported_har() {
        let root = tempfile::tempdir().unwrap();
        let store = trail_network::NetworkTrafficArtifactRegistry::new(root.path()).open_traffic("debug-har").unwrap();
        let mut partial = response(1);
        partial.headers.insert("content-length".into(), vec!["16384".into()]);
        partial.body = vec![b'x'; 8192];
        partial.count = 8192;
        let request = NetworkEvent::request(
            &partial.flow,
            &partial.observed_at,
            None,
            "GET",
            "https://example.com/items",
            NetworkHeaders::new(),
            None,
        )
        .unwrap();
        store.persist(&request.into()).unwrap();
        let (sender, mut rx) = tokio::sync::mpsc::channel(1);
        let mut inspector = Inspector::new(std::sync::Arc::new(move |event| sender.try_send(event).unwrap()));
        let deadline = partial.updated + BODY_IDLE;
        inspector.track(1, partial).unwrap();
        inspector.expire(deadline).unwrap();
        let output = rx.try_recv().unwrap();
        let event = store.persist(&output).unwrap();
        let har: serde_json::Value = serde_json::from_slice(&store.export_har().unwrap()).unwrap();
        let entry = &har["log"]["entries"][0];
        assert_eq!(entry["response"]["bodySize"], 16384);
        assert_eq!(event.body.unwrap().captured_byte_count, 8192);
        assert!(entry["comment"].as_str().unwrap_or_default().contains("response"));
    }

    #[test]
    fn coded_responses_do_not_use_the_wire_length_for_the_apps_bytes() {
        let (sender, mut events) = tokio::sync::mpsc::channel(2);
        let offer: NetworkProxyEventOffer = std::sync::Arc::new(move |event| sender.try_send(event).unwrap());
        for (header, value) in [("content-encoding", "gzip"), ("transfer-encoding", "chunked")] {
            let mut partial = response(1);
            partial.headers.insert(header.into(), vec![value.into()]);
            partial.headers.insert("content-length".into(), vec!["16384".into()]);
            partial.body = vec![b'x'; 20];
            partial.count = 20;
            partial.finish(&offer).unwrap();
            assert_eq!(events.try_recv().unwrap().captured_body.unwrap().byte_count, 20);
        }
    }

    #[test]
    fn pending_bodies_count_every_segment_keep_only_the_prefix_and_finish_once() {
        let (sender, mut rx) = tokio::sync::mpsc::channel(40);
        let mut inspector = Inspector::new(std::sync::Arc::new(move |event| sender.try_send(event).unwrap()));
        let mut large = response(1);
        for id in 1..=25 {
            let (start, len) = large.segment(id, 0, 8192).unwrap();
            assert_eq!(start, 0);
            large.body.extend(vec![0xab; len]);
            assert_eq!(large.segment(id, 256, 8192).unwrap().1, 0);
        }
        inspector.track(1, large).unwrap();
        inspector.track(1, response(2)).unwrap();
        let captured = rx.try_recv().unwrap().captured_body.unwrap();
        assert_eq!(captured.data.len(), BODY_LIMIT);
        assert_eq!(captured.byte_count, 25 * 8192);
        assert!(captured.summary(None).unwrap().truncated);
        for id in 3..=34 {
            inspector.track(id, response(id)).unwrap();
        }
        assert_eq!(inspector.pending.len(), 32);
        assert_eq!(rx.try_recv().unwrap().event.flow_id, "2");
        inspector.expire(Instant::now() + BODY_IDLE).unwrap();
        assert!(inspector.pending.is_empty());
        inspector.track(35, response(35)).unwrap();
        drop(inspector);
        let mut ids = std::collections::HashSet::new();
        while let Ok(event) = rx.try_recv() {
            assert_eq!(event.event.status, Some(200));
            assert!(ids.insert(event.event.flow_id));
        }
        assert_eq!(ids.len(), 33);
        assert!(ids.contains("35"));
    }
}
