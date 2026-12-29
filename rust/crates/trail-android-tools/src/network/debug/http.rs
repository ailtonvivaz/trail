//! Read the platform HttpURLConnection implementation at the point where it decides
//! whether to follow a redirect. Never invoke app methods or consume a stream.

use super::jdwp::{Debugger, Event, invalid};
use chrono::Utc;
use std::collections::HashMap;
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
    pending: HashMap<u64, Response>,
}

struct Response {
    flow: String,
    status: i64,
    headers: NetworkHeaders,
    buffer: u64,
    body: Vec<u8>,
    last: Option<(u64, usize, usize)>,
    observed_at: String,
}

fn body(data: &[u8], headers: &NetworkHeaders) -> Option<NetworkTrafficdBody> {
    let first = |key: &str| headers.get(key).and_then(|values| values.first()).map(String::as_str);
    let mut capture = NetworkBodyCapture::new(BODY_LIMIT);
    capture.observe(data);
    capture.captured_body(first("content-type"), first("content-encoding"), None, None)
}

impl Response {
    fn finish(self, tx: &NetworkProxyEventOffer) -> Result<()> {
        let body = body(&self.body, &self.headers);
        let summary = body.as_ref().map(|b| b.summary(None)).transpose().map_err(|_| invalid())?;
        let event = NetworkEvent::response(self.flow, self.observed_at, None, self.status, None, self.headers, summary)
            .map_err(|_| invalid())?;
        tx(NetworkProxyObservation::new(event, body));
        Ok(())
    }
}

impl Inspector {
    pub async fn attach(vm: &mut Debugger) -> Result<Self> {
        let mut inspector = Self { hooks: HashMap::new(), pending: HashMap::new() };
        for hook in [Hook::Response, Hook::Read, Hook::Close] {
            let (class, method, signature) = hook.method();
            let request = match vm.class(class).await? {
                Some(id) => vm.breakpoint(id, method, signature).await?,
                None => vm.watch_class(class).await?,
            };
            inspector.hooks.insert(request, hook);
        }
        Ok(inspector)
    }

    pub async fn inspect(&mut self, vm: &mut Debugger, event: Event, tx: &NetworkProxyEventOffer) -> Result<()> {
        let hook = *self.hooks.get(&event.request).ok_or_else(invalid)?;
        if let Some(id) = event.prepared {
            let (_, method, signature) = hook.method();
            self.hooks.insert(vm.breakpoint(id, method, signature).await?, hook);
        } else {
            match hook {
                Hook::Response => {
                    let engine = vm.receiver(event.thread).await?;
                    self.response(vm, engine, tx).await?;
                }
                Hook::Read if !self.pending.is_empty() => {
                    let buffer = vm.receiver(event.thread).await?;
                    if let Some(response) = self.pending.values_mut().find(|r| r.buffer == buffer) {
                        let [segment] = vm.fields(buffer, ["head"]).await?;
                        if segment != 0 && response.body.len() <= BODY_LIMIT {
                            let [data, pos, limit] = vm.fields(segment, ["data", "pos", "limit"]).await?;
                            let (pos, limit) = (pos as usize, limit as usize);
                            // A partial read can leave the same segment at the head.
                            let start = match response.last {
                                Some((id, previous, end)) if id == segment && pos > previous => pos.max(end),
                                _ => pos,
                            };
                            if start < limit && limit <= 8192 {
                                response.body.extend(vm.bytes(data, start, limit - start).await?);
                            }
                            response.last = Some((segment, pos, limit));
                        }
                    }
                }
                Hook::Close if !self.pending.is_empty() => {
                    let source = vm.receiver(event.thread).await?;
                    if let Some(response) = self.pending.remove(&source) {
                        response.finish(tx)?
                    }
                }
                _ => {}
            }
        }
        vm.resume(event.thread).await
    }

    async fn response(&mut self, vm: &mut Debugger, engine: u64, tx: &NetworkProxyEventOffer) -> Result<()> {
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
        let bytes = request_bytes(vm, content).await?;
        let request_body = body(&bytes, &headers);
        let summary = request_body.as_ref().map(|b| b.summary(None)).transpose().map_err(|_| invalid())?;
        let flow = uuid::Uuid::new_v4().to_string();
        let now = Utc::now().to_rfc3339();
        let event = NetworkEvent::request(&flow, &now, None, method, url, headers, summary).map_err(|_| invalid())?;
        tx(NetworkProxyObservation::new(event, request_body));
        let [source] = vm.fields(response_body, ["source"]).await?;
        let [buffer] = vm.fields(source, ["buffer"]).await?;
        let headers = headers_of(vm, response_headers).await?;
        let response =
            Response { flow, status: status as i64, headers, buffer, body: vec![], last: None, observed_at: now };
        if buffer == 0 || self.pending.len() >= 32 || matches!(status, 204 | 304) {
            response.finish(tx)?;
        } else {
            self.pending.insert(source, response);
        }
        Ok(())
    }
}

async fn request_bytes(vm: &mut Debugger, buffer: u64) -> Result<Vec<u8>> {
    let [head] = vm.fields(buffer, ["head"]).await?;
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
        bytes.extend(vm.bytes(data, pos as usize, (limit - pos) as usize).await?);
        if next == head {
            break;
        }
        segment = next;
    }
    Ok(bytes)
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
    if matches!(
        name.as_str(),
        "authorization"
            | "proxy-authorization"
            | "cookie"
            | "set-cookie"
            | "cookie2"
            | "set-cookie2"
            | "api-key"
            | "x-api-key"
    ) || name.ends_with("-token")
        || name.ends_with("-secret")
    {
        return None;
    }
    Some(name)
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
        let captured = body(&data, &headers).unwrap();
        assert_eq!(captured.data, &data[..BODY_LIMIT]);
        assert_eq!(captured.byte_count, data.len() as i64);
        assert_eq!(captured.media_type.as_deref(), Some("application/octet-stream"));
        assert!(body(&[], &headers).is_none());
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
            last: None,
            observed_at: Utc::now().to_rfc3339(),
        }
        .finish(&tx)
        .unwrap();
        let obs = rx.try_recv().unwrap();
        assert_eq!(obs.event.status, Some(404));
        assert_eq!(obs.captured_body.unwrap().data, b"missing");
    }
}
